import Foundation

extension Client {
    /// The aliases in effect: `[aliases]` from the config, changed by /alias and /unalias.
    var aliases: [String: String] {
        var result = config.aliases
        for name in state.aliasesRemoved { result.removeValue(forKey: name) }
        result.merge(state.aliases) { _, saved in saved }
        return result
    }

    static var builtinCommandNames: Set<String> { Set(commandHelp.flatMap(\.names)) }

    /// Runs a typed command line: an alias if one has the command's name, else the built-in command.
    func runCommandLine(_ line: String, server: ServerState? = nil) {
        var budget = Aliases.maxCommands
        runCommandLine(line, server: server, running: [], budget: &budget)
    }

    /// `running` is the chain of aliases being expanded. As in irssi, an alias reached again
    /// inside its own expansion means the built-in command of that name.
    private func runCommandLine(_ line: String, server: ServerState?, running: [String], budget: inout Int) {
        let (name, arguments) = Self.splitCommandLine(line)
        guard let body = aliases[name] else {
            runCommand(line, server: server)
            return
        }
        let chain = (running + [name]).map { "/" + $0 }.joined(separator: " → ")
        if running.contains(name) {
            if Self.builtinCommandNames.contains(name) {
                runCommand(line, server: server)
            } else {
                error(outputBuffer, "Alias loop: \(chain)")
            }
            return
        }
        guard running.count < Aliases.maxDepth else {
            error(outputBuffer, "Aliases nested more than \(Aliases.maxDepth) deep: \(chain)")
            return
        }
        for command in Aliases.expand(body, arguments: arguments, context: aliasContext(server)) {
            guard budget > 0 else {
                if budget == 0 {
                    error(outputBuffer, "Stopped /\(running.first ?? name): it ran more than \(Aliases.maxCommands) commands")
                    budget = -1
                }
                return
            }
            budget -= 1
            if command.hasPrefix("//") {
                sendText(String(command.dropFirst()))
            } else {
                runCommandLine(command, server: server, running: running + [name], budget: &budget)
            }
        }
    }

    /// `/Name  rest of line` -> ("name", "rest of line").
    nonisolated static func splitCommandLine(_ line: String) -> (name: String, arguments: String) {
        let body = line.dropFirst()
        let word = body.prefix { $0 != " " }
        let rest = body.dropFirst(word.count).drop { $0 == " " }
        return (word.lowercased(), String(rest))
    }

    /// `$N`, `$C` and `$T` for an alias run for `explicitServer` or the focused window.
    func aliasContext(_ explicitServer: ServerState?) -> AliasContext {
        let server = explicitServer ?? currentServer
        var context = AliasContext(nick: server?.nick ?? "")
        if let target = currentTarget, target.server == server?.name, let name = buffers[target]?.name {
            switch target {
            case .channel:
                context.channel = name
                context.target = name
            case .query:
                context.target = name
            default:
                break
            }
        }
        return context
    }

    // MARK: Commands

    /// `/alias`, `/alias <prefix>`, `/alias <name> <command>`, `/alias -<name>`.
    func commandAlias(_ arguments: String) {
        let (rawName, body) = Self.splitCommandLine("/" + arguments)
        if rawName.hasPrefix("-"), rawName.count > 1 {
            removeAliases([String(rawName.dropFirst())])
        } else if body.isEmpty {
            listAliases(prefix: Aliases.normalizedName(rawName))
        } else {
            defineAlias(rawName, body)
        }
    }

    func defineAlias(_ rawName: String, _ rawBody: String) {
        let out = outputBuffer
        let name = Aliases.normalizedName(rawName)
        let body = rawBody.trimmingCharacters(in: .whitespaces)
        if let problem = Aliases.problem(withName: name) ?? Aliases.problem(withBody: body) {
            error(out, "Can't define /\(name): \(problem)")
            return
        }
        state.aliasesRemoved.removeAll { $0 == name }
        if config.aliases[name] == body {
            // Same as the config file: keep nothing, so later edits to the file take effect.
            state.aliases.removeValue(forKey: name)
        } else {
            state.aliases[name] = body
        }
        saveState()
        info(out, "/\(name) runs: \(body)")
        if Self.builtinCommandNames.contains(name) {
            info(out, "This hides the built-in /\(name) when you type it; /\(name) inside the alias is still the built-in.")
        }
        if environment.statePath == nil {
            info(out, "Aliases are not being saved in this session.")
        }
    }

    func removeAliases(_ names: [String]) {
        let out = outputBuffer
        guard !names.isEmpty else {
            error(out, "Usage: /unalias <name>")
            return
        }
        for rawName in names {
            let name = Aliases.normalizedName(rawName)
            guard aliases[name] != nil else {
                error(out, "No alias /\(name)")
                continue
            }
            state.aliases.removeValue(forKey: name)
            if config.aliases[name] != nil, !state.aliasesRemoved.contains(name) {
                state.aliasesRemoved.append(name)
            }
            info(out, "Removed alias /\(name)")
        }
        saveState()
    }

    func listAliases(prefix: String) {
        let out = outputBuffer
        let all = aliases
        let names = all.keys.filter { $0.hasPrefix(prefix) }.sorted()
        if names.isEmpty {
            if prefix.isEmpty {
                info(out, "No aliases. Define one with /alias <name> <command>, for example /alias ns /msg NickServ $*")
            } else {
                info(out, "No aliases start with \(prefix).")
            }
            return
        }
        info(out, prefix.isEmpty ? "Aliases:" : "Aliases starting with \(prefix):")
        let width = min(16, (names.map(\.count).max() ?? 0) + 1)
        for name in names {
            let fromConfig = state.aliases[name] == nil ? "  (config)" : ""
            info(out, "  \(CharWidthPad.pad("/" + name, width)) \(all[name] ?? "")\(fromConfig)")
        }
    }
}
