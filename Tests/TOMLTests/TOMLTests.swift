import Testing
@testable import TOML

@Suite struct TOMLTests {
    @Test func scalarsAndComments() throws {
        let doc = try TOML.parse("""
        # comment
        title = "swirc" # trailing
        port = 6_697
        hex = 0xDEAD_beef
        oct = 0o755
        bin = 0b1010
        neg = -17
        ratio = 3.14
        exp = 5e+22
        big = 1E6
        yes = true
        no = false
        when = 1979-05-27T07:32:00Z
        local = 1979-05-27 07:32:00
        day = 1979-05-27
        time = 07:32:00.999
        inf = -inf
        """)
        #expect(doc["title"] == .string("swirc"))
        #expect(doc["port"] == .integer(6697))
        #expect(doc["hex"] == .integer(0xDEADBEEF))
        #expect(doc["oct"] == .integer(0o755))
        #expect(doc["bin"] == .integer(10))
        #expect(doc["neg"] == .integer(-17))
        #expect(doc["ratio"] == .float(3.14))
        #expect(doc["exp"] == .float(5e22))
        #expect(doc["big"] == .float(1e6))
        #expect(doc["yes"] == .boolean(true))
        #expect(doc["no"] == .boolean(false))
        #expect(doc["when"] == .datetime("1979-05-27T07:32:00Z"))
        #expect(doc["local"] == .datetime("1979-05-27 07:32:00"))
        #expect(doc["day"] == .datetime("1979-05-27"))
        #expect(doc["time"] == .datetime("07:32:00.999"))
        #expect(doc["inf"] == .float(-.infinity))
    }

    @Test func strings() throws {
        let doc = try TOML.parse(#"""
        basic = "tab\tquote\"unicode\u00E9\U0001F600"
        literal = 'C:\Users\derek'
        multi = """
        Roses are red
        Violets are blue"""
        trimmed = """\
            The quick \
            brown fox."""
        lit_multi = '''
        raw \n text
        '''
        quotes = """Here are two quotation marks: "". Simple enough."""
        five = """""five"""""
        """#)
        #expect(doc["basic"] == .string("tab\tquote\"unicode\u{E9}\u{1F600}"))
        #expect(doc["literal"] == .string(#"C:\Users\derek"#))
        #expect(doc["multi"] == .string("Roses are red\nViolets are blue"))
        #expect(doc["trimmed"] == .string("The quick brown fox."))
        #expect(doc["lit_multi"] == .string("raw \\n text\n"))
        #expect(doc["quotes"] == .string("Here are two quotation marks: \"\". Simple enough."))
        #expect(doc["five"] == .string("\"\"five\"\""))
    }

    @Test func tablesAndArrays() throws {
        let doc = try TOML.parse("""
        [identity]
        nick = "derek"
        alt_nicks = ["derek_", "derek__",]

        [[servers]]
        name = "libera"
        channels = [
          "#swift", # comment inside array
          "#ghostty",
        ]
        sasl = { mechanism = "plain", username = "derek" }

        [[servers]]
        name = "oftc"

        [servers.extra]
        x = 1

        [a.b.c]
        d = 1
        [a]
        e.f = 2
        "quoted key" = 3
        """)
        guard case .table(let identity)? = doc["identity"] else { Issue.record("no identity"); return }
        #expect(identity["alt_nicks"] == .array([.string("derek_"), .string("derek__")]))

        guard case .array(let servers)? = doc["servers"] else { Issue.record("no servers"); return }
        #expect(servers.count == 2)
        guard case .table(let libera) = servers[0], case .table(let oftc) = servers[1] else { Issue.record("bad servers"); return }
        #expect(libera["name"] == .string("libera"))
        #expect(libera["channels"] == .array([.string("#swift"), .string("#ghostty")]))
        guard case .table(let sasl)? = libera["sasl"] else { Issue.record("no sasl"); return }
        #expect(sasl["mechanism"] == .string("plain"))
        guard case .table(let extra)? = oftc["extra"] else { Issue.record("extra belongs to the last array element"); return }
        #expect(extra["x"] == .integer(1))

        guard case .table(let a)? = doc["a"], case .table(let e)? = a["e"] else { Issue.record("no a.e"); return }
        #expect(e["f"] == .integer(2))
        #expect(a["quoted key"] == .integer(3))
        #expect(a.keys == ["b", "e", "quoted key"])
    }

    @Test(arguments: [
        ("a = 1\na = 2", "defined more than once"),
        ("[a]\n[a]", "defined more than once"),
        ("a = {b = 1}\n[a]", "inline table"),
        ("a = 1\n[a]", "already a value"),
        ("a = 01", "leading zeros"),
        ("a = 1__0", "underscores"),
        ("a = \"unterminated", "unterminated"),
        ("a = \"bad \\q\"", "invalid escape"),
        ("a = 1 b = 2", "expected a newline"),
        ("a = { b = 1, }", "trailing comma"),
        ("[[a]]\n[a]", "array of tables"),
        ("a = 1979-13", "invalid date-time"),
        ("= 1", "expected a key"),
    ])
    func errors(source: String, fragment: String) {
        #expect {
            _ = try TOML.parse(source)
        } throws: { error in
            guard let error = error as? TOMLError else { return false }
            return error.message.contains(fragment)
        }
    }

    @Test func errorPositions() {
        do {
            _ = try TOML.parse("a = 1\n\nb = @")
            Issue.record("expected an error")
        } catch {
            #expect(error.line == 3)
            #expect(error.column == 5)
        }
    }

    @Test func crlfLineEndings() throws {
        let doc = try TOML.parse("a = 1\r\n[t]\r\nb = \"x\"\r\n")
        guard case .table(let t)? = doc["t"] else { Issue.record("no t"); return }
        #expect(doc["a"] == .integer(1))
        #expect(t["b"] == .string("x"))
    }
}
