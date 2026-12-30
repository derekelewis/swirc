// swift-tools-version:6.4
import PackageDescription

/// Every target is checked for memory safety: code that uses raw pointers or another escape
/// hatch must say so with `unsafe`, and anything unmarked fails the build.
let memorySafety: [SwiftSetting] = [
    .strictMemorySafety(),
    .treatWarning("StrictMemorySafety", as: .error),
]

let package = Package(
    name: "swirc",
    platforms: [
        .macOS(.v26),
    ],
    products: [
        .executable(name: "swirc", targets: ["swirc"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.90.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.36.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.6.0"),
    ],
    targets: [
        // A small TOML 1.0 parser used for the config file.
        .target(name: "TOML", swiftSettings: memorySafety),

        // Sans-I/O IRC protocol: messages, tags, ISUPPORT, CAP/SASL/registration state machine.
        .target(name: "IRCProtocol", swiftSettings: memorySafety),

        // SwiftNIO transport: TLS, line framing, keepalive, reconnect, flood control.
        .target(
            name: "IRCNetwork",
            dependencies: [
                "IRCProtocol",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ],
            swiftSettings: memorySafety
        ),

        // Terminal layer: raw mode, cell grid, diff renderer, Unicode width, keys, line editor.
        .target(name: "TerminalUI", swiftSettings: memorySafety),

        // The relay protocol's objects and messages for front-ends; no networking.
        .target(name: "RelayProtocol", swiftSettings: memorySafety),

        // Relay listeners for front-ends: WebSocket over Unix sockets and TCP (with TLS),
        // sessions, auth, scopes, keepalive.
        .target(
            name: "RelayServer",
            dependencies: [
                "RelayProtocol",
                "IRCProtocol",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ],
            swiftSettings: memorySafety
        ),

        // Lua's own source, and the C functions between it and Swift. See Sources/CLua/README.md.
        .target(
            name: "CLua",
            exclude: ["README.md", "LICENSE"],
            // popen and the like. LUA_USE_DLOPEN stays off: a statically linked swirc can't load C
            // modules, and scripts should work the same everywhere.
            cSettings: [.define("LUA_USE_POSIX")]
        ),

        // Runs Lua code and passes values between it and Swift.
        .target(name: "LuaRuntime", dependencies: ["CLua"], swiftSettings: memorySafety),

        // The client: config, model, windows, commands, views, notify, logging.
        .target(
            name: "SwircCore",
            dependencies: ["TOML", "IRCProtocol", "IRCNetwork", "TerminalUI", "LuaRuntime", "RelayProtocol", "RelayServer"],
            swiftSettings: memorySafety
        ),

        .executableTarget(
            name: "swirc",
            dependencies: [
                "SwircCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: memorySafety
        ),

        // A tiny in-process IRC server used by the tests.
        .target(
            name: "IRCTestServer",
            dependencies: [
                "IRCProtocol",
                "IRCNetwork",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ],
            swiftSettings: memorySafety
        ),

        .testTarget(name: "TOMLTests", dependencies: ["TOML"], swiftSettings: memorySafety),
        .testTarget(name: "IRCProtocolTests", dependencies: ["IRCProtocol"], swiftSettings: memorySafety),
        .testTarget(
            name: "IRCNetworkTests",
            dependencies: [
                "IRCNetwork",
                "IRCTestServer",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
            ],
            swiftSettings: memorySafety
        ),
        .testTarget(name: "LuaRuntimeTests", dependencies: ["LuaRuntime"], swiftSettings: memorySafety),
        .testTarget(name: "TerminalUITests", dependencies: ["TerminalUI"], swiftSettings: memorySafety),
        .testTarget(
            name: "RelayServerTests",
            dependencies: ["RelayServer", "RelayProtocol", .product(name: "NIOHTTP1", package: "swift-nio")],
            swiftSettings: memorySafety
        ),
        .testTarget(
            name: "SwircCoreTests",
            dependencies: [
                "SwircCore",
                "IRCTestServer",
                "RelayProtocol",
                "RelayServer",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ],
            swiftSettings: memorySafety
        ),
    ]
)
