import Foundation

/// GET /api/sync/pull
struct PullResponse: Decodable, Sendable {
    struct Deletion: Decodable, Sendable {
        var tableName: String
        var rowId: String
        /// nil from a server older than this app
        var deletedAt: String?
    }

    struct Tables: Decodable, Sendable {
        var accounts: [Account]
        var payees: [Payee]
        var bills: [Bill]
        var rules: [BillMatchRule]
        var occurrences: [BillOccurrence]
        var transactions: [LedgerTransaction]
        var extras: [ExtraIncome]
        var buckets: [PiggyBucket]
        var plans: [MonthPlan]

        enum CodingKeys: String, CodingKey {
            case accounts = "Account", payees = "Payee", bills = "Bill", rules = "BillMatchRule"
            case occurrences = "BillOccurrence", transactions = "Transaction", extras = "ExtraIncome"
            case buckets = "PiggyBucket", plans = "MonthPlan"
        }

        /// parents before children
        var all: [any SyncedRecord] {
            let groups: [[any SyncedRecord]] = [
                accounts, payees, bills, rules, occurrences, transactions, extras, buckets, plans,
            ]
            return groups.flatMap { $0 }
        }
    }

    var cursor: String
    /// true = this is everything; replace the local copy
    var full: Bool
    var tables: Tables
    var deletions: [Deletion]
}

/// POST /api/sync/push (PushResult in lib/sync.ts)
struct PushResponse: Decodable, Sendable {
    struct Remap: Decodable, Sendable {
        var table: String
        var clientId: String
        var serverId: String
    }

    /// The server's row stood over the phone's.
    struct Override: Decodable, Sendable {
        var table: String
        /// nil for a table this version doesn't know
        var row: (any SyncedRecord)?

        enum CodingKeys: CodingKey { case table, row }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            table = try c.decode(String.self, forKey: .table)
            let type = LocalStore.tables.first { $0.databaseTableName == table }
            row = try type.map { try $0.init(from: c.superDecoder(forKey: .row)) }
        }
    }

    struct Dropped: Decodable, Sendable {
        var table: String
        var id: String
        var reason: String
    }

    var applied: Int
    var overrides: [Override]
    var remaps: [Remap]
    var dropped: [Dropped]
}

enum SyncError: LocalizedError, Equatable {
    case badAddress
    case signInNeeded
    case wrongPassword
    case refused(String)
    case unreachable(String)
    case unexpectedReply
    /// The server refused one row of a push, and so the whole push.
    case pushRejected(table: String, id: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .badAddress: "That server address doesn't look right."
        case .signInNeeded: "The server wants your password again. Sign in under Settings."
        case .wrongPassword: "Incorrect password."
        case .refused(let message): message
        case .unreachable(let reason): "Can't reach the server. \(reason)"
        case .unexpectedReply: "The server sent something this app doesn't understand. It may need an update."
        case .pushRejected(_, _, let reason): "The server refused a change: \(reason)"
        }
    }
}

/// The server side of sync (app/api/sync, app/api/auth/token).
struct SyncAPI: Sendable {
    let server: URL
    var token: String?

    /// Accepts "example.com" as well as a full URL; returns the bare origin.
    static func serverURL(from text: String) throws -> URL {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = parts.host, !host.isEmpty
        else { throw SyncError.badAddress }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = parts.port
        guard let url = origin.url else { throw SyncError.badAddress }
        return url
    }

    func signIn(password: String) async throws -> String {
        struct Reply: Decodable { var token: String }
        var request = URLRequest(url: server.appending(path: "api/auth/token"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["password": password])
        let (data, status) = try await send(request)
        if status == 401 { throw SyncError.wrongPassword }
        return try decode(Reply.self, data, status).token
    }

    func pull(since cursor: String?) async throws -> PullResponse {
        var url = server.appending(path: "api/sync/pull")
        if let cursor { url.append(queryItems: [URLQueryItem(name: "since", value: cursor)]) }
        var request = URLRequest(url: url)
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, status) = try await send(request)
        if status == 401 { throw SyncError.signInNeeded }
        return try decode(PullResponse.self, data, status)
    }

    func push(_ changes: [OutgoingChange]) async throws -> PushResponse {
        struct Body: Encodable { var changes: [OutgoingChange] }
        struct Refusal: Decodable {
            struct Rejected: Decodable { var table: String; var id: String; var reason: String }
            var rejected: Rejected?
        }
        var request = URLRequest(url: server.appending(path: "api/sync/push"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONEncoder().encode(Body(changes: changes))
        let (data, status) = try await send(request)
        if status == 401 { throw SyncError.signInNeeded }
        if status == 400, let r = (try? JSONDecoder().decode(Refusal.self, from: data))?.rejected {
            throw SyncError.pushRejected(table: r.table, id: r.id, reason: r.reason)
        }
        return try decode(PushResponse.self, data, status)
    }

    // No cookies and no cache: the token is the whole session, and a cached pull
    // would be a stale budget.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    private func send(_ request: URLRequest) async throws -> (Data, Int) {
        do {
            let (data, response) = try await Self.session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw SyncError.unexpectedReply }
            return (data, http.statusCode)
        } catch let error as URLError where error.code != .cancelled {
            throw SyncError.unreachable(error.localizedDescription)
        }
    }

    private struct Problem: Decodable { var error: String }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data, _ status: Int) throws -> T {
        guard status == 200 else {
            if let problem = try? JSONDecoder().decode(Problem.self, from: data) { throw SyncError.refused(problem.error) }
            throw SyncError.refused("The server had a problem (\(status)).")
        }
        do { return try JSONDecoder().decode(type, from: data) } catch { throw SyncError.unexpectedReply }
    }
}
