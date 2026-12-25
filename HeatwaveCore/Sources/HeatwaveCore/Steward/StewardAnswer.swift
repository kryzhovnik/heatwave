import Foundation

/// The JSON object that ends every turn of the steward (`instructions.md`, "Answer").
/// Anything else is an error, and an error never causes an action.
public struct StewardAnswer: Codable, Sendable, Equatable {
    public struct Ask: Codable, Sendable, Equatable {
        public var key: String
        public var to: String
        public var text: String

        public init(key: String, to: String, text: String) {
            self.key = key
            self.to = to
            self.text = text
        }
    }

    public struct Notify: Codable, Sendable, Equatable {
        public var key: String
        public var text: String

        public init(key: String, text: String) {
            self.key = key
            self.text = text
        }
    }

    public struct UseCase: Codable, Sendable, Equatable {
        public var situation: String
        public var decision: String
        public var outcome: String
        public var better: String

        public init(situation: String, decision: String, outcome: String, better: String) {
            self.situation = situation
            self.decision = decision
            self.outcome = outcome
            self.better = better
        }
    }

    public var asks: [Ask]
    public var notify: Notify?
    public var journal: [String]
    /// Only in the answer to an `outcome` wake.
    public var useCase: UseCase?

    enum CodingKeys: String, CodingKey {
        case asks, notify, journal
        case useCase = "use_case"
    }

    public init(asks: [Ask] = [], notify: Notify? = nil, journal: [String] = [], useCase: UseCase? = nil) {
        self.asks = asks
        self.notify = notify
        self.journal = journal
        self.useCase = useCase
    }

    public struct Malformed: Error, Equatable, Sendable, CustomStringConvertible {
        public var description: String
        public init(_ description: String) { self.description = description }
    }

    static let askLimit = 3
    static let textLimit = 1_200
    static let noticeLimit = 400
    static let journalLimit = 10

    static func decode<Value: Decodable>(_ type: Value.Type, from text: String) throws -> Value {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("```"), body.hasSuffix("```"), let line = body.firstIndex(of: "\n") {
            body = String(body[body.index(after: line)...].dropLast(3))
        }
        return try JSONDecoder().decode(type, from: Data(body.utf8))
    }

    /// The whole text must be the object; a Markdown fence around it is allowed.
    public static func parse(_ text: String) throws(Malformed) -> StewardAnswer {
        let answer: StewardAnswer
        do {
            answer = try decode(StewardAnswer.self, from: text)
        } catch {
            throw Malformed("the answer is not the expected JSON object")
        }
        func blank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if answer.asks.count > askLimit { throw Malformed("\(answer.asks.count) asks in one answer") }
        for ask in answer.asks where blank(ask.key) || blank(ask.to) || blank(ask.text) || ask.text.count > textLimit {
            throw Malformed("an ask without a key, a receiver or a usable text")
        }
        if let notify = answer.notify, blank(notify.key) || blank(notify.text) || notify.text.count > noticeLimit {
            throw Malformed("a notification without a key or a usable text")
        }
        if answer.journal.count > journalLimit { throw Malformed("\(answer.journal.count) journal lines") }
        return answer
    }
}

/// An event on the steward's stdout (`--output-format stream-json`).
public enum StewardEvent: Sendable, Equatable {
    case started(tools: [String])
    /// The steward called SendMessage. Claude Code runs the call before the answer.
    case send(id: String, to: String, text: String)
    /// The result of a tool call.
    case toolResult(id: String, failed: Bool)
    case result(Result)
    case other

    public struct Result: Sendable, Equatable {
        public var text: String
        public var isError: Bool
        /// Tokens of the last model call: the size of the context.
        public var contextTokens: Int
        /// Of the whole session so far.
        public var costUSD: Double
        /// The session whose message started the turn; nil when Heatwave did.
        public var peer: Peer?

        public init(text: String, isError: Bool = false, contextTokens: Int = 0, costUSD: Double = 0, peer: Peer? = nil) {
            self.text = text
            self.isError = isError
            self.contextTokens = contextTokens
            self.costUSD = costUSD
            self.peer = peer
        }
    }

    public struct Peer: Sendable, Equatable {
        public var name: String
        public var pid: Int32?
        public var body: String

        public init(name: String, pid: Int32?, body: String) {
            self.name = name
            self.pid = pid
            self.body = body
        }
    }

    /// One line can hold several content blocks, so it gives several events.
    public static func parse(_ line: Data) -> [StewardEvent] {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return [.other] }
        let blocks = ((object["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
        switch object["type"] as? String {
        case "system" where object["subtype"] as? String == "init":
            return [.started(tools: object["tools"] as? [String] ?? [])]
        case "assistant":
            return blocks.compactMap { block in
                guard block["type"] as? String == "tool_use", block["name"] as? String == "SendMessage",
                      let input = block["input"] as? [String: Any] else { return nil }
                return .send(
                    id: block["id"] as? String ?? "", to: input["to"] as? String ?? "",
                    text: input["message"] as? String ?? ""
                )
            }
        case "user":
            return blocks.compactMap { block in
                guard block["type"] as? String == "tool_result", let id = block["tool_use_id"] as? String else { return nil }
                let texts = (block["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }
                let text = texts?.joined() ?? block["content"] as? String ?? ""
                let failed = block["is_error"] as? Bool == true || text.contains(#""success":false"#)
                return .toolResult(id: id, failed: failed)
            }
        case "result":
            let usage = object["usage"] as? [String: Any]
            let last = (usage?["iterations"] as? [[String: Any]])?.last ?? usage ?? [:]
            let keys = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens"]
            var peer: Peer?
            if let origin = object["origin"] as? [String: Any], origin["kind"] as? String == "peer" {
                peer = Peer(
                    name: origin["name"] as? String ?? "", pid: (origin["verifiedPeerPid"] as? Int).map(Int32.init(truncatingIfNeeded:)),
                    body: origin["body"] as? String ?? ""
                )
            }
            let subtype = object["subtype"] as? String ?? ""
            let isError = object["is_error"] as? Bool ?? (subtype != "success")
            return [.result(Result(
                // An error such as `error_max_budget_usd` has no text of its own.
                text: object["result"] as? String ?? (isError ? "Claude Code reported \(subtype)" : ""), isError: isError,
                contextTokens: keys.reduce(0) { $0 + (last[$1] as? Int ?? 0) },
                costUSD: object["total_cost_usd"] as? Double ?? 0, peer: peer
            ))]
        default:
            return [.other]
        }
    }
}
