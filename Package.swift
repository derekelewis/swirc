// swift-tools-version:6.4
import PackageDescription

let package = Package(
    name: "swirc",
    platforms: [
        .macOS(.v27),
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
        .target(name: "TOML"),

        // Sans-I/O IRC protocol: messages, tags, ISUPPORT, CAP/SASL/registration state machine.
        .target(name: "IRCProtocol"),

        // SwiftNIO transport: TLS, line framing, keepalive, reconnect, flood control.
        .target(
            name: "IRCNetwork",
            dependencies: [
                "IRCProtocol",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ]
        ),

        // Terminal layer: raw mode, cell grid, diff renderer, Unicode width, keys, line editor.
        .target(name: "TerminalUI"),

        // The client: config, model, windows, commands, views, notify, logging.
        .target(
            name: "SwircCore",
            dependencies: ["TOML", "IRCProtocol", "IRCNetwork", "TerminalUI"]
        ),

        .executableTarget(
            name: "swirc",
            dependencies: [
                "SwircCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),

        // A tiny in-process IRC server used by the tests.
        .target(
            name: "IRCTestServer",
            dependencies: [
                "IRCProtocol",
                "IRCNetwork",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ]
        ),

        .testTarget(name: "TOMLTests", dependencies: ["TOML"]),
        .testTarget(name: "IRCProtocolTests", dependencies: ["IRCProtocol"]),
        .testTarget(
            name: "IRCNetworkTests",
            dependencies: [
                "IRCNetwork",
                "IRCTestServer",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
            ]
        ),
        .testTarget(name: "TerminalUITests", dependencies: ["TerminalUI"]),
        .testTarget(name: "SwircCoreTests", dependencies: ["SwircCore", "IRCTestServer"]),
    ]
)
