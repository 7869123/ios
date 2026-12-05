import Foundation

/// Binds each Key check to the provider configuration it started with, so a slow check cannot overwrite the status
/// of a configuration saved, replaced, switched or deleted after it began. Pure bookkeeping: no I/O, no clock.
///
/// - `configurationChanged(_:)` is called for every committed save, Key replacement, model switch and deletion.
/// - `begin(_:)` starts a check and supersedes any check of the same provider still running.
/// - `finish(_:)` accepts a result only for the newest check of that provider started under the current version.
public struct KeyCheckTracker: Sendable {
    public struct Ticket: Sendable, Equatable {
        public let provider: ProviderID
        /// The provider's configuration version when the check started.
        public let configurationVersion: UInt64
        let sequence: UInt64
    }

    private var versions: [ProviderID: UInt64] = [:]
    private var latest: [ProviderID: UInt64] = [:]
    private var nextSequence: UInt64 = 0

    public init() {}

    public func configurationVersion(of provider: ProviderID) -> UInt64 { versions[provider, default: 0] }

    /// Every check of this provider started before the change becomes stale.
    public mutating func configurationChanged(_ provider: ProviderID) {
        versions[provider, default: 0] &+= 1
    }

    public mutating func begin(_ provider: ProviderID) -> Ticket {
        nextSequence &+= 1
        latest[provider] = nextSequence
        return Ticket(provider: provider, configurationVersion: versions[provider, default: 0], sequence: nextSequence)
    }

    /// True while the ticket is the newest unfinished check of its provider and the configuration has not changed.
    public func accepts(_ ticket: Ticket) -> Bool {
        ticket.configurationVersion == versions[ticket.provider, default: 0] && latest[ticket.provider] == ticket.sequence
    }

    /// Returns true when the result may be shown; a ticket is accepted at most once.
    public mutating func finish(_ ticket: Ticket) -> Bool {
        guard accepts(ticket) else { return false }
        latest[ticket.provider] = nil
        return true
    }
}
