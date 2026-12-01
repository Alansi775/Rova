import Foundation

/// One shared allowance for every MapKit directions request the app makes.
///
/// Apple throttles an app to 50 directions requests in any 60-second window,
/// app-wide. ROVA has three separate consumers of that one allowance — road
/// geometry for bus patterns, measured walking times, and walking geometry on
/// the map — and until this existed none of them knew the others were asking.
/// Each paced itself in isolation, which is no pacing at all: the logs filled
/// with `BurstThrottler ... maxRequests = 50`, and once Apple started refusing,
/// every refusal came back as a route that could not be drawn.
///
/// The ceiling here is deliberately below Apple's. A limiter that aims exactly
/// at the published limit hits it, because the window is Apple's clock and not
/// ours, and because the map itself issues requests we never see.
///
/// Requests are also spaced rather than merely counted. Fifty at once followed
/// by a minute of silence satisfies any counter and still trips a burst
/// throttler, which is the behaviour this type was written to stop.
actor DirectionsBudget {
    static let shared = DirectionsBudget()

    /// Requests per minute we allow ourselves, against Apple's 50.
    static let perMinute: Double = 36

    /// How far ahead a caller will wait for a slot before giving up. Beyond
    /// this the queue is long enough that the answer would arrive after the
    /// rider has stopped caring, and enrichment that arrives too late is worse
    /// than the labelled estimate it was meant to replace.
    static let maxWait: TimeInterval = 25

    private let spacing: TimeInterval = 60 / perMinute
    private var nextSlot = Date.distantPast

    /// Wait for a slot. Returns false when the queue is too long to be worth
    /// joining, in which case the caller must keep whatever it already had.
    func take() async -> Bool {
        let now = Date()
        let slot = max(now, nextSlot)
        let wait = slot.timeIntervalSince(now)
        guard wait <= Self.maxWait else { return false }
        nextSlot = slot.addingTimeInterval(spacing)
        if wait > 0 {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
        return true
    }
}

/// Remembers which directions requests have already failed.
///
/// This is the half that actually caused the burst. All three consumers threw
/// a failure away: nothing was cached, the in-flight marker was cleared, and
/// the very next read asked again. In `WalkTimes` that read comes from a
/// computed property the views evaluate on every redraw, so a refusal was
/// retried within milliseconds, which produced another refusal. Being
/// throttled was self-sustaining — the app could not stop asking, and so it
/// could never be allowed to succeed.
///
/// A remembered failure breaks the loop. The delay grows with each attempt,
/// because a route Apple will not produce twice is usually a route it cannot
/// produce at all, and the rider is better served by the estimate than by the
/// app spending its whole allowance rediscovering that.
struct DirectionsFailures {
    private var attempts: [String: Int] = [:]
    private var retryAt: [String: Date] = [:]

    /// True when this key failed recently enough that asking again is waste.
    func isCoolingDown(_ key: String) -> Bool {
        guard let at = retryAt[key] else { return false }
        return at > Date()
    }

    mutating func recordFailure(_ key: String) {
        let n = (attempts[key] ?? 0) + 1
        attempts[key] = n
        // 15s, 60s, 240s, then a quarter of an hour and no further.
        let delay = min(900, 15 * pow(4, Double(n - 1)))
        retryAt[key] = Date().addingTimeInterval(delay)
    }

    mutating func recordSuccess(_ key: String) {
        attempts[key] = nil
        retryAt[key] = nil
    }
}
