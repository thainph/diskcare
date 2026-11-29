import Foundation
import os

/// Interface language. `system` follows macOS (Vietnamese when it is the first preferred language).
enum AppLanguage: String, CaseIterable, Identifiable {
    case system, english, vietnamese

    var id: String { rawValue }

    /// Shown in its own language so it can always be found.
    var title: String {
        switch self {
        case .system: L("System", "Theo hệ thống")
        case .english: "English"
        case .vietnamese: "Tiếng Việt"
        }
    }

    static let defaultsKey = "language"

    /// The language in effect right now. Read by every `L()` call, so it is cached; `invalidate()` after the
    /// setting changes. Thread-safe: rows are worded off the main thread too.
    static var resolved: AppLanguage {
        cache.withLock { cached in
            if let cached { return cached }
            let stored = UserDefaults.standard.string(forKey: defaultsKey).flatMap(AppLanguage.init(rawValue:)) ?? .system
            let value = stored != .system ? stored : (Locale.preferredLanguages.first?.hasPrefix("vi") == true ? .vietnamese : .english)
            cached = value
            return value
        }
    }

    private static let cache = OSAllocatedUnfairLock<AppLanguage?>(initialState: nil)
    /// Forgets the cached language (the setting or the macOS preferred languages changed).
    static func invalidate() {
        cache.withLock { $0 = nil }
        Formatters.invalidate()
    }

    var locale: Locale {
        Locale(identifier: Self.resolved == .vietnamese ? "vi_VN" : "en_US")
    }
}

/// Bilingual text: the English and Vietnamese wording side by side where they are used, so a
/// screen can never show a missing key. Views re-render on a language change because the window
/// roots are keyed by `AppSettings.language`.
func L(_ english: String, _ vietnamese: String) -> String {
    AppLanguage.resolved == .vietnamese ? vietnamese : english
}

/// Formatters shared by every row (creating one per row is expensive), in the interface language.
enum Formatters {
    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var relative: RelativeDateTimeFormatter?
    }

    private static let cache = Cache()

    /// "3 days ago". Thread-safe.
    static func relative(_ date: Date, to now: Date = Date()) -> String {
        cache.lock.withLock {
            let formatter = cache.relative ?? {
                let formatter = RelativeDateTimeFormatter()
                formatter.locale = AppLanguage.resolved.locale
                return formatter
            }()
            cache.relative = formatter
            return formatter.localizedString(for: date, relativeTo: now)
        }
    }

    static func invalidate() {
        cache.lock.withLock { cache.relative = nil }
    }
}
