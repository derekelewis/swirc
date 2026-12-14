import ArgumentParser
import Foundation
import SwircCore
import TerminalUI

@main
struct Swirc: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "swirc",
        abstract: "A terminal IRC client.",
        discussion: """
        Reads its configuration from $XDG_CONFIG_HOME/swirc/config.toml (~/.config/swirc/config.toml).
        Run `swirc --sample-config > ~/.config/swirc/config.toml` to start one.
        """,
        version: "0.1.0"
    )

    @Option(name: [.short, .long], help: "Path to the config file.")
    var config: String?

    @Flag(name: .long, help: "Check the config file and exit.")
    var checkConfig = false

    @Flag(name: .long, help: "Print a commented sample config file and exit.")
    var sampleConfig = false

    @Flag(name: [.customShort("n"), .long], help: "Do not connect to servers at startup.")
    var noConnect = false

    mutating func run() async throws {
        if sampleConfig {
            print(Config.sample, terminator: "")
            return
        }

        let path = config ?? Config.defaultPath
        let loaded: Config
        if config == nil, !FileManager.default.fileExists(atPath: Config.expandPath(path)) {
            if checkConfig {
                print("No config file at \(path); swirc would start with defaults.")
                return
            }
            loaded = Config()
        } else {
            do {
                loaded = try Config.load(path: path)
            } catch {
                FileHandle.standardError.write(Data("swirc: \(path): \(error)\n".utf8))
                throw ExitCode(78) // EX_CONFIG
            }
        }

        if checkConfig {
            for warning in loaded.warnings { print("warning: \(warning)") }
            print("\(path): OK (\(loaded.servers.count) servers, \(loaded.windows.count) windows)")
            for server in loaded.servers {
                let identity = loaded.resolvedIdentity(for: server)
                var details = "\(server.host):\(server.port) \(server.tls ? "TLS" : "plain") as \(identity.nick)"
                if let sasl = server.sasl { details += ", SASL \(sasl.mechanism.rawValue.uppercased())" }
                if !server.channels.isEmpty { details += ", joins \(server.channels.count) channels" }
                print("  \(server.name): \(details)")
            }
            return
        }

        guard Terminal.isInteractive else {
            FileHandle.standardError.write(Data("swirc: needs a terminal on standard input and output\n".utf8))
            throw ExitCode(1)
        }

        let code = try await runApp(config: loaded, autoconnect: !noConnect)
        if code != 0 { throw ExitCode(code) }
    }
}

@MainActor
func runApp(config: Config, autoconnect: Bool) async throws -> Int32 {
    let runner = AppRunner()
    return try await runner.run(config: config, autoconnect: autoconnect)
}
