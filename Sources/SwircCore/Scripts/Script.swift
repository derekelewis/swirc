import LuaRuntime

/// What scripts can hear about with `swirc.on`.
enum ScriptEvent: String, CaseIterable {
    case connect, disconnect, join, part, quit, kick, nick, mode, topic, message, notice, invite, away, host, raw
}

/// What scripts can change or drop with `swirc.filter`.
enum ScriptFilter: String, CaseIterable {
    case message, notice, send
}

/// A script that is loaded.
@MainActor
final class Script {
    let name: String
    /// Set once the interpreter is made, which needs the script to exist.
    var state: LuaState?
    var timers: [Int: Task<Void, Never>] = [:]
    var stores: [ScriptStore] = []
    /// Saves the stores a while after the script ran.
    var savingStores: Task<Void, Never>?
    /// Error messages already shown: a mistake in a handler would otherwise repeat with every event.
    var shownErrors: Set<String> = []

    init(name: String) { self.name = name }

    /// Script names are file names, setting names and what /script takes, also from relay front-ends.
    /// `load` is a setting of its own under `[scripts]`.
    nonisolated static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && name != "load"
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
}

/// The loaded scripts and what they registered.
@MainActor
final class Scripts {
    struct Handler {
        enum Kind: Equatable {
            case event(ScriptEvent)
            case filter(ScriptFilter)
        }

        let id: Int
        let kind: Kind
        let script: Script
        let function: LuaFunction
    }

    struct Command {
        let id: Int
        let script: Script
        let help: CommandHelp
        let function: LuaFunction
    }

    /// In the order they were loaded, which is the order they hear events in.
    var loaded: [Script] = []
    /// Names of those whose source is running for the first time.
    var loading: Set<String> = []
    var handlers: [Handler] = []
    /// By lowercased name.
    var commands: [String: Command] = [:]
    /// Calls into scripts that haven't returned: a script's command can run another script's.
    var depth = 0
    private var lastID = 0

    func nextID() -> Int {
        lastID += 1
        return lastID
    }

    subscript(name: String) -> Script? { loaded.first { $0.name == name } }

    func handlers(_ kind: Handler.Kind) -> [Handler] {
        handlers.isEmpty ? [] : handlers.filter { $0.kind == kind }
    }

    /// Takes back anything a script registered.
    func remove(_ id: Int, of script: Script) {
        script.timers.removeValue(forKey: id)?.cancel()
        handlers.removeAll { $0.id == id && $0.script === script }
        for (name, command) in commands where command.id == id && command.script === script {
            commands[name] = nil
        }
    }
}
