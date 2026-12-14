import Foundation

/// What `$N`, `$C` and `$T` stand for when an alias runs.
struct AliasContext: Equatable, Sendable {
    /// Your nick on the server the alias runs for.
    var nick = ""
    /// The current channel, or empty outside a channel window.
    var channel = ""
    /// The current channel or query nick.
    var target = ""
}

/// The words typed after an alias, with their positions so ranges keep the original spacing.
struct AliasArguments: Sendable {
    let text: String
    private let words: [Range<String.Index>]

    init(_ text: String) {
        var end = text.endIndex
        while end > text.startIndex, text[text.index(before: end)] == " " { end = text.index(before: end) }
        self.text = String(text[..<end])
        var words: [Range<String.Index>] = []
        var index = self.text.startIndex
        while index < self.text.endIndex {
            guard self.text[index] != " " else {
                index = self.text.index(after: index)
                continue
            }
            let start = index
            while index < self.text.endIndex, self.text[index] != " " { index = self.text.index(after: index) }
            words.append(start..<index)
        }
        self.words = words
    }

    var count: Int { words.count }

    /// Word `n`, counting from 0, or "" if there are fewer words.
    func word(_ n: Int) -> String {
        n >= 0 && n < words.count ? String(text[words[n]]) : ""
    }

    /// Words `first` through `last` (to the end when `last` is nil), with the spacing between them.
    func words(from first: Int, through last: Int?) -> String {
        let last = min(last ?? words.count - 1, words.count - 1)
        guard first >= 0, first < words.count, last >= first else { return "" }
        return String(text[words[first].lowerBound..<words[last].upperBound])
    }
}

/// irssi-style aliases. An alias is plain text substitution into commands: no conditions, loops
/// or variables beyond the ones below.
///
/// - `$0` … `$9`: one word of the arguments.
/// - `$2-`: word 2 to the end. `$2-4`: words 2 to 4. `$-3`: words 0 to 3.
/// - `$*` (or `$0-`): all the arguments. `$~`: the last word.
/// - `$N`: your nick, `$C`: the current channel, `$T`: the current channel or query.
/// - `$$`: a `$`. `\;`, `\$`, `\\`: a literal `;`, `$` or `\`.
///
/// `;` separates commands. A command without a leading `/` gets one. If no command uses an
/// argument, the arguments are added to the end of each command, as in irssi.
enum Aliases {
    /// The longest chain of aliases that call other aliases.
    static let maxDepth = 10
    /// The most commands one typed line may run through aliases.
    static let maxCommands = 100
    /// Commands that cannot be aliased, so aliases can always be changed and removed.
    static let reserved: Set<String> = ["alias", "unalias"]

    /// The stored form of an alias name: lowercased, without a leading `/`.
    static func normalizedName(_ name: String) -> String {
        (name.hasPrefix("/") ? String(name.dropFirst()) : name).lowercased()
    }

    /// Why `name` (already normalized) can't be an alias name, or nil if it can.
    static func problem(withName name: String) -> String? {
        if name.isEmpty { return "an alias needs a name" }
        if reserved.contains(name) { return "/\(name) can't be an alias" }
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters).union(CharacterSet(charactersIn: "/;$\\"))
        if name.unicodeScalars.contains(where: { forbidden.contains($0) }) {
            return "alias names can't contain spaces, control characters, /, ;, $ or \\"
        }
        return nil
    }

    /// Why `body` can't be an alias's commands, or nil if it can.
    static func problem(withBody body: String) -> String? {
        if body.trimmingCharacters(in: .whitespaces).isEmpty { return "an alias needs a command" }
        if body.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) {
            return "an alias must be one line"
        }
        return nil
    }

    /// The commands an alias runs for the given arguments.
    static func expand(_ body: String, arguments: String, context: AliasContext) -> [String] {
        let args = AliasArguments(arguments)
        var usedArguments = false
        var commands: [String] = []
        for template in splitCommands(body) {
            let (text, used) = substitute(template, arguments: args, context: context)
            usedArguments = usedArguments || used
            guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            commands.append(text.hasPrefix("/") ? text : "/" + text)
        }
        if !usedArguments, !args.text.isEmpty {
            commands = commands.map { $0 + " " + args.text }
        }
        return commands
    }

    /// Splits an alias body at each `;` that is not escaped as `\;`. Escapes are kept for
    /// `substitute`; spaces after a `;` and at the end of a command are dropped.
    static func splitCommands(_ body: String) -> [String] {
        var commands: [String] = []
        var current = ""
        var escaped = false
        for character in body {
            if escaped {
                current.append(character)
                escaped = false
            } else if character == "\\" {
                current.append(character)
                escaped = true
            } else if character == ";" {
                commands.append(current)
                current = ""
            } else if character == " " && current.isEmpty && !commands.isEmpty {
                continue
            } else {
                current.append(character)
            }
        }
        commands.append(current)
        return commands.map { command in
            var command = command
            while command.hasSuffix(" ") { command.removeLast() }
            return command
        }
    }

    /// Replaces `$` variables and `\` escapes in one command. Returns whether any argument
    /// variable was used. The arguments are inserted as they are and never expanded again.
    static func substitute(_ template: String, arguments: AliasArguments, context: AliasContext)
        -> (text: String, usedArguments: Bool) {
        let chars = Array(template)
        var out = ""
        var used = false
        var i = 0

        func digit(at index: Int) -> Int? {
            guard index < chars.count, let ascii = chars[index].asciiValue, (48...57).contains(ascii) else { return nil }
            return Int(ascii - 48)
        }

        while i < chars.count {
            let c = chars[i]
            if c == "\\", i + 1 < chars.count, [";", "$", "\\"].contains(chars[i + 1]) {
                out.append(chars[i + 1])
                i += 2
                continue
            }
            guard c == "$", i + 1 < chars.count else {
                out.append(c)
                i += 1
                continue
            }
            let next = chars[i + 1]
            switch next {
            case "$":
                out.append("$")
                i += 2
            case "*":
                out += arguments.text
                used = true
                i += 2
            case "~":
                out += arguments.word(arguments.count - 1)
                used = true
                i += 2
            case "N":
                out += context.nick
                i += 2
            case "C":
                out += context.channel
                i += 2
            case "T":
                out += context.target
                i += 2
            case "-":
                // $-n is words 0 to n; a bare $- is all of them.
                if let last = digit(at: i + 2) {
                    out += arguments.words(from: 0, through: last)
                    i += 3
                } else {
                    out += arguments.text
                    i += 2
                }
                used = true
            default:
                guard let first = digit(at: i + 1) else {
                    out.append(c)
                    i += 1
                    continue
                }
                used = true
                if i + 2 < chars.count, chars[i + 2] == "-" {
                    if let last = digit(at: i + 3) {
                        out += arguments.words(from: first, through: last)
                        i += 4
                    } else {
                        out += arguments.words(from: first, through: nil)
                        i += 3
                    }
                } else {
                    out += arguments.word(first)
                    i += 2
                }
            }
        }
        return (out, used)
    }
}
