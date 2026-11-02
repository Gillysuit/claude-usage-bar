import AppKit

@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var usage: UsageResponse?
    @Published private(set) var plan: String?
    /// Fetched once; the subscription start it carries doesn't change.
    @Published private(set) var profile: Profile?
    @Published private(set) var error: String?
    @Published private(set) var updatedAt: Date?
    @Published private(set) var isLoading = false
    /// Non-error status shown in gray, e.g. when rate limited but older data is still on screen.
    @Published private(set) var notice: String?
    /// Fetches before this are skipped: 60s after a success, or the server's Retry-After after a 429.
    @Published private(set) var nextAllowedFetch: Date?

    /// The endpoint's rate limit is shared with Claude Code itself, so never ask more than once a minute.
    static let minInterval: TimeInterval = 60
    /// A 429's Retry-After is honored up to this. Retrying sooner only earns another 429 on the shared limit,
    /// but an hours-long one would freeze the numbers until then.
    static let maxBackoff: TimeInterval = 60 * 60

    var onUpdate: (() -> Void)?

    /// Highest percent across all limits; drives the menu bar color.
    var peak: Double? { usage?.allLimits.map(\.percent).max() }

    func refresh() async {
        guard !isLoading else { return }
        if let next = nextAllowedFetch, next > Date() {
            usageLog.notice("Skipped fetch, next allowed at \(next, privacy: .public)")
            return
        }
        isLoading = true
        defer {
            isLoading = false
            onUpdate?()
        }
        do {
            let creds = try UsageClient.readCredentials()
            plan = creds.plan
            usage = try await UsageClient.fetch(token: creds.token)
            if profile == nil {
                profile = try? await UsageClient.fetchProfile(token: creds.token)
            }
            updatedAt = Date()
            error = nil
            notice = nil
            nextAllowedFetch = Date().addingTimeInterval(Self.minInterval)
            usageLog.debug("Fetched usage")
        } catch UsageError.rateLimited(let retryAfter) {
            let wait = min(max(retryAfter ?? 0, Self.minInterval), Self.maxBackoff)
            let next = Date().addingTimeInterval(wait)
            nextAllowedFetch = next
            usageLog.notice("Rate limited, waiting \(Int(wait))s until \(next, privacy: .public)")
            error = nil
            notice = updatedAt.map { "Rate limited, showing data from \(shortTime($0))" }
                ?? "Rate limited, retrying after \(shortTime(next))"
        } catch {
            usageLog.error("Fetch failed: \(error.localizedDescription, privacy: .public)")
            self.error = error.localizedDescription
        }
    }
}

/// Time only for today; otherwise prefixed with the day, so data from yesterday doesn't read as fresh.
func shortTime(_ date: Date) -> String {
    let time = date.formatted(date: .omitted, time: .shortened)
    let calendar = Calendar.current
    if calendar.isDateInToday(date) { return time }
    if calendar.isDateInYesterday(date) { return "yesterday \(time)" }
    if calendar.isDateInTomorrow(date) { return "tomorrow \(time)" }
    return "\(date.formatted(.dateTime.month(.abbreviated).day())), \(time)"
}

/// green↔teal under 33%, yellow↔orange under 80%, red↔purple at 80%+.
enum UsageLevel {
    case unknown, low, mid, high

    init(_ percent: Double?) {
        guard let percent else { self = .unknown; return }
        switch percent {
        case ..<33: self = .low
        case ..<80: self = .mid
        default: self = .high
        }
    }

    /// The two colors the lava-lamp dot drifts between; bars use them as a gradient.
    var colors: (NSColor, NSColor) {
        switch self {
        case .unknown: return (.systemGray, .systemGray)
        case .low: return (.systemGreen, .systemTeal)
        case .mid: return (.systemYellow, .systemOrange)
        case .high: return (.systemRed, .systemPurple)
        }
    }
}

/// Day only, in UTC like the billing anniversary it's counted from, so it doesn't slip to the day before in US time zones.
func renewalText(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "EEE MMM d"
    formatter.timeZone = TimeZone(identifier: "UTC")
    return "Renews \(formatter.string(from: date))"
}

func resetText(_ date: Date?) -> String? {
    guard let date else { return nil }
    let seconds = date.timeIntervalSinceNow
    if seconds <= 0 { return "Resets now" }
    if seconds < 24 * 3600 {
        let h = Int(seconds) / 3600
        let m = (Int(seconds) % 3600) / 60
        return h > 0 ? "Resets in \(h)h \(m)m" : "Resets in \(m)m"
    }
    let formatter = DateFormatter()
    formatter.dateFormat = "EEE MMM d, h:mm a"
    return "Resets \(formatter.string(from: date))"
}
