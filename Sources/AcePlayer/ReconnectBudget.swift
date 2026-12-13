import Foundation

/// Bounded consecutive reconnect budget with exponential backoff and healthy-playback reset.
public struct ReconnectBudget: Sendable, Equatable {
    public static let defaultBackoffSeconds: [TimeInterval] = [1.0, 2.0, 4.0]
    public static let defaultMaxAttempts: Int = 3
    public static let defaultHealthyResetSeconds: TimeInterval = 30.0

    public let maxAttempts: Int
    public let healthyResetSeconds: TimeInterval
    public let backoffSeconds: [TimeInterval]

    public private(set) var attempts: Int = 0
    private var healthySince: ContinuousClock.Instant?

    public init(
        maxAttempts: Int = ReconnectBudget.defaultMaxAttempts,
        healthyResetSeconds: TimeInterval = ReconnectBudget.defaultHealthyResetSeconds,
        backoffSeconds: [TimeInterval] = ReconnectBudget.defaultBackoffSeconds
    ) {
        self.maxAttempts = max(0, maxAttempts)
        self.healthyResetSeconds = max(0, healthyResetSeconds)
        self.backoffSeconds = backoffSeconds
    }

    public mutating func reset() {
        attempts = 0
        healthySince = nil
    }

    /// Returns `true` once continuous healthy playback (`isPlaying && !isBuffering`) reaches `healthyResetSeconds`.
    @discardableResult
    public mutating func recordPlaybackHealth(
        isPlaying: Bool,
        isBuffering: Bool,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        guard isPlaying && !isBuffering else {
            healthySince = nil
            return false
        }
        let since = healthySince ?? now
        healthySince = since
        if since.duration(to: now) >= .seconds(healthyResetSeconds) {
            attempts = 0
            return true
        }
        return false
    }

    public mutating func consumeAttempt() -> TimeInterval? {
        healthySince = nil
        guard attempts < maxAttempts else {
            return nil
        }

        let index = attempts
        attempts += 1
        guard !backoffSeconds.isEmpty else { return 0 }
        return backoffSeconds[min(index, backoffSeconds.count - 1)]
    }
}
