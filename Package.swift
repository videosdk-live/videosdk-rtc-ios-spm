// swift-tools-version: 5.9
import CompilerPluginSupport
import Foundation
import PackageDescription

/// Whether `path` exists in this package: the public package keeps the framework under Sources/ and has no macro tests.
func here(_ path: String) -> Bool { FileManager.default.fileExists(atPath: Context.packageDirectory + "/" + path) }

var targets: [Target] = [
    .target(name: "VideoSDKRTCSwift", dependencies: []),
    .binaryTarget(name: "VideoSDKRTC", path: here("Sources/VideoSDKRTC.xcframework") ? "Sources/VideoSDKRTC.xcframework" : "Frameworks/VideoSDKRTC.xcframework"),
    .macro(name: "VideoSDKToolsMacros", dependencies: [
        .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
        .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
    ]),
    .target(name: "VideoSDKAgentTools", dependencies: ["VideoSDKToolsMacros"]),
]

let macroTests = "Macros/Tests/VideoSDKToolsMacrosTests"
if here(macroTests) {
    targets.append(.testTarget(name: "VideoSDKToolsMacrosTests", dependencies: [
        "VideoSDKToolsMacros",
        .product(name: "SwiftSyntaxMacrosTestSupport", package: "swift-syntax"),
    ], path: macroTests))
}

let package = Package(
    name: "VideoSDKRTCSwift",
    platforms: [.iOS(.v16), .macOS(.v10_15)],
    products: [
        .library(name: "VideoSDKRTCSwift", targets: ["VideoSDKRTCSwift", "VideoSDKRTC"]),
        .library(name: "VideoSDKAgentTools", targets: ["VideoSDKAgentTools"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax.git", "603.0.0"..<"604.0.0"),
    ],
    targets: targets
)
