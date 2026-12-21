import Foundation
@testable import RelayServer
import Testing

@Suite struct JSONTests {
    @Test func parsesValidDocuments() {
        let value = JSONValue.parse(#" {"a":1,"b":[true,false,null],"c":"x","d":-0.5,"e":1e3,"f":{},"g":[]} "#)
        #expect(value == .object([
            "a": .int(1),
            "b": .array([.bool(true), .bool(false), .null]),
            "c": .string("x"),
            "d": .double(-0.5),
            "e": .double(1000),
            "f": .object([:]),
            "g": .array([]),
        ]))
        #expect(JSONValue.parse("0") == .int(0))
        #expect(JSONValue.parse("-0") == .int(0))
        #expect(JSONValue.parse("9223372036854775807") == .int(Int.max))
        #expect(JSONValue.parse("9223372036854775808") == .double(9_223_372_036_854_775_808))
        #expect(JSONValue.parse(" \t\r\n[ 1 , 2 ]\n") == .array([.int(1), .int(2)]))
        #expect(JSONValue.parse("\"héllo ✓ 😀\"") == .string("héllo ✓ 😀"))
    }

    @Test func refusesInvalidDocuments() {
        let invalid = [
            "", " ", "01", "-01", "1.", ".5", "+1", "-", "1e", "1e+", "0x10", "NaN", "Infinity", "1e999",
            "[1,]", "[,1]", "[1 2]", "[", "]", "{\"a\":1,}", "{a:1}", "{\"a\"}", "{\"a\":}", "{\"a\" 1}", "{,}",
            "\"abc", "\"\\x\"", "\"\\u12\"", "\"\\u12g4\"", "'a'", "tru", "nul", "falsey", "[1]x", "{} {}",
            "\"tab\there\"", "\"line\nbreak\"",
        ]
        for text in invalid {
            #expect(JSONValue.parse(text) == nil, "\(text)")
        }
    }

    @Test func escapesAndSurrogates() {
        #expect(JSONValue.parse(#""\"\\\/\b\f\n\r\t\u00e9\u0000""#) == .string("\"\\/\u{08}\u{0C}\n\r\té\u{0}"))
        #expect(JSONValue.parse(#""\ud83d\ude00""#) == .string("😀"))
        #expect(JSONValue.parse(#""\uD83D\uDE00""#) == .string("😀"))
        #expect(JSONValue.parse(#""\ud83d""#) == nil, "lone high surrogate")
        #expect(JSONValue.parse(#""\ude00""#) == nil, "lone low surrogate")
        #expect(JSONValue.parse(#""\ud83d\u0041""#) == nil, "high surrogate before a non-surrogate")
        #expect(JSONValue.parse(#""\ud83dx""#) == nil)
    }

    @Test func nestingIsLimited() {
        let limit = JSONParser.maxDepth
        let deepest = String(repeating: "[", count: limit) + String(repeating: "]", count: limit)
        #expect(JSONValue.parse(deepest) != nil)
        let tooDeep = String(repeating: "[", count: limit + 1) + String(repeating: "]", count: limit + 1)
        #expect(JSONValue.parse(tooDeep) == nil)
        let objects = String(repeating: #"{"a":"#, count: limit + 1) + "1" + String(repeating: "}", count: limit + 1)
        #expect(JSONValue.parse(objects) == nil)
        // Far past the limit, a hostile message fails fast instead of exhausting the stack.
        #expect(JSONValue.parse(String(repeating: "[", count: 100_000)) == nil)
    }

    /// Mangled requests never crash the parser, and whatever it accepts writes back the same.
    @Test func mangledDocumentsAreHandled() {
        var rng = SplitMix64(seed: 0x5eed_7e1a)
        let seeds = [
            #"{"id":1,"type":"auth","token":"abcdefghijklmnop","client":{"name":"web","version":"1.0"}}"#,
            #"{"id":"x","type":"sync","text":["text","spans"],"lines":100,"have":{"run":"r","lines":{"3":41}}}"#,
            #"{"id":2,"type":"input","bid":3,"text":"h\u00e9llo \ud83d\ude00","literal":true}"#,
            #"[1,-2.5e-3,null,true,false,"\"\\\/\b\f\n\r\t"]"#,
        ]
        let alphabet = Array(#"{}[]",:\/"0123456789.eE+-truefalsnul \u00d8ud83d"#.utf8) + [0x00, 0x1F, 0x7F, 0xC3, 0xA9, 0xF0, 0x9F, 0x98, 0x80]
        for _ in 0..<5_000 {
            var bytes = Array(seeds[Int(rng.next() % UInt64(seeds.count))].utf8)
            for _ in 0..<(1 + rng.next() % 4) {
                let position = Int(rng.next() % UInt64(bytes.count + 1))
                let byte = alphabet[Int(rng.next() % UInt64(alphabet.count))]
                switch rng.next() % 3 {
                case 0 where position < bytes.count: bytes.remove(at: position)
                case 1 where position < bytes.count: bytes[position] = byte
                default: bytes.insert(byte, at: position)
                }
            }
            var parser = JSONParser(bytes)
            guard let value = parser.parseDocument() else { continue }
            var json = JSONWriter()
            json.value(nil, value)
            #expect(JSONValue.parse(json.output) == value, "\(String(decoding: bytes, as: UTF8.self))")
        }
    }

    @Test func aRepeatedKeyKeepsItsFirstValue() {
        let value = JSONValue.parse(#"{"type":"auth","token":"a","type":"sync"}"#)
        #expect(value?["type"] == .string("auth"))
        #expect(JSONValue.array([])["type"] == nil)
    }

    @Test func writerKeepsKeyOrderAndEscapes() {
        var json = JSONWriter()
        json.beginObject()
        json.string("b", "x")
        json.int("a", -1)
        json.beginArray("c")
        json.int(nil, 1)
        json.string(nil, "two")
        json.endArray()
        json.beginObject("d")
        json.endObject()
        json.bool("e", false)
        json.null("f")
        json.string("g", ifPresent: nil)
        json.int("h", ifPresent: 7)
        json.date("t", Date(timeIntervalSince1970: 0))
        json.endObject()
        #expect(json.output == #"{"b":"x","a":-1,"c":[1,"two"],"d":{},"e":false,"f":null,"h":7,"t":"1970-01-01T00:00:00.000Z"}"#)

        let nasty = "\"\\\n\r\t\u{08}\u{0C}\u{01}\u{1F}\u{7F}\u{2028}\u{2029}é😀</script>"
        var text = JSONWriter()
        text.string(nil, nasty)
        #expect(text.output == #""\"\\\n\r\t\b\f\u0001\u001f\u007f\u2028\u2029é😀</script>""#)
        #expect(JSONValue.parse(text.output) == .string(nasty))
    }

    @Test func valuesRoundTrip() {
        let value = JSONValue.object([
            "z": .array([.int(1), .double(2.5), .string("x"), .null, .bool(true)]),
            "a": .object(["nested": .string("\u{0}")]),
        ])
        var json = JSONWriter()
        json.value(nil, value)
        #expect(json.output == #"{"a":{"nested":"\u0000"},"z":[1,2.5,"x",null,true]}"#)
        #expect(JSONValue.parse(json.output) == value)
    }

    @Test func timesAreUTCWithMilliseconds() {
        #expect(RelayTime.format(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00.000Z")
        #expect(RelayTime.format(Date(timeIntervalSince1970: 1_798_262_224.25)) == "2026-12-26T05:17:04.250Z")
        #expect(RelayTime.format(Date(timeIntervalSince1970: 1_709_208_000)) == "2024-02-29T12:00:00.000Z")
        #expect(RelayTime.format(Date(timeIntervalSince1970: -1.5)) == "1969-12-31T23:59:58.500Z")
        #expect(RelayTime.format(Date(timeIntervalSince1970: 951_782_400)) == "2000-02-29T00:00:00.000Z")
        // A hostile server-time tag cannot make a time outside years 1 to 9999.
        #expect(RelayTime.format(Date(timeIntervalSince1970: 1e300)) == "9999-12-31T23:59:59.999Z")
        #expect(RelayTime.format(Date(timeIntervalSince1970: -1e300)) == "0001-01-01T00:00:00.000Z")
    }
}

/// A small seeded generator, so a failure repeats.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
