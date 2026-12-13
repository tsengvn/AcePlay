import Foundation

/// Bounded rolling-window reconnect budget with exponential backoff and automatic healthy-playback reset (F3).
public struct ReconnectBudget: Sendable, Equatable {
    public static let defaultBackoffSeconds: [TimeInterval] = [1.0, 2.0, 4.0]
    public static let defaultMaxAttempts: Int = 3
    public static let defaultWindowSeconds: TimeInterval = 60.0
    public static let defaultHealthyResetSeconds: TimeInterval = 30.0

    public let maxAttempts: Int
    public let windowSeconds: TimeInterval
    public let healthyResetSeconds: TimeInterval
    public let backoffSeconds: [TimeInterval]

    private var attemptTimestamps: [TimeInterval] = []
    private var healthySince: TimeInterval?

    public init(
        maxAttempts: Int = ReconnectBudget.defaultMaxAttempts,
        windowSeconds: TimeInterval = ReconnectBudget.defaultWindowSeconds,
        healthyResetSeconds: TimeInterval = ReconnectBudget.defaultHealthyResetSeconds,
        backoffSeconds: [TimeInterval] = ReconnectBudget.defaultBackoffSeconds
    ) {
        self.maxAttempts = max(0, maxAttempts)
        self.windowSeconds = max(0, windowSeconds)
        self.healthyResetSeconds = max(0, healthyResetSeconds)
        self.backoffSeconds = backoffSeconds
    }

    public var recentAttemptCount: Int {
        attemptTimestamps.count
    }

    public mutating func reset() {
        attemptTimestamps.removeAll()
        healthySince = nil
    }

    /// Records a playback health observation (`isHealthy == (isPlaying && !isBuffering)`).
    /// Resets the attempt history once playback has remained healthy for at least `healthyResetSeconds`.
    public mutating func recordPlaybackHealth(isHealthy: Bool, now: TimeInterval) {
        if let since = healthySince, now - since >= healthyResetSeconds {
            attemptTimestamps.removeAll()
        }
        if isHealthy {
            if healthySince == nil {
                healthySince = now
            }
        } else {
            healthySince = nil
        }
    }

    /// Consumes a reconnect slot at monotonic timestamp `now` if within the rolling window budget.
    /// Returns the backoff delay (in seconds) to wait before attempting recovery, or `nil` if exhausted.
    public mutating func consumeAttempt(now: TimeInterval) -> TimeInterval? {
        if let since = healthySince, now - since >= healthyResetSeconds {
            attemptTimestamps.removeAll()
        }
        healthySince = nil

        let cutoff = now - windowSeconds
        attemptTimestamps.removeAll { $0 < cutoff }

        guard attemptTimestamps.count < maxAttempts else {
            return nil
        }

        let index = attemptTimestamps.count
        attemptTimestamps.append(now)
        guard !backoffSeconds.isEmpty else { return 0 }
        return backoffSeconds[min(index, backoffSeconds.count - 1)]
    }
}
