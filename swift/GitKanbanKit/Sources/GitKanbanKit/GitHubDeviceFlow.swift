import Foundation

public enum GitHubDeviceFlowState: Equatable, Sendable {
    case idle
    case requesting
    case waiting
    case authorized
    case cancelled
    case expired
    case denied
    case failed
}

public enum GitHubDeviceFlowEvent: Equatable, Sendable {
    case begin
    case challengeReceived
    case authorized
    case cancel
    case expire
    case deny
    case fail
}

public struct GitHubDeviceFlowStateMachine: Sendable {
    public private(set) var state: GitHubDeviceFlowState = .idle

    public init() {}

    public mutating func apply(_ event: GitHubDeviceFlowEvent) {
        switch (state, event) {
        case (_, .begin): state = .requesting
        case (.requesting, .challengeReceived): state = .waiting
        case (.waiting, .authorized): state = .authorized
        case (.waiting, .cancel): state = .cancelled
        case (.waiting, .expire): state = .expired
        case (.waiting, .deny): state = .denied
        case (.requesting, .cancel), (.requesting, .fail), (.waiting, .fail): state = event == .cancel ? .cancelled : .failed
        default: break
        }
    }
}
