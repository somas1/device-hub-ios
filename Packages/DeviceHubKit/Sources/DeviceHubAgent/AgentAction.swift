import Foundation

/// The entire payload the daemon gives to the action log.
public struct AgentAction: Encodable, Sendable {
    public let time: Date
    public let verb: AgentVerb
    private let coordinates: [AgentNumber: Int]?

    package init(time: Date, verb: AgentVerb, coordinates: [AgentNumber: Int]? = nil) {
        self.time = time
        self.verb = verb
        self.coordinates = coordinates
    }

    private enum CodingKeys: String, CodingKey {
        case time, verb, x, y, x1, y1, x2, y2
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(time, forKey: .time)
        try fields.encode(verb, forKey: .verb)
        for (number, value) in coordinates ?? [:] {
            if let key = CodingKeys(rawValue: number.rawValue) {
                try fields.encode(value, forKey: key)
            }
        }
    }
}

/// Policy supplied by the daemon for one input request.
struct AgentInputAdmission: Sendable {
    let verb: AgentVerb
    let coordinates: [AgentNumber: Int]?
    let rateLimit: Int
    let record: @Sendable (AgentAction) throws -> Void
}
