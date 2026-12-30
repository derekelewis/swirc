import Foundation
import TOML

extension Client {
    /// What /set and /server changed since the config file was read or saved.
    var unsavedChanges: ConfigChanges { config.changes(since: savedConfig) }

    /// `/set`, `/set <text>`, `/set <setting> <value>`, `/set -default <setting>`.
    func commandSet(_ arguments: String) {
        let out = outputBuffer
        let (first, rest) = Self.splitCommandLine("/" + arguments)
        // Completion leaves a space behind; quotes keep one that is meant.
        let typed = rest.trimmingCharacters(in: .whitespaces)
        if first == "-default" {
            guard !typed.isEmpty else { error(out, "Usage: /set -default <setting>"); return }
            change(typed, to: nil)
        } else if typed.isEmpty {
            listSettings(matching: first)
        } else {
            change(first, to: typed)
        }
    }

    /// Changes a setting now, as if the config file said so; nil goes back to the default.
    private func change(_ name: String, to typed: String?) {
        let out = outputBuffer
        guard let setting = config.setting(named: name) else {
            error(out, unknownSetting(name))
            return
        }
        let new: Config
        do {
            new = try config.changing(setting, to: try typed.map(setting.parse))
        } catch {
            self.error(out, "Not changed: \(error)")
            return
        }
        let changes = apply(new, reloading: false)
        let unsaved = unsavedChanges.names.contains(setting.name)
        info(out, "\(setting.name) = \(config.setting(named: setting.name)?.shown ?? "")\(unsaved ? "  (/save to keep it)" : "")")
        // Other settings show at once. For these, say what waits for a reconnect.
        if ["servers", "identity"].contains(setting.path[0]) {
            for change in changes { info(out, "  " + change) }
        }
    }

    private func unknownSetting(_ name: String) -> String {
        let name = name.lowercased()
        if name == "notify.nicks" { return "The notify list is changed with /notify add and /notify del." }
        if name.hasPrefix("aliases.") { return "Aliases are changed with /alias and /unalias." }
        if name.hasPrefix("windows") || name.hasPrefix("relay") {
            return "/set doesn't change [[windows]] or [[relay]]. Edit config.toml and /reload."
        }
        if name.hasPrefix("servers."), let server = serverOrder.first(where: { name.hasPrefix("servers.\($0.lowercased()).") }),
           !config.servers.contains(where: { $0.name.lowercased() == server.lowercased() }) {
            return "\(server) has no settings yet. /server add \(server) gives it some."
        }
        return "No setting \(name). /set lists them."
    }

    private func listSettings(matching text: String) {
        let out = outputBuffer
        let all = config.settings
        let exact = all.filter { $0.name.lowercased() == text }
        var found = exact.isEmpty ? all.filter { text.isEmpty || $0.name.lowercased().contains(text) } : exact
        if found.isEmpty {
            error(out, unknownSetting(text))
            return
        }
        // Everything about every server is too much to read: a plain /set leaves servers out, and
        // a search leaves out what a server doesn't set.
        if text.isEmpty { found.removeAll { $0.path[0] == "servers" } }
        if exact.isEmpty { found.removeAll { $0.path[0] == "servers" && $0.value == nil } }
        if found.isEmpty {
            info(out, "No server sets anything that matches \(text).")
            return
        }
        let unsaved = unsavedChanges.names
        let width = found.map(\.name.count).max() ?? 0
        for setting in found {
            info(out, "\(CharWidthPad.pad(setting.name, width)) = \(setting.shown)\(unsaved.contains(setting.name) ? "  (not saved)" : "")")
            if let help = setting.help, !exact.isEmpty { info(out, "  " + help) }
        }
        if text.isEmpty {
            for server in config.servers { info(out, "/set servers.\(server.name) lists the settings of \(server.name)") }
        }
    }

    /// `/save`: writes what /set and /server changed to the config file.
    func commandSave() {
        let out = outputBuffer
        guard let path = environment.configPath else {
            error(out, "There is no config file to save to.")
            return
        }
        let changes = unsavedChanges
        guard !changes.isEmpty else {
            info(out, "Nothing to save: no settings or servers were changed.")
            return
        }
        do {
            try Config.save(changes, path: path)
        } catch {
            self.error(out, "Not saved: \(error)")
            info(out, "The changes stay in use until swirc quits.")
            return
        }
        savedConfig = config
        info(out, "Saved to \(path): \(changes.summary)")
        // A password may have gone into a file others can read.
        if let written = try? Config.load(path: path) {
            for warning in written.warnings where !config.warnings.contains(warning) { error(out, warning) }
        }
    }

    /// Completes setting names after `/set`, then the values of a setting that has a few.
    func settingCandidates(for word: String, line: String) -> [String] {
        let words = line.split(separator: " ")
        let typed = word.lowercased()
        if words.count == 3, words[1] != "-default" {
            switch config.setting(named: String(words[1]))?.kind {
            case .onOff?: return ["on", "off"].filter { $0.hasPrefix(typed) }
            case .choice(let choices)?: return choices.filter { $0.hasPrefix(typed) }
            default: return []
            }
        }
        guard words.count <= 3 else { return [] }
        if word.hasPrefix("-") { return ["-default"].filter { $0.hasPrefix(typed) } }
        return config.settings.map(\.name).filter { $0.lowercased().hasPrefix(typed) }.sorted()
    }
}
