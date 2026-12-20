import Foundation
import JavaScriptCore

/// The website's budget math (lib/core), bundled into core.js and run in
/// JavaScriptCore. An actor, so it stays off the main thread and the JS context
/// is only ever touched by one caller at a time. Functions and their inputs are
/// documented in lib/core/native-entry.ts. No budget arithmetic belongs in Swift.
actor BudgetCore {
    struct Failure: LocalizedError {
        let function: String
        let message: String
        var errorDescription: String? { "Budget math failed (\(function)): \(message)" }
    }

    private let entry: JSValue

    init(script: String) throws {
        guard let context = JSContext() else { throw Failure(function: "load", message: "no JavaScript engine") }
        context.evaluateScript(script)
        if let exception = context.exception { throw Failure(function: "load", message: "\(exception)") }
        guard let entry = context.objectForKeyedSubscript("MoneyMotionCore")?.objectForKeyedSubscript("call"),
              !entry.isUndefined
        else { throw Failure(function: "load", message: "core.js has no MoneyMotionCore.call") }
        self.entry = entry
    }

    init() throws {
        guard let url = Bundle.main.url(forResource: "core", withExtension: "js") else {
            throw Failure(function: "load", message: "core.js is missing from the app")
        }
        try self.init(script: String(contentsOf: url, encoding: .utf8))
    }

    func call<Output: Decodable & Sendable>(_ function: String, _ input: some Encodable & Sendable) throws -> Output {
        let json = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
        guard let reply = entry.call(withArguments: [function, json])?.toString() else {
            throw Failure(function: function, message: "no reply")
        }
        let decoded = try JSONDecoder().decode(Reply<Output>.self, from: Data(reply.utf8))
        switch decoded {
        case .success(let value): return value
        case .failure(let message): throw Failure(function: function, message: message)
        }
    }

    /// {"ok":true,"value":...} or {"ok":false,"error":"..."}
    private enum Reply<Value: Decodable>: Decodable {
        case success(Value)
        case failure(String)

        enum CodingKeys: CodingKey { case ok, value, error }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if try c.decode(Bool.self, forKey: .ok) {
                self = .success(try c.decode(Value.self, forKey: .value))
            } else {
                self = .failure(try c.decode(String.self, forKey: .error))
            }
        }
    }
}
