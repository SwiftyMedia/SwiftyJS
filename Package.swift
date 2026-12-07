// swift-tools-version: 5.9
import PackageDescription

// executionTimeLimit calls a private JavaScriptCore function, so it's only compiled in
// with SWIFTYJS_EXECUTION_TIME_LIMIT=1; default builds don't reference it
let executionTimeLimit: [SwiftSetting] = Context.environment["SWIFTYJS_EXECUTION_TIME_LIMIT"] == "1"
    ? [.define("SWIFTYJS_EXECUTION_TIME_LIMIT")]
    : []

let package = Package(
    name: "SwiftyJS",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [
        .library(name: "SwiftyJS", targets: ["SwiftyJS"])
    ],
    targets: [
        .target(
            name: "SwiftyJS",
            path: "SwiftyJS",
            swiftSettings: executionTimeLimit,
            linkerSettings: [.linkedFramework("JavaScriptCore")]
        ),
        .testTarget(name: "SwiftyJSTests", dependencies: ["SwiftyJS"])
    ]
)
