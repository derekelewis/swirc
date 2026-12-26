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
}
