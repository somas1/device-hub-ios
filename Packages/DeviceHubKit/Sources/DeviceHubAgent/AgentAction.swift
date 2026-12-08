import Foundation

/// The entire payload the daemon gives to the action log.
public struct AgentAction: Encodable, Sendable {
    public let time: Date
    public let verb: AgentVerb

    package init(time: Date, verb: AgentVerb) {
        self.time = time
        self.verb = verb
    }
}

/// Policy supplied by the daemon for one input request.
struct AgentInputAdmission: Sendable {
    let verb: AgentVerb
    let rateLimit: Int
    let record: @Sendable (AgentAction) throws -> Void
}
