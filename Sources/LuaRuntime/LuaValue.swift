/// A value passed between Swift and a Lua script.
public enum LuaValue: Sendable {
    case `nil`
    case boolean(Bool)
    case integer(Int64)
    case number(Double)
    /// Bytes that aren't UTF-8 are replaced on the way to Swift.
    case string(String)
    case table(LuaTable)
    case function(LuaFunction)

    public init(_ text: String?) { self = text.map { .string($0) } ?? .nil }

    /// What scripts call the type.
    public var typeName: String {
        switch self {
        case .nil: return "nil"
        case .boolean: return "boolean"
        case .integer, .number: return "number"
        case .string: return "string"
        case .table: return "table"
        case .function: return "function"
        }
    }

    public var isNil: Bool { if case .nil = self { return true } else { return false } }
    public var text: String? { if case .string(let text) = self { return text } else { return nil } }
    public var table: LuaTable? { if case .table(let table) = self { return table } else { return nil } }
    public var function: LuaFunction? { if case .function(let function) = self { return function } else { return nil } }

    /// Any number.
    public var double: Double? {
        switch self {
        case .integer(let value): return Double(value)
        case .number(let value): return value
        default: return nil
        }
    }
}

/// A copy of a Lua table: the items from 1 up, and the fields with text for keys.
public struct LuaTable: Sendable {
    public var items: [LuaValue]
    public var fields: [String: LuaValue]

    public init(items: [LuaValue] = [], fields: [String: LuaValue] = [:]) {
        self.items = items
        self.fields = fields
    }
}

/// What went wrong in a script, for the user: `greet.lua:3: attempt to index a nil value`.
public struct LuaError: Error, CustomStringConvertible, Equatable {
    public let message: String
    /// The script was stopped because it kept running.
    public var timedOut = false

    public init(_ message: String, timedOut: Bool = false) {
        self.message = message
        self.timedOut = timedOut
    }

    public var description: String { message }
}

/// A function of a script, kept so that it can be called later.
@MainActor public final class LuaFunction {
    let reference: Int32
    weak var state: LuaState?

    init(reference: Int32, state: LuaState) {
        self.reference = reference
        self.state = state
    }

    isolated deinit { state?.release(reference) }
}
