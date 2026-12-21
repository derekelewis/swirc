import Foundation

/// What /lastlog was asked to do, parsed from what was typed after it.
struct LastlogRequest: Equatable {
    var pattern = ""
    var regex = false
    var caseSensitive = false
    var wholeWord = false
    /// Lines of context shown before and after each matching line.
    var before = 0
    var after = 0
    /// Show only the last this many matching lines.
    var limit: Int?
    var countOnly = false
    var clear = false
    var force = false
    /// Search this window (a number or name) instead of the current one.
    var window: String?

    static let optionNames = ["-after", "-before", "-case", "-clear", "-count", "-force", "-regexp", "-window", "-word"]

    struct ParseError: Error, Equatable, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static let usage = "Usage: /lastlog [-case] [-word] [-regexp] [-before N] [-after N] [-N] [-window n] [-count] [-clear] [-force] <text> [count]"

    /// Options come first; `--` ends them. The rest is the text to find. When it has more than one
    /// word and the last is a number, that number is the count. Text in double quotes is taken as
    /// it is, so `"route 66"` finds that phrase and `"route 66" 5` shows the last five.
    static func parse(_ arguments: String) throws -> LastlogRequest {
        var request = LastlogRequest()
        var rest = Substring(arguments)

        func nextWord() -> Substring? {
            let trimmed = rest.drop { $0 == " " }
            guard !trimmed.isEmpty else { return nil }
            return trimmed.prefix { $0 != " " }
        }
        func consume(_ word: Substring) {
            rest = rest.drop { $0 == " " }.dropFirst(word.count)
        }
        /// An optional number after -before or -after.
        func number() -> Int? {
            guard let word = nextWord(), word.allSatisfy(\.isASCII), let n = Int(word), n >= 0 else { return nil }
            consume(word)
            return n
        }

        options: while let word = nextWord(), word.hasPrefix("-"), word.count > 1 {
            consume(word)
            switch word.lowercased() {
            case "--": break options
            case "-case": request.caseSensitive = true
            case "-regexp", "-regex": request.regex = true
            case "-word": request.wholeWord = true
            case "-count": request.countOnly = true
            case "-clear": request.clear = true
            case "-force": request.force = true
            case "-before": request.before = number() ?? 1
            case "-after": request.after = number() ?? 1
            case "-window":
                guard let reference = nextWord() else { throw ParseError("-window needs a window number or name") }
                consume(reference)
                request.window = String(reference)
            default:
                let digits = word.dropFirst()
                guard digits.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(digits) else {
                    throw ParseError("Unknown option \(word); see /help lastlog")
                }
                request.before = n
                request.after = n
            }
        }

        var text = rest.drop { $0 == " " }
        while text.last == " " { text = text.dropLast() }
        var quoted: (pattern: Substring, after: Substring)?
        if text.first == "\"", let close = text.dropFirst().firstIndex(of: "\"") {
            quoted = (text[text.index(after: text.startIndex)..<close], text[text.index(after: close)...].drop { $0 == " " })
        }
        if let quoted, quoted.after.isEmpty || positiveCount(quoted.after) != nil {
            request.pattern = String(quoted.pattern)
            request.limit = positiveCount(quoted.after)
        } else if let space = text.lastIndex(of: " "), let n = positiveCount(text[text.index(after: space)...]) {
            request.limit = n
            var pattern = text[..<space]
            while pattern.last == " " { pattern = pattern.dropLast() }
            request.pattern = String(pattern)
        } else {
            request.pattern = String(text)
        }

        if request.pattern.isEmpty && !request.clear {
            throw ParseError(usage)
        }
        return request
    }

    private static func positiveCount(_ word: Substring) -> Int? {
        guard !word.isEmpty, word.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(word), n > 0 else { return nil }
        return n
    }
}

extension Client {
    /// More lines than this need a count or -force, so a broad search doesn't push the
    /// window's own history out of its scrollback by accident.
    static let lastlogMaximumLines = 1000

    /// /lastlog: copies the lines of a window that contain some text into the current window,
    /// between a header and an "End of lastlog" line, with the matches marked.
    func commandLastlog(_ arguments: String) {
        let output = focusedWindow
        let out = outputBuffer
        let request: LastlogRequest
        do {
            request = try LastlogRequest.parse(arguments)
        } catch {
            self.error(out, "\(error)")
            return
        }

        var searched = output
        if let reference = request.window {
            guard let found = findWindow(reference) else {
                error(out, "No window \(reference)")
                return
            }
            searched = found
        }

        let matcher: TextMatcher?
        do {
            matcher = request.pattern.isEmpty ? nil : try TextMatcher(
                pattern: request.pattern, regex: request.regex, caseSensitive: request.caseSensitive,
                wholeWord: request.wholeWord)
        } catch {
            self.error(out, "\(error)")
            return
        }

        if request.clear {
            output.lines.removeAll { $0.isLastlog }
            output.scrollOffset = 0
            output.unseenWhileScrolled = 0
        }
        defer { requestRender() }
        guard let matcher else { return }

        let lines = searched.lines.elements.filter { !$0.isLastlog }
        var hits: [Int] = []
        for (index, line) in lines.enumerated() {
            let text = LineLayout.searchText(for: line, labeled: isLabeled(line, in: searched),
                                             casemapping: casemapping(for: line.source))
            if matcher.matches(text) { hits.append(index) }
        }

        let quoted = "\"\(request.pattern)\""
        let place = searched === output ? "" : " in window \(windowNumber(searched))"
        let total = hits.count
        if request.countOnly {
            printLastlog("Lastlog: \(total) \(total == 1 ? "line matches" : "lines match") \(quoted)\(place)", in: output)
            return
        }
        guard total > 0 else {
            printLastlog("Lastlog: no lines match \(quoted)\(place)", in: output)
            return
        }
        if let limit = request.limit { hits = Array(hits.suffix(limit)) }

        // Each match with its context, in order; nil separates runs that aren't next to each other.
        var shown: [Int?] = []
        var last = -1
        for hit in hits {
            let low = max(0, hit - request.before, last + 1)
            let high = min(lines.count - 1, hit + request.after)
            guard low <= high else { continue }
            if request.before + request.after > 0, last >= 0, low > last + 1 { shown.append(nil) }
            shown.append(contentsOf: (low...high).map { Optional($0) })
            last = high
        }

        let lineCount = shown.filter { $0 != nil }.count
        if request.limit == nil, !request.force, lineCount > Self.lastlogMaximumLines {
            printLastlog("Lastlog: \(lineCount) lines to show. Add a count, as in /lastlog \(request.pattern) 100, "
                         + "or -force to show them all.", in: output)
            return
        }
        // The header and footer must fit in the window's scrollback too.
        let room = max(1, output.lines.capacity - 2)
        if shown.count > room {
            shown = Array(shown.suffix(room))
            while let first = shown.first, first == nil { shown.removeFirst() }
        }

        let matched = Set(hits)
        let shownMatches = shown.filter { $0.map(matched.contains) ?? false }.count
        if shownMatches == total {
            printLastlog("Lastlog: \(total) \(total == 1 ? "line matches" : "lines match") \(quoted)\(place)", in: output)
        } else {
            printLastlog("Lastlog: the last \(shownMatches) of \(total) lines that match \(quoted)\(place)", in: output)
        }
        for (position, entry) in shown.enumerated() {
            guard let index = entry else {
                // With the time of the line after it, so that it does not look like a day of its own.
                let next = shown[(position + 1)...].lazy.compactMap { $0 }.first
                printLastlog("--", in: output, time: next.map { lines[$0].time })
                continue
            }
            let line = lines[index]
            // Lines from another window keep its labels, and say where they came from.
            let label: Bool? = searched === output ? nil : (isLabeled(line, in: searched) || line.source != output.activeTarget)
            output.lines.append(line.lastlogCopy(matcher: matched.contains(index) ? matcher : nil, labelOverride: label))
        }
        printLastlog("End of lastlog", in: output)
        output.scrollOffset = 0
        output.unseenWhileScrolled = 0
    }

    /// Adds an information line that belongs to /lastlog output: shown only in `window`.
    func printLastlog(_ text: String, in window: Window, time: Date? = nil) {
        printWindowOnly(text, in: window, isLastlog: true, time: time)
    }

    /// Adds an information line to `window` alone: not to a buffer, other windows or the logs.
    func printWindowOnly(_ text: String, in window: Window, isLastlog: Bool = false, time: Date? = nil) {
        lineSequence += 1
        let when = time ?? environment.now()
        let line = Line(seq: lineSequence, time: when, timestamp: timestamp(when), kind: .info, nick: nil, prefix: "",
                        text: text, highlight: false, own: false, source: window.activeTarget ?? .status, label: "",
                        isLastlog: isLastlog, labelOverride: false)
        window.lines.append(line)
    }

    /// A window by number or name, as /window goto takes them.
    func findWindow(_ reference: String) -> Window? {
        if let number = Int(reference) {
            return number >= 1 && number <= windows.count ? windows[number - 1] : nil
        }
        return windows.first { ($0.name ?? windowTitle($0)).lowercased() == reference.lowercased() }
    }
}
