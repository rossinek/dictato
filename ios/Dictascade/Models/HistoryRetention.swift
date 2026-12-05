import Foundation

/// Settings → History → Delete History After: entries older than this are deleted
/// automatically. Identical copies in the macOS and iOS apps; the logic is pure
/// (unit-tested in HistoryRetentionTests).
enum HistoryRetention: String, CaseIterable, Identifiable {
    case tenMinutes
    case thirtyMinutes
    case oneHour
    case fourHours
    case oneDay
    case sevenDays
    case thirtyDays
    case never

    static let defaultsKey = "historyRetention"

    static var current: HistoryRetention {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .never
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tenMinutes: "10 minutes"
        case .thirtyMinutes: "30 minutes"
        case .oneHour: "1 hour"
        case .fourHours: "4 hours"
        case .oneDay: "1 day"
        case .sevenDays: "7 days"
        case .thirtyDays: "30 days"
        case .never: "Never"
        }
    }

    /// nil = keep forever.
    var interval: TimeInterval? {
        switch self {
        case .tenMinutes: 10 * 60
        case .thirtyMinutes: 30 * 60
        case .oneHour: 3600
        case .fourHours: 4 * 3600
        case .oneDay: 86_400
        case .sevenDays: 7 * 86_400
        case .thirtyDays: 30 * 86_400
        case .never: nil
        }
    }

    /// An item whose retention clock started at `since`.
    struct Item<ID: Hashable> {
        let id: ID
        let since: Date
    }

    struct Plan<ID: Hashable> {
        /// Items to delete now.
        var expired: [ID]
        /// When the next of the kept items expires; nil = nothing to wait for.
        var nextExpiry: Date?
    }

    /// Splits `items` into those that expired by `now` and the moment the next one does.
    func plan<ID: Hashable>(_ items: [Item<ID>], now: Date) -> Plan<ID> {
        guard let interval else { return Plan(expired: [], nextExpiry: nil) }
        var expired: [ID] = []
        var nextExpiry: Date?
        for item in items {
            let expiry = item.since.addingTimeInterval(interval)
            if expiry <= now {
                expired.append(item.id)
            } else if nextExpiry.map({ expiry < $0 }) ?? true {
                nextExpiry = expiry
            }
        }
        return Plan(expired: expired, nextExpiry: nextExpiry)
    }
}
