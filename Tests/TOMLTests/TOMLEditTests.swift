import Testing
@testable import TOML

@Suite struct TOMLEditTests {
    let document = """
    # my config
    quit_message = "bye"   # so long

    # who I am
    [identity]
    nick = "me"

      [ui]
      nicklist = true  # keep
      width = 0x10

    [[servers]]
    name = "a"
    channels = [
      "#one", # first
      "#two",
    ]
    # about b
    [[servers]]
    name = "b"
    """

    @Test func replacesOnlyTheValue() throws {
        #expect(try TOML.edit(document, [(["ui", "nicklist"], .boolean(false))])
            == document.replacing("nicklist = true  # keep", with: "nicklist = false  # keep"))
        #expect(try TOML.edit(document, [(["quit_message"], .string("a \"b\" \\ \u{1}"))])
            == document.replacing("\"bye\"", with: #""a \"b\" \\ \u0001""#))
        #expect(try TOML.edit(document, [(["servers", "0", "channels"], .array([.string("#x")]))])
            == document.replacing("[\n  \"#one\", # first\n  \"#two\",\n]", with: "[\"#x\"]"))
    }

    @Test func addsKeysToTheirTable() throws {
        #expect(try TOML.edit(document, [(["ui", "x"], .integer(3))])
            == document.replacing("  width = 0x10\n", with: "  width = 0x10\n  x = 3\n"))
        #expect(try TOML.edit(document, [(["servers", "0", "nick"], .string("n"))])
            == document.replacing("]\n# about b", with: "]\nnick = \"n\"\n# about b"))
        // The last line has no newline.
        #expect(try TOML.edit(document, [(["servers", "1", "nick"], .string("n"))]) == document + "\nnick = \"n\"\n")
        #expect(try TOML.edit(document, [(["log", "on"], .boolean(true))]) == document + "\n\n[log]\non = true\n")
        #expect(try TOML.edit("", [(["log", "on"], .boolean(true))]) == "[log]\non = true\n")
        #expect(try TOML.edit("[a]\n[b]\n", [(["a", "x"], .integer(1))]) == "[a]\nx = 1\n[b]\n")
    }

    @Test func addsTopLevelKeysAboveTheFirstTable() throws {
        #expect(try TOML.edit("# file\n\n# who\n[a]\nx = 1\n", [(["q"], .integer(1))]) == "# file\n\nq = 1\n\n# who\n[a]\nx = 1\n")
        #expect(try TOML.edit("# file", [(["q"], .integer(1))]) == "# file\nq = 1\n")
    }

    @Test func removesTheLine() throws {
        #expect(try TOML.edit(document, [(["ui", "nicklist"], nil)]) == document.replacing("  nicklist = true  # keep\n", with: ""))
        #expect(try TOML.edit(document, [(["ui", "missing"], nil)]) == document)
    }

    @Test func followsDottedKeysAndLineEndings() throws {
        #expect(try TOML.edit("ui.a = 1\nz = 2\n", [(["ui", "b"], .integer(2))]) == "ui.a = 1\nui.b = 2\nz = 2\n")
        #expect(try TOML.edit("[ui]\r\na = 1\r\n", [(["ui", "b"], .integer(2))]) == "[ui]\r\na = 1\r\nb = 2\r\n")
    }

    @Test func refusesWhatItCannotEdit() {
        #expect(throws: TOMLEditError.self) { try TOML.edit("ui = { a = 1 }\n", [(["ui", "a"], .integer(2))]) }
        #expect(throws: TOMLEditError.self) { try TOML.edit("ui = { a = 1 }\n", [(["ui", "a"], nil)]) }
        #expect(throws: TOMLEditError.self) { try TOML.edit("ui = 3\n", [(["ui", "a"], .integer(2))]) }
    }

    @Test func addsAndRemovesArrayTables() throws {
        let table = TOMLTable([("name", .string("c")), ("port", .integer(1))])
        let added = try TOML.append(table, to: "servers", in: document)
        #expect(added == document + "\n\n[[servers]]\nname = \"c\"\nport = 1\n")
        #expect(try TOML.remove(2, from: "servers", in: added) == document + "\n")
        #expect(try TOML.append(table, to: "servers", in: "") == "[[servers]]\nname = \"c\"\nport = 1\n")
        #expect(try TOML.append(table, to: "servers", in: "a = 1\r\n") == "a = 1\r\n\r\n[[servers]]\r\nname = \"c\"\r\nport = 1\r\n")

        // The comment about b stays, and so does one after the last key.
        #expect(try TOML.remove(0, from: "servers", in: document) == document.replacing(
            "[[servers]]\nname = \"a\"\nchannels = [\n  \"#one\", # first\n  \"#two\",\n]\n", with: ""))
        #expect(try TOML.remove(0, from: "s", in: "[[s]]\na = 1\n# b = 2\n\n# next\n[t]\n") == "# b = 2\n\n# next\n[t]\n")
        #expect(try TOML.remove(0, from: "s", in: "[r]\n\n[[s]]\na = 1\n\n[t]\n") == "[r]\n\n[t]\n")
        #expect(throws: TOMLEditError.self) { try TOML.append(table, to: "s", in: "s = []\n") }
        #expect(throws: TOMLEditError.self) { try TOML.remove(0, from: "s", in: "s = [{ a = 1 }]\n") }
        #expect(throws: TOMLEditError.self) { try TOML.remove(1, from: "s", in: "[[s]]\n") }
    }
}
