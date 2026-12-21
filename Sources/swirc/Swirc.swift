import ArgumentParser
import Foundation
import SwircCore
import TerminalUI

@main
struct Swirc: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "swirc",
        abstract: "A minimalistic, modern ircII-style IRC client.",
        discussion: """
        Reads its configuration from $XDG_CONFIG_HOME/swirc/config.toml (~/.config/swirc/config.toml).
        Run `swirc --sample-config > ~/.config/swirc/config.toml` to start one.
        """,
        version: swircVersion
    )

    @Option(name: [.short, .long], help: "Path to the config file.")
    var config: String?

    @Flag(name: .long, help: "Check the config file and exit.")
    var checkConfig = false

    @Flag(name: .long, help: "Print a commented sample config file and exit.")
    var sampleConfig = false

    @Flag(name: [.customShort("n"), .long], help: "Do not connect to servers at startup.")
    var noConnect = false

    @Flag(name: .long, help: "Show what the terminal sends for each key, scroll or paste, then exit with q.")
    var showKeys = false

    mutating func run() async throws {
        if sampleConfig {
            print(Config.sample, terminator: "")
            return
        }

        if showKeys {
            guard Terminal.isInteractive else {
                FileHandle.standardError.write(Data("swirc: needs a terminal on standard input and output\n".utf8))
                throw ExitCode(1)
            }
            try await showKeyEvents()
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
            print("\(path): OK (\(loaded.servers.count) servers, \(loaded.windows.count) windows, \(loaded.aliases.count) aliases)")
            for server in loaded.servers {
                let identity = loaded.resolvedIdentity(for: server)
                var details = "\(server.host):\(server.port) \(server.tls ? "TLS" : "plain") as \(identity.nick)"
                if let sasl = server.sasl { details += ", SASL \(sasl.mechanism.rawValue.uppercased())" }
                if !server.channels.isEmpty { details += ", joins \(server.channels.count) channels" }
                print("  \(server.name): \(details)")
            }
            for relay in loaded.relays {
                var listeners = relay.socket.map { ["Unix socket \($0)"] } ?? []
                listeners += relay.listen.map { "\(relay.tlsCertificate == nil ? "ws" : "wss")://\($0)" }
                var details = listeners.joined(separator: ", ")
                details += relay.tokens.isEmpty
                    ? ", token made at first start"
                    : ", tokens " + relay.tokens.map { "\($0.name) (\($0.scope.rawValue))" }.joined(separator: ", ")
                if !relay.allowedOrigins.isEmpty { details += ", origins \(relay.allowedOrigins.joined(separator: " "))" }
                if !relay.enabled { details += ", disabled" }
                print("  relay \(relay.name): \(details)")
            }
            return
        }

        guard Terminal.isInteractive else {
            FileHandle.standardError.write(Data("swirc: needs a terminal on standard input and output\n".utf8))
            throw ExitCode(1)
        }

        let code = try await runApp(config: loaded, configPath: path, autoconnect: !noConnect)
        if code != 0 { throw ExitCode(code) }
    }
}

@MainActor
func runApp(config: Config, configPath: String, autoconnect: Bool) async throws -> Int32 {
    let runner = AppRunner()
    return try await runner.run(config: config, configPath: configPath, autoconnect: autoconnect)
}

/// Prints the raw bytes the terminal sends and how swirc reads them, in the same modes the
/// client uses, so key and mouse problems in a particular terminal can be seen directly.
@MainActor
func showKeyEvents() async throws {
    let terminal = Terminal()
    try terminal.start()
    defer { terminal.restore() }
    terminal.write("swirc key viewer. Press keys, scroll or paste to see what this terminal sends.\r\n")
    terminal.write("Press q or Ctrl-C to quit.\r\n\r\n")
    let reader = InputReader(burstMilliseconds: Int32(UIConfig().pasteDetectMilliseconds))
    var decoder = KeyDecoder()
    for await chunk in reader.chunks {
        let events = decoder.feed(chunk)
        var read = events.isEmpty ? "(nothing yet)" : events.map(\.description).joined(separator: ", ")
        // What swirc makes of a paste in a terminal without bracketed paste mode.
        var timedPaste = false
        if let text = PasteDetector.text(of: events), PasteDetector.isPaste(text) {
            timedPaste = true
            read = "paste of \(text.count) characters, told from typing by timing"
        }
        terminal.write("\(KeyDecoder.describeBytes(chunk))  ->  \(read)\r\n")
        if !timedPaste, events.contains(.key(KeyPress(.character("q")))) || events.contains(.key(.ctrl("c"))) { break }
    }
}
