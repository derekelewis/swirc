import Testing
@testable import LuaRuntime

/// Records what a script passes to `host("note", ...)`.
@MainActor private final class Notes {
    var values: [LuaValue] = []
    var texts: [String] { values.compactMap(\.text) }
}

@MainActor private func makeState(_ notes: Notes? = nil) throws -> LuaState {
    try LuaState { name, arguments in
        switch name {
        case "note": notes?.values += arguments; return .nil
        case "echo": return arguments.first ?? .nil
        default: throw LuaError("no \(name)")
        }
    }
}

@MainActor @Suite struct LuaStateTests {
    @Test func passesValuesBothWays() throws {
        let state = try makeState()
        let value = try state.run("""
        return host("echo", { "one", 2, 2.5, true, name = "é \\0 end", nested = { "x" } })
        """, name: "test.lua", seconds: 1)
        let table = try #require(value.table)
        #expect(table.items.count == 4)
        #expect(table.items[0].text == "one")
        #expect(table.items[1].double == 2)
        #expect(table.items[2].double == 2.5)
        #expect(table.fields["name"]?.text == "é \0 end")
        #expect(table.fields["nested"]?.table?.items.first?.text == "x")
    }

    @Test func callsFunctionsLater() throws {
        let notes = Notes()
        let state = try makeState(notes)
        let function = try #require(try state.run("return function(a, b) host('note', a .. b.name) end",
                                                  name: "test.lua", seconds: 1).function)
        try state.call(function, [.string("hi "), .table(LuaTable(fields: ["name": .string("bob")]))], seconds: 1)
        #expect(notes.texts == ["hi bob"])
        #expect(try state.run("return select(2, ...)", name: "t", [.nil, .integer(7)], seconds: 1).double == 7)
    }

    @Test func errorsNameTheLine() throws {
        let state = try makeState()
        #expect(throws: LuaError("test.lua:2: attempt to index a nil value (local 'x')")) {
            try state.run("local x\nreturn x.y", name: "test.lua", seconds: 1)
        }
        #expect(throws: LuaError.self) { try state.run("return )", name: "test.lua", seconds: 1) }
        // What Swift throws can be caught in Lua, and swirc goes on either way.
        let caught = try state.run("local ok, why = pcall(host, 'missing') return tostring(ok) .. ' ' .. why", name: "t", seconds: 1)
        #expect(caught.text == "false t:1: no missing")
        // Functions that wrap `host` aren't where the mistake is.
        try state.run("function wrapped() host('missing') end", name: "=wrapper", seconds: 1)
        #expect(throws: LuaError("t:2: no missing")) { try state.run("\nwrapped()", name: "t", seconds: 1) }
        // An error value that isn't text, and one that fails to describe itself.
        #expect(throws: LuaError.self) { try state.run("error({})", name: "t", seconds: 1) }
        #expect(throws: LuaError.self) {
            try state.run("error(setmetatable({}, { __tostring = function() error('no') end }))", name: "t", seconds: 1)
        }
        #expect(try state.run("return 1", name: "t", seconds: 1).double == 1)
    }

    @Test func stopsWhatNeverEnds() throws {
        let state = try makeState()
        for loop in ["while true do end",
                     "while true do pcall(function() while true do end end) end",
                     "coroutine.wrap(function() while true do end end)()"] {
            do {
                try state.run(loop, name: "t", seconds: 0.05)
                Issue.record("\(loop) returned")
            } catch let error as LuaError {
                #expect(error.timedOut, "\(error)")
            }
        }
        // The next call has its own time.
        #expect(try state.run("local n = 0 for i = 1, 100000 do n = n + 1 end return n", name: "t", seconds: 1).double == 100_000)
    }

    @Test func survivesRunawayScripts() throws {
        let state = try makeState()
        #expect(throws: LuaError.self) { try state.run("local function f() return 1 + f() end return f()", name: "t", seconds: 1) }
        #expect(throws: LuaError.self) { try state.run("return ('x'):rep(1 << 46)", name: "t", seconds: 1) }
        #expect(throws: LuaError.self) { try state.run("local t = {} t[1] = t host('note', t)", name: "t", seconds: 1) }
        #expect(throws: LuaError.self) { try state.run("host('note', io.stdout)", name: "t", seconds: 1) }
        #expect(throws: LuaError.self) { try state.run("host('note', { [1.5] = 1 })", name: "t", seconds: 1) }
        #expect(throws: LuaError.self) { try state.run("host('note', { [3] = 1 })", name: "t", seconds: 1) }
        #expect(throws: LuaError.self) { try state.run("host()", name: "t", seconds: 1) }
    }

    @Test func nestsCallsAndCoroutines() throws {
        // The host calls back into the script while a coroutine of it is running.
        @MainActor final class Box { var state: LuaState?; var function: LuaFunction? }
        let box = Box()
        let state = try LuaState { name, arguments in
            if name == "keep" { box.function = arguments.first?.function; return .nil }
            guard let state = box.state, let function = box.function else { return .nil }
            return try state.call(function, arguments, seconds: 1)
        }
        box.state = state
        defer { box.state = nil }
        let value = try state.run("""
        host("keep", function(n) if n == 0 then return "done" end return host("again", n - 1) end)
        local c = coroutine.wrap(function() coroutine.yield(host("again", 5)) end)
        return c()
        """, name: "t", seconds: 1)
        #expect(value.text == "done")
        // An error deep inside comes back out as an error.
        #expect(throws: LuaError.self) {
            try state.run("host('keep', function() error('deep') end) host('again', 1)", name: "t", seconds: 1)
        }
    }

    @Test func closesWhileRunning() throws {
        @MainActor final class Box { weak var state: LuaState? }
        let box = Box()
        let state = try LuaState { name, _ in
            if name == "close" { box.state?.close() }
            return .nil
        }
        box.state = state
        let value = try state.run("setmetatable({}, { __gc = function() host('late') end }) host('close') return 'ended'", name: "t", seconds: 1)
        #expect(value.text == "ended")
        #expect(state.isClosed)
        #expect(throws: LuaError.self) { try state.run("return 1", name: "t", seconds: 1) }
    }

    @Test func keepsManyFunctions() throws {
        let state = try makeState()
        for _ in 0..<5_000 {
            _ = try state.run("return { function() return 1 end }", name: "t", seconds: 1)
        }
        let kept = try #require(try state.run("return function() return 'still here' end", name: "t", seconds: 1).function)
        try state.run("collectgarbage()", name: "t", seconds: 1)
        #expect(try state.call(kept, seconds: 1).text == "still here")
    }
}
