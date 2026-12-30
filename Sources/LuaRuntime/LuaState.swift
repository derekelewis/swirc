import CLua

/// One Lua interpreter, with the standard library and a global function `host` that calls into Swift.
/// It lives on the main actor, like the client whose scripts it runs.
///
/// Every use of the C functions is `unsafe` because they take pointers to C state. They are valid
/// for as long as `lua` isn't nil, which is until `close()`.
@MainActor @safe public final class LuaState {
    /// Answers `host("name", ...)`. A `LuaError` it throws is raised in the script.
    public typealias Host = @MainActor (_ name: String, _ arguments: [LuaValue]) throws -> LuaValue

    /// Tables nested deeper than this, such as one that contains itself, are not copied.
    static let maxDepth = 32

    private var lua: OpaquePointer?
    private let host: Host
    /// Calls into the script that haven't returned.
    private var depth = 0
    private var closing = false

    public init(host: @escaping Host) throws {
        self.host = host
        let context = unsafe Unmanaged.passUnretained(self).toOpaque()
        // The state never outlives this object: deinit closes it.
        unsafe lua = swirc_lua_new({ context, stack in
            guard let context = unsafe context, let stack = unsafe stack else { return 0 }
            // Lua only runs from this class, so this is the main actor.
            return MainActor.assumeIsolated {
                unsafe Unmanaged<LuaState>.fromOpaque(context).takeUnretainedValue().answer(on: stack)
            }
        }, context)
        guard unsafe lua != nil else { throw LuaError("not enough memory") }
    }

    isolated deinit {
        if let lua = unsafe lua { unsafe swirc_lua_close(lua) }
    }

    public var isClosed: Bool { closing || (unsafe lua == nil) }

    /// Frees the interpreter and everything the script made. While the script is running, that waits
    /// until it returns.
    public func close() {
        closing = true
        guard depth == 0, let lua = unsafe self.lua else { return }
        unsafe self.lua = nil
        unsafe swirc_lua_close(lua)
    }

    // MARK: Running

    /// Compiles and runs source text, giving it `arguments` as `...`. `name` is what errors call it;
    /// one that starts with `=` is for code whose lines errors shouldn't point to.
    @discardableResult
    public func run(_ source: String, name: String, _ arguments: [LuaValue] = [], seconds: Double) throws -> LuaValue {
        let lua = unsafe try open()
        var source = source
        let loaded = source.withUTF8 { bytes in
            unsafe bytes.withMemoryRebound(to: CChar.self) { unsafe swirc_lua_load(lua, $0.baseAddress, $0.count, name.hasPrefix("=") ? name : "@" + name) }
        }
        let stack = unsafe swirc_lua_stack(lua)!
        guard loaded else { throw LuaError(unsafe pop(stack).text ?? "can't be read") }
        return try unsafe finishCall(lua, arguments, on: stack, seconds: seconds)
    }

    /// Calls a function the script gave.
    @discardableResult
    public func call(_ function: LuaFunction, _ arguments: [LuaValue] = [], seconds: Double) throws -> LuaValue {
        let lua = unsafe try open()
        let stack = unsafe swirc_lua_stack(lua)!
        guard unsafe swirc_lua_reserve(stack, 1) else { throw LuaError("stack overflow") }
        unsafe swirc_lua_push_kept(stack, function.reference)
        return try unsafe finishCall(lua, arguments, on: stack, seconds: seconds)
    }

    private func open() throws -> OpaquePointer {
        guard !closing, let lua = unsafe lua else { throw LuaError("the script is not loaded") }
        return unsafe lua
    }

    /// Calls the function on top of the stack.
    private func finishCall(_ lua: OpaquePointer, _ arguments: [LuaValue], on stack: OpaquePointer, seconds: Double) throws -> LuaValue {
        let function = unsafe swirc_lua_count(stack)
        do {
            guard unsafe swirc_lua_reserve(stack, Int32(arguments.count) + 4) else { throw LuaError("stack overflow") }
            for argument in arguments { try unsafe push(argument, on: stack) }
        } catch {
            unsafe swirc_lua_pop(stack, swirc_lua_count(stack) - function + 1)
            throw error
        }
        depth += 1
        let succeeded = unsafe swirc_lua_call(lua, Int32(arguments.count), seconds)
        depth -= 1
        defer { if closing { close() } }
        if succeeded { return try unsafe popResult(stack) }
        throw LuaError(unsafe pop(stack).text ?? "unknown error", timedOut: unsafe swirc_lua_timed_out(lua))
    }

    /// Answers one `host(name, ...)`. Returns the number of results, or -1 with a message on the stack.
    private func answer(on stack: OpaquePointer) -> Int32 {
        do {
            let count = unsafe swirc_lua_count(stack)
            guard count > 0, unsafe swirc_lua_reserve(stack, 8), let name = try unsafe value(at: 1, on: stack).text else {
                throw LuaError("host needs a name")
            }
            let arguments = count < 2 ? [] : try (2...count).map { try unsafe value(at: $0, on: stack) }
            try unsafe push(try host(name, arguments), on: stack)
            return 1
        } catch {
            let message = (error as? LuaError)?.message ?? "\(error)"
            unsafe pushText(message, on: stack)
            return -1
        }
    }

    /// Lets go of a function; see `LuaFunction`.
    func release(_ reference: Int32) {
        guard let lua = unsafe lua else { return }
        unsafe swirc_lua_release(swirc_lua_stack(lua), reference)
    }

    // MARK: Values

    private func pop(_ stack: OpaquePointer) -> LuaValue {
        defer { unsafe swirc_lua_pop(stack, 1) }
        return (try? unsafe value(at: -1, on: stack)) ?? .nil
    }

    private func popResult(_ stack: OpaquePointer) throws -> LuaValue {
        defer { unsafe swirc_lua_pop(stack, 1) }
        return try unsafe value(at: -1, on: stack)
    }

    private func value(at index: Int32, on stack: OpaquePointer, depth: Int = 0) throws -> LuaValue {
        switch Int(unsafe swirc_lua_kind(stack, index)) {
        case SWIRC_LUA_NIL: return .nil
        case SWIRC_LUA_BOOLEAN: return .boolean(unsafe swirc_lua_boolean(stack, index))
        case SWIRC_LUA_INTEGER: return .integer(unsafe swirc_lua_integer(stack, index))
        case SWIRC_LUA_NUMBER: return .number(unsafe swirc_lua_number(stack, index))
        case SWIRC_LUA_STRING:
            var length = 0
            // Copied before the value leaves the stack.
            guard let bytes = unsafe swirc_lua_string(stack, index, &length) else { return .string("") }
            return unsafe .string(String(decoding: UnsafeRawBufferPointer(start: bytes, count: length), as: UTF8.self))
        case SWIRC_LUA_FUNCTION:
            guard unsafe swirc_lua_reserve(stack, 2) else { throw LuaError("stack overflow") }
            unsafe swirc_lua_push_copy(stack, index)
            return .function(LuaFunction(reference: unsafe swirc_lua_keep(stack), state: self))
        case SWIRC_LUA_TABLE:
            guard depth < Self.maxDepth else { throw LuaError("a table is nested too deeply, or contains itself") }
            return .table(try unsafe table(at: swirc_lua_absolute(stack, index), on: stack, depth: depth))
        default: throw LuaError("only text, numbers, booleans, tables and functions can be passed to swirc")
        }
    }

    private func table(at index: Int32, on stack: OpaquePointer, depth: Int) throws -> LuaTable {
        guard unsafe swirc_lua_reserve(stack, 6) else { throw LuaError("stack overflow") }
        let top = unsafe swirc_lua_count(stack)
        // A thrown error leaves the key and value behind.
        defer { unsafe swirc_lua_pop(stack, swirc_lua_count(stack) - top) }
        var table = LuaTable()
        var numbered: [Int64: LuaValue] = [:]
        unsafe swirc_lua_push_nil(stack)
        while unsafe swirc_lua_next(stack, index) {
            let value = try unsafe value(at: -1, on: stack, depth: depth + 1)
            switch try unsafe self.value(at: -2, on: stack, depth: depth + 1) {
            case .string(let key): table.fields[key] = value
            case .integer(let position) where position == Int64(table.items.count) + 1: table.items.append(value)
            case .integer(let position): numbered[position] = value
            default: throw LuaError("table keys must be text or whole numbers")
            }
            unsafe swirc_lua_pop(stack, 1)
        }
        while let next = numbered.removeValue(forKey: Int64(table.items.count) + 1) { table.items.append(next) }
        guard numbered.isEmpty else { throw LuaError("a list must be numbered from 1 without gaps") }
        return table
    }

    private func push(_ value: LuaValue, on stack: OpaquePointer, depth: Int = 0) throws {
        switch value {
        case .nil: unsafe swirc_lua_push_nil(stack)
        case .boolean(let value): unsafe swirc_lua_push_boolean(stack, value)
        case .integer(let value): unsafe swirc_lua_push_integer(stack, value)
        case .number(let value): unsafe swirc_lua_push_number(stack, value)
        case .string(let text): unsafe pushText(text, on: stack)
        case .function(let function):
            guard function.state === self else { throw LuaError("a function of another script") }
            unsafe swirc_lua_push_kept(stack, function.reference)
        case .table(let table):
            guard depth < Self.maxDepth, unsafe swirc_lua_reserve(stack, 6) else { throw LuaError("a table is nested too deeply") }
            unsafe swirc_lua_push_table(stack, Int32(clamping: table.items.count), Int32(clamping: table.fields.count))
            let index = unsafe swirc_lua_count(stack)
            for (offset, item) in table.items.enumerated() {
                try unsafe push(item, on: stack, depth: depth + 1)
                unsafe swirc_lua_set_item(stack, index, Int64(offset) + 1)
            }
            for (key, field) in table.fields {
                unsafe pushText(key, on: stack)
                try unsafe push(field, on: stack, depth: depth + 1)
                unsafe swirc_lua_set_field(stack, index)
            }
        }
    }

    private func pushText(_ text: String, on stack: OpaquePointer) {
        var text = text
        text.withUTF8 { bytes in
            unsafe bytes.withMemoryRebound(to: CChar.self) { unsafe swirc_lua_push_string(stack, $0.baseAddress, $0.count) }
        }
    }
}
