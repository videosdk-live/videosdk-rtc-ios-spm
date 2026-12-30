import Foundation
import SwiftCompilerPlugin
import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxMacros

/// The compiler plugin that serves `@AgentTools` and `@Tool` to apps of the VideoSDKRTC pod.
@main
struct VideoSDKToolsPlugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = [AgentToolsMacro.self, ToolMacro.self]
}

/// Marks each `@Tool` method of an `@AgentTools` class `@MainActor` and writes its `toolDefinitions`: each schema, the reads of checked arguments and the call.
public struct AgentToolsMacro: ExtensionMacro {
    /// The macro indents its own output, which BasicFormat would break across closures.
    public static var formatMode: FormatMode { .disabled }

    /// The class's `AgentToolSet` extension, or nothing after reporting each method a tool cannot be built from.
    public static func expansion(of node: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol,
                                 conformingTo protocols: [TypeSyntax], in context: some MacroExpansionContext) throws -> [ExtensionDeclSyntax] {
        guard let owner = declaration.as(ClassDeclSyntax.self), owner.genericParameterClause == nil else {
            context.diagnose(Diagnostic(node: node, message: ToolDiagnostic(text: "@AgentTools goes on a class")))
            return []
        }
        var seen = Set<String>()
        var failed = false
        var tools: [WrittenTool] = []
        for member in owner.memberBlock.members {
            guard let function = member.decl.as(FunctionDeclSyntax.self), let attribute = toolAttribute(function.attributes) else { continue }
            switch write(function, attribute, seen: &seen) {
            case .success(let tool): tools.append(tool)
            case .failure(let problem):
                failed = true
                context.diagnose(Diagnostic(node: function.name, message: problem))
            }
        }
        guard !failed else { return [] }
        let typeName = type.trimmedDescription
        let access = owner.modifiers.contains { modifier in ["public", "open"].contains(modifier.name.text) } ? "public " : ""
        let conformance = protocols.isEmpty ? "" : ": VideoSDKRTC.AgentToolSet"
        let kinds = tools.flatMap(\.kinds)
        let body = tools.isEmpty ? "return []" : """
            \(support(typeName, kinds))
            return [
            \(tools.map(\.code).joined(separator: "\n"))
            ]
            """
        let source = """
            extension \(typeName)\(conformance) {
            nonisolated \(access)var toolDefinitions: [VideoSDKRTC.ToolDefinition] {
            \(body)
            }
            }
            """
        return [try ExtensionDeclSyntax("\(raw: indented(source))")]
    }

    /// The `@Tool` attribute among `attributes`, written with or without the module.
    static func toolAttribute(_ attributes: AttributeListSyntax) -> AttributeSyntax? {
        attributes.compactMap { element in element.as(AttributeSyntax.self) }.first { attribute in ["Tool", "VideoSDKRTC.Tool"].contains(attribute.attributeName.trimmedDescription) }
    }

    /// The local helpers the definitions use, functions only, as a local type in a macro's getter breaks the compiler's
    /// linkage: the weak set and the read, with the enum helpers only when a choice is used and the list one for a list.
    private static func support(_ typeName: String, _ kinds: [Kind]) -> String {
        var helpers = [
            "nonisolated(unsafe) weak var weakToolSet: \(typeName)?",
            "weakToolSet = self",
            """
            @Sendable func toolRead<Value>(_ arguments: VideoSDKRTC.JSONValue, _ key: String, _ problem: String, _ convert: (VideoSDKRTC.JSONValue) -> Value?) throws -> Value? {
            guard let value = arguments[key], value != .null else {
            return nil
            }
            guard let read = convert(value) else {
            throw VideoSDKRTC.ToolRefusedError(key + " " + problem)
            }
            return read
            }
            """,
        ]
        if kinds.contains(where: \.usesChoice) {
            helpers.append(contentsOf: [
                """
                @Sendable func toolSnakeCase(_ text: String) -> String {
                let characters = Array(text)
                var snake = ""
                for (index, character) in characters.enumerated() {
                if index > 0, character.isUppercase {
                let previous = characters[index - 1]
                let next = index + 1 < characters.count ? characters[index + 1] : nil
                if previous.isLowercase || previous.isNumber || (previous.isUppercase && next?.isLowercase == true) {
                snake += "_"
                }
                }
                snake += character.lowercased()
                }
                return snake
                }
                """,
                """
                @Sendable func toolChoices<Choice: CaseIterable & RawRepresentable>(_ type: Choice.Type) -> VideoSDKRTC.JSONValue where Choice.RawValue == String {
                .array(type.allCases.map { choice in .string(toolSnakeCase(choice.rawValue)) })
                }
                """,
                """
                @Sendable func toolOneOf<Choice: CaseIterable & RawRepresentable>(_ type: Choice.Type) -> String where Choice.RawValue == String {
                "must be one of: " + type.allCases.map { choice in toolSnakeCase(choice.rawValue) }.joined(separator: ", ")
                }
                """,
                """
                @Sendable func toolChoice<Choice: CaseIterable & RawRepresentable>(_ type: Choice.Type, _ value: VideoSDKRTC.JSONValue) -> Choice? where Choice.RawValue == String {
                type.allCases.first { choice in .string(toolSnakeCase(choice.rawValue)) == value }
                }
                """,
                """
                @Sendable func toolChoiceValue<Choice: RawRepresentable>(_ value: Choice) -> VideoSDKRTC.JSONValue where Choice.RawValue == String {
                .string(toolSnakeCase(value.rawValue))
                }
                """,
            ])
        }
        if kinds.contains(where: \.usesList) {
            helpers.append("""
                @Sendable func toolList<Item>(_ value: VideoSDKRTC.JSONValue, _ convert: (VideoSDKRTC.JSONValue) -> Item?) -> [Item]? {
                guard let items = value.arrayValue else {
                return nil
                }
                let read = items.compactMap(convert)
                return read.count == items.count ? read : nil
                }
                """)
        }
        return helpers.joined(separator: "\n")
    }

    /// One `ToolDefinition(...)` for `function`, or the problem that stops it.
    private static func write(_ function: FunctionDeclSyntax, _ attribute: AttributeSyntax, seen: inout Set<String>) -> Result<WrittenTool, ToolDiagnostic> {
        let label = function.name.text.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
        // The method's problem, worded as the diagnostic starts every one.
        func fail(_ text: String) -> Result<WrittenTool, ToolDiagnostic> { .failure(ToolDiagnostic(text: "@Tool \(label)\(text)")) }
        if function.modifiers.contains(where: { modifier in ["private", "fileprivate"].contains(modifier.name.text) }) { return fail(" must not be private") }
        if function.modifiers.contains(where: { modifier in ["static", "class"].contains(modifier.name.text) }) { return fail(" must not be static") }
        if function.genericParameterClause != nil { return fail(" must not be generic") }
        if function.modifiers.contains(where: { modifier in modifier.name.text == "nonisolated" }) { return fail(" must not be nonisolated: a tool runs on the main actor") }
        let arguments = Array(attribute.arguments?.as(LabeledExprListSyntax.self) ?? [])
        guard let description = arguments.first(where: { argument in argument.label == nil }).flatMap({ argument in text(argument.expression) }) else {
            return fail(": the description must be a string literal")
        }
        var name = snakeCase(label)
        if let given = arguments.first(where: { argument in argument.label?.text == "name" }), given.expression.as(NilLiteralExprSyntax.self) == nil {
            guard let literal = text(given.expression) else { return fail(": name must be a string literal") }
            name = literal
        }
        if name.hasPrefix("_vsdk.") { return fail(" (\(name)): names starting _vsdk. are the SDK's") }
        if !isToolName(name) { return fail(" (\(name)): a name is a letter, then up to 63 of A-Z a-z 0-9 _ . -") }
        if !seen.insert(name).inserted { return fail(" (\(name)): another tool of this class is named \(name)") }

        var properties: [String] = []
        var required: [String] = []
        var reads: [String] = []
        var passed: [String] = []
        var kinds: [Kind] = []
        for (index, parameter) in function.signature.parameterClause.parameters.enumerated() {
            let parameterName = (parameter.secondName ?? parameter.firstName).text
            guard parameter.firstName.tokenKind != .wildcard else {
                return fail(": parameter \(parameterName) has no label, and the label is the key the agent sends")
            }
            let argumentLabel = parameter.firstName.text.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
            guard parameter.ellipsis == nil, let (kind, optional) = Kind.of(parameter.type) else {
                return fail(": parameter \(parameterName) has type \(parameter.type.trimmedDescription), which a tool cannot take")
            }
            let key = snakeCase(argumentLabel)
            let wrappers = parameter.attributes.compactMap { element in element.as(AttributeSyntax.self) }
            var schema = ["\"type\": \(quoted(kind.type))"]
            if let describe = wrappers.first(where: { wrapper in attributeName(wrapper) == "Describe" }) {
                guard let text = (describe.arguments?.as(LabeledExprListSyntax.self)?.first).flatMap({ argument in text(argument.expression) }) else {
                    return fail(": @Describe on \(parameterName) must be a string literal")
                }
                schema.append("\"description\": \(quoted(text))")
            }
            schema.append(contentsOf: kind.schemaExtras)
            if let range = wrappers.first(where: { wrapper in attributeName(wrapper) == "InRange" }) {
                guard kind.isNumber else { return fail(": @InRange on \(parameterName), which is not a number") }
                guard let bounds = (range.arguments?.as(LabeledExprListSyntax.self)?.first).flatMap({ argument in Self.bounds(argument.expression) }) else {
                    return fail(": @InRange on \(parameterName) takes a closed range of number literals, such as 0...100")
                }
                schema.append(contentsOf: ["\"minimum\": \(bounds.min)", "\"maximum\": \(bounds.max)"])
            }
            properties.append("\(quoted(key)): [\(schema.joined(separator: ", "))]")
            let read = "try toolRead(arguments, \(quoted(key)), \(kind.problem), \(kind.reader))"
            if optional {
                reads.append("let argument\(index) = \(read)")
            } else {
                required.append(quoted(key))
                reads.append("guard let argument\(index) = \(read) else {\nthrow VideoSDKRTC.ToolRefusedError(\(quoted(key + " is required")))\n}")
            }
            passed.append("\(parameter.firstName.text): argument\(index)")
            kinds.append(kind)
        }

        let returned = function.signature.returnClause?.type
        var answer: (kind: Kind, optional: Bool)?
        if let returned, !["Void", "()"].contains(returned.trimmedDescription) {
            guard let found = Kind.of(returned) else { return fail(" returns \(returned.trimmedDescription), which a tool cannot answer") }
            answer = found
            kinds.append(found.kind)
        }
        let effects = function.signature.effectSpecifiers
        let call = (effects?.throwsClause != nil ? "try " : "") + (effects?.asyncSpecifier != nil ? "await " : "")
            + "toolSet.\(function.name.text)(\(passed.joined(separator: ", ")))"
        let ending: String
        switch answer {
        case nil: ending = "\(call)\nreturn nil"
        case let (kind, false)?: ending = "let result = \(call)\nreturn \(kind.encode("result"))"
        case let (kind, true)?: ending = "let result = \(call)\nreturn result.map { value in \(kind.encode("value")) }"
        }
        let propertyList = properties.isEmpty ? "[:]" : "[\(properties.joined(separator: ", "))]"
        let parameters = "[\"type\": \"object\", \"properties\": \(propertyList), \"required\": [\(required.joined(separator: ", "))], \"additionalProperties\": false]"
        let code = """
            VideoSDKRTC.ToolDefinition(name: \(quoted(name)), description: \(quoted(description)), parameters: \(parameters)) { @MainActor arguments in
            guard let toolSet = weakToolSet else {
            throw CancellationError()
            }
            \((reads + [ending]).joined(separator: "\n"))
            },
            """
        return .success(WrittenTool(code: code, kinds: kinds))
    }

    /// The last component of an attribute's name, so `@VideoSDKRTC.InRange` is `InRange`.
    private static func attributeName(_ attribute: AttributeSyntax) -> String {
        String(attribute.attributeName.trimmedDescription.split(separator: ".").last ?? "")
    }

    /// The value of a string literal with no interpolation; `nil` for any other expression.
    static func text(_ expression: ExprSyntax) -> String? {
        expression.as(StringLiteralExprSyntax.self)?.representedLiteralValue
    }

    /// The two ends of a closed range of number literals, as written but for `_` separators; `nil` for anything else.
    static func bounds(_ expression: ExprSyntax) -> (min: String, max: String)? {
        let ends = expression.trimmedDescription.components(separatedBy: "...")
        guard ends.count == 2 else { return nil }
        let numbers = ends.map { end in end.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "") }
        guard numbers.allSatisfy({ number in Double(number) != nil }) else { return nil }
        return (numbers[0], numbers[1])
    }
}

extension AgentToolsMacro: MemberAttributeMacro {
    /// `@MainActor` on each `@Tool` method, so it runs on the main thread under any concurrency settings; none when it already has one or is `nonisolated`.
    public static func expansion(of node: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingAttributesFor member: some DeclSyntaxProtocol,
                                 in context: some MacroExpansionContext) throws -> [AttributeSyntax] {
        guard declaration.is(ClassDeclSyntax.self), let function = member.as(FunctionDeclSyntax.self), toolAttribute(function.attributes) != nil else { return [] }
        let marked = function.attributes.contains { element in
            ["MainActor", "_Concurrency.MainActor", "Swift.MainActor"].contains(element.as(AttributeSyntax.self)?.attributeName.trimmedDescription ?? "")
        }
        guard !marked, !function.modifiers.contains(where: { modifier in modifier.name.text == "nonisolated" }) else { return [] }
        return ["@MainActor"]
    }
}

/// Marks a method of an `@AgentTools` class as a tool; the class's macro writes it, so this one only checks where it sits.
public struct ToolMacro: PeerMacro {
    /// Nothing, after an error when the method is not in an `@AgentTools` class.
    public static func expansion(of node: AttributeSyntax, providingPeersOf declaration: some DeclSyntaxProtocol,
                                 in context: some MacroExpansionContext) throws -> [DeclSyntax] {
        let name = declaration.as(FunctionDeclSyntax.self)?.name.text ?? declaration.trimmedDescription
        let owner = context.lexicalContext.first?.as(ClassDeclSyntax.self)
        let marked = owner?.attributes.contains { attribute in
            ["AgentTools", "VideoSDKRTC.AgentTools"].contains(attribute.as(AttributeSyntax.self)?.attributeName.trimmedDescription ?? "")
        } ?? false
        if declaration.as(FunctionDeclSyntax.self) == nil || !marked {
            context.diagnose(Diagnostic(node: node, message: ToolDiagnostic(text: "@Tool \(name) is not in an @AgentTools class")))
        }
        return []
    }
}

/// One tool's definition source and the kinds it reads or answers.
struct WrittenTool {
    let code: String
    let kinds: [Kind]
}

/// What a parameter or an answer carries, and how the definition writes, reads and answers it.
indirect enum Kind {
    case integer, number, boolean, text, choice(String), list(Kind)

    /// The types a tool cannot carry that would otherwise read as an enum's name.
    static let refused: Set<String> = [
        "Float", "Float16", "Float32", "Float64", "Float80", "CGFloat", "Int8", "Int16", "Int32", "Int64", "UInt", "UInt8", "UInt16",
        "UInt32", "UInt64", "Character", "Substring", "Date", "URL", "Data", "UUID", "Decimal", "Any", "AnyObject", "Set", "Dictionary",
        "Never", "Void", "JSONValue",
    ]

    /// The kind of `type`, and whether it is optional; `nil` for a type a tool cannot carry.
    static func of(_ type: TypeSyntax) -> (kind: Kind, optional: Bool)? {
        if let optional = type.as(OptionalTypeSyntax.self) {
            return of(optional.wrappedType).flatMap { kind, nested in nested ? nil : (kind, true) }
        }
        if let named = type.as(IdentifierTypeSyntax.self), named.name.text == "Optional", let inner = single(named) {
            return of(inner).flatMap { kind, nested in nested ? nil : (kind, true) }
        }
        return plain(type).map { kind in (kind, false) }
    }

    /// The kind of a type that is not optional.
    private static func plain(_ type: TypeSyntax) -> Kind? {
        if let array = type.as(ArrayTypeSyntax.self) { return item(array.element).map(Kind.list) }
        if let member = type.as(MemberTypeSyntax.self), member.genericArgumentClause == nil { return .choice(member.trimmedDescription) }
        guard let named = type.as(IdentifierTypeSyntax.self) else { return nil }
        if named.name.text == "Array", let inner = single(named) { return item(inner).map(Kind.list) }
        guard named.genericArgumentClause == nil else { return nil }
        switch named.name.text {
        case "Int": return .integer
        case "Double": return .number
        case "Bool": return .boolean
        case "String": return .text
        case let other where refused.contains(other): return nil
        case let other: return .choice(other)
        }
    }

    /// The kind of a list's item: not optional and not itself a list.
    private static func item(_ type: TypeSyntax) -> Kind? {
        guard let kind = plain(type) else { return nil }
        if case .list = kind { return nil }
        return kind
    }

    /// The one generic argument of `named`, such as `Int` in `Array<Int>`.
    private static func single(_ named: IdentifierTypeSyntax) -> TypeSyntax? {
        guard let arguments = named.genericArgumentClause?.arguments, arguments.count == 1 else { return nil }
        return arguments.first?.argument.as(TypeSyntax.self)
    }

    /// The schema's `type` word.
    var type: String {
        switch self {
        case .integer: "integer"
        case .number: "number"
        case .boolean: "boolean"
        case .text, .choice: "string"
        case .list: "array"
        }
    }

    /// The schema entries after `type` and `description`: a choice's `enum`, a list's `items`.
    var schemaExtras: [String] {
        switch self {
        case .choice(let name): ["\"enum\": toolChoices(\(name).self)"]
        case .list(let item): ["\"items\": [\((["\"type\": \(quoted(item.type))"] + item.schemaExtras).joined(separator: ", "))]"]
        default: []
        }
    }

    /// Whether `@InRange` may limit it.
    var isNumber: Bool {
        switch self {
        case .integer, .number: true
        default: false
        }
    }

    /// Whether the enum helpers are needed.
    var usesChoice: Bool {
        switch self {
        case .choice: true
        case .list(let item): item.usesChoice
        default: false
        }
    }

    /// Whether the list helper is needed.
    var usesList: Bool {
        if case .list = self { return true }
        return false
    }

    /// The tail of the refusal when a value is not of this kind, as Swift source.
    var problem: String {
        switch self {
        case .integer: quoted("must be a whole number")
        case .number: quoted("must be a number")
        case .boolean: quoted("must be true or false")
        case .text: quoted("must be text")
        case .choice(let name): "toolOneOf(\(name).self)"
        case .list: quoted("must be a list")
        }
    }

    /// A closure from a checked `JSONValue` to this kind's Swift value, `nil` when it is not one.
    var reader: String {
        switch self {
        case .integer: "{ value in value.intValue }"
        case .number: "{ value in value.doubleValue }"
        case .boolean: "{ value in value.boolValue }"
        case .text: "{ value in value.stringValue }"
        case .choice(let name): "{ value in toolChoice(\(name).self, value) }"
        case .list(let item): "{ value in toolList(value, \(item.reader)) }"
        }
    }

    /// The `JSONValue` the agent gets for `value` of this kind.
    func encode(_ value: String) -> String {
        switch self {
        case .integer: "VideoSDKRTC.JSONValue.int(\(value))"
        case .number: "VideoSDKRTC.JSONValue.double(\(value))"
        case .boolean: "VideoSDKRTC.JSONValue.bool(\(value))"
        case .text: "VideoSDKRTC.JSONValue.string(\(value))"
        case .choice: "toolChoiceValue(\(value))"
        case .list(let item): "VideoSDKRTC.JSONValue.array(\(value).map { item in \(item.encode("item")) })"
        }
    }
}

/// An error the macros raise, on the method it names.
struct ToolDiagnostic: DiagnosticMessage, Error {
    let text: String
    var message: String { text }
    var diagnosticID: MessageID { MessageID(domain: "VideoSDKToolsMacros", id: "tool") }
    var severity: DiagnosticSeverity { .error }
}

/// `name` in snake_case, as every SDK writes tool names, argument keys and choices: `setHDMode` is `set_hd_mode`.
func snakeCase(_ name: String) -> String {
    let characters = Array(name)
    var snake = ""
    for (index, character) in characters.enumerated() {
        if index > 0, character.isUppercase {
            let previous = characters[index - 1]
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            if previous.isLowercase || previous.isNumber || (previous.isUppercase && next?.isLowercase == true) { snake += "_" }
        }
        snake += character.lowercased()
    }
    return snake
}

/// Whether `name` is a letter, then up to 63 of `A-Z a-z 0-9 _ . -`, the server's rule.
func isToolName(_ name: String) -> Bool {
    let ascii = name.unicodeScalars
    guard let first = ascii.first, (1...64).contains(ascii.count), first.properties.isAlphabetic, first.isASCII else { return false }
    return ascii.allSatisfy { scalar in scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || "_.-".unicodeScalars.contains(scalar)) }
}

/// `source` with each line indented four spaces per open brace or bracket before it, string literals not counted.
func indented(_ source: String) -> String {
    var level = 0
    return source.split(separator: "\n", omittingEmptySubsequences: false).map { line in
        let code = String(line).replacingOccurrences(of: #""(\\.|[^"\\])*""#, with: "\"\"", options: .regularExpression)
        let opens = code.filter { character in "{[".contains(character) }.count - code.filter { character in "}]".contains(character) }.count
        let closing = code.first.map { character in "}]".contains(character) } ?? false
        defer { level += opens }
        return String(repeating: "    ", count: max(level - (closing ? 1 : 0), 0)) + line
    }.joined(separator: "\n")
}

/// `text` as a Swift string literal.
func quoted(_ text: String) -> String {
    var escaped = ""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "\\": escaped += "\\\\"
        case "\"": escaped += "\\\""
        case "\n": escaped += "\\n"
        case "\r": escaped += "\\r"
        case "\t": escaped += "\\t"
        default: escaped.unicodeScalars.append(scalar)
        }
    }
    return "\"\(escaped)\""
}
