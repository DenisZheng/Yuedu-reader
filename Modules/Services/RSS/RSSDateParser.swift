import Foundation

/// RSS 条目日期解析与展示格式化。保留源返回的混合原始文本，同时尽量提取可信日期用于排序。
enum RSSDateParser {
    private enum EmbeddedPatternKind: Sendable {
        case iso8601WithTimeZone
        case normalizedPOSIX(String)
        case cjkYMD
        case cjkMD
    }

    private final class FormatterCache: @unchecked Sendable {
        private let lock = NSLock()
        private let zonedPOSIXFormatters: [(String, DateFormatter)]
        private let localPOSIXFormats: [String]
        private let isoWithFraction: ISO8601DateFormatter
        private let isoPlain: ISO8601DateFormatter
        private var localizedCache: [String: DateFormatter] = [:]

        init() {
            let zonedFormats = [
                "EEE, dd MMM yyyy HH:mm:ss Z",
                "EEE, dd MMM yyyy HH:mm:ss zzz",
                "EEE, d MMM yyyy HH:mm:ss Z",
                "EEE, d MMM yyyy HH:mm:ss zzz",
                "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX",
                "yyyy-MM-dd'T'HH:mm:ssXXXXX",
                "yyyy-MM-dd'T'HH:mm:ss.SSSZ",
                "yyyy-MM-dd'T'HH:mm:ssZ"
            ]
            zonedPOSIXFormatters = zonedFormats.map { format in
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.isLenient = false
                formatter.dateFormat = format
                return (format, formatter)
            }
            localPOSIXFormats = [
                "yyyy-MM-dd HH:mm:ss",
                "yyyy-MM-dd HH:mm",
                "yyyy-MM-dd",
                "yyyy/MM/dd HH:mm:ss",
                "yyyy/MM/dd HH:mm",
                "yyyy/MM/dd",
                "yyyy.MM.dd HH:mm:ss",
                "yyyy.MM.dd HH:mm",
                "yyyy.MM.dd",
                "MM/dd/yyyy",
                "dd/MM/yyyy",
                "MM-dd HH:mm"
            ]
            let withFraction = ISO8601DateFormatter()
            withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            isoWithFraction = withFraction
            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            isoPlain = plain
        }

        func parseISO8601(_ value: String) -> Date? {
            lock.lock()
            defer { lock.unlock() }
            return isoWithFraction.date(from: value) ?? isoPlain.date(from: value)
        }

        func parsePOSIX(_ value: String, timeZone: TimeZone) -> (format: String, date: Date)? {
            lock.lock()
            defer { lock.unlock() }
            for (format, formatter) in zonedPOSIXFormatters {
                if let date = formatter.date(from: value) {
                    return (format, date)
                }
            }
            for format in localPOSIXFormats {
                let key = "posix|\(format)|\(timeZone.identifier)"
                let formatter: DateFormatter
                if let existing = localizedCache[key] {
                    formatter = existing
                } else {
                    let created = DateFormatter()
                    created.locale = Locale(identifier: "en_US_POSIX")
                    created.isLenient = false
                    created.timeZone = timeZone
                    created.dateFormat = format
                    localizedCache[key] = created
                    formatter = created
                }
                if let date = formatter.date(from: value) {
                    return (format, date)
                }
            }
            return nil
        }

        func parseNormalized(_ value: String, format: String, timeZone: TimeZone) -> Date? {
            let key = "posix|\(format)|\(timeZone.identifier)"
            lock.lock()
            defer { lock.unlock() }
            let formatter: DateFormatter
            if let existing = localizedCache[key] {
                formatter = existing
            } else {
                let created = DateFormatter()
                created.locale = Locale(identifier: "en_US_POSIX")
                created.isLenient = false
                created.timeZone = timeZone
                created.dateFormat = format
                localizedCache[key] = created
                formatter = created
            }
            return formatter.date(from: value)
        }

        func format(date: Date, template: String?, fixedFormat: String?, locale: Locale, timeZone: TimeZone) -> String {
            let key = "\(template ?? "")|\(fixedFormat ?? "")|\(locale.identifier)|\(timeZone.identifier)"
            lock.lock()
            defer { lock.unlock() }
            let formatter: DateFormatter
            if let existing = localizedCache[key] {
                formatter = existing
            } else {
                let created = DateFormatter()
                created.locale = locale
                created.timeZone = timeZone
                if let fixedFormat {
                    created.dateFormat = fixedFormat
                } else if let template {
                    created.setLocalizedDateFormatFromTemplate(template)
                }
                localizedCache[key] = created
                formatter = created
            }
            return formatter.string(from: date)
        }
    }

    private static let cache = FormatterCache()

    private static func compileRegex(_ pattern: String, name: String) -> NSRegularExpression? {
        do {
            return try NSRegularExpression(pattern: pattern)
        } catch {
            AppLogger.error("RSSDateParser regex compile failed", context: ["pattern": name, "error": error.localizedDescription])
            return nil
        }
    }

    private static let exactCJKPatterns: [(NSRegularExpression, Bool)] = {
        let specs: [(String, String, Bool)] = [
            ("exactCJK.ymd", #"^(\d{4})年(\d{1,2})月(\d{1,2})日(?:\s*(\d{1,2}):(\d{2})(?::(\d{2}))?)?$"#, true),
            ("exactCJK.md", #"^(\d{1,2})月(\d{1,2})日(?:\s*(\d{1,2}):(\d{2}))?$"#, false)
        ]
        return specs.compactMap { name, pattern, hasYear in
            compileRegex(pattern, name: name).map { ($0, hasYear) }
        }
    }()

    private static let embeddedDateRegexes: [(NSRegularExpression, EmbeddedPatternKind)] = {
        let specs: [(String, String, EmbeddedPatternKind)] = [
            (
                "embedded.isoTZ",
                #"(\d{4}-\d{2}-\d{2}[T\s]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2}))"#,
                .iso8601WithTimeZone
            ),
            ("embedded.ymdHms", #"(\d{4}[-/.]\d{1,2}[-/.]\d{1,2}[T\s]\d{1,2}:\d{2}:\d{2})"#, .normalizedPOSIX("yyyy-M-d H:m:s")),
            ("embedded.ymdHm", #"(\d{4}[-/.]\d{1,2}[-/.]\d{1,2}[T\s]\d{1,2}:\d{2})"#, .normalizedPOSIX("yyyy-M-d H:m")),
            ("embedded.ymd", #"(\d{4}[-/.]\d{1,2}[-/.]\d{1,2})"#, .normalizedPOSIX("yyyy-M-d")),
            ("embedded.cjkYMD", #"(\d{4})年(\d{1,2})月(\d{1,2})日(?:\s*(\d{1,2}):(\d{2}))?"#, .cjkYMD),
            ("embedded.cjkMD", #"(\d{1,2})月(\d{1,2})日(?:\s*(\d{1,2}):(\d{2}))?"#, .cjkMD)
        ]
        return specs.compactMap { name, pattern, kind in
            compileRegex(pattern, name: name).map { ($0, kind) }
        }
    }()

    private static let exactDayKeywordRegexes: [(NSRegularExpression, Int)] = {
        let specs: [(String, String, Int)] = [
            ("exactDay.today", #"^(?:今天|今日)\s*(\d{1,2}):(\d{2})$"#, 0),
            ("exactDay.yesterday", #"^(?:昨天|昨日)\s*(\d{1,2}):(\d{2})$"#, -1),
            ("exactDay.dayBefore", #"^(?:前天)\s*(\d{1,2}):(\d{2})$"#, -2)
        ]
        return specs.compactMap { name, pattern, offset in
            compileRegex(pattern, name: name).map { ($0, offset) }
        }
    }()

    private static let embeddedDayKeywordRegexes: [(NSRegularExpression, Int)] = {
        let specs: [(String, String, Int)] = [
            ("embeddedDay.today", #"(?:今天|今日)\s*(\d{1,2}):(\d{2})"#, 0),
            ("embeddedDay.yesterday", #"(?:昨天|昨日)\s*(\d{1,2}):(\d{2})"#, -1),
            ("embeddedDay.dayBefore", #"(?:前天)\s*(\d{1,2}):(\d{2})"#, -2)
        ]
        return specs.compactMap { name, pattern, offset in
            compileRegex(pattern, name: name).map { ($0, offset) }
        }
    }()

    private static let exactAgoRegexes: [(NSRegularExpression, Calendar.Component)] = {
        let specs: [(String, String, Calendar.Component)] = [
            ("exactAgo.min", #"^(\d+)\s*(?:分钟前|分鐘前)$"#, .minute),
            ("exactAgo.hour", #"^(\d+)\s*(?:小时前|小時前)$"#, .hour),
            ("exactAgo.day", #"^(\d+)\s*(?:天前|日前)$"#, .day)
        ]
        return specs.compactMap { name, pattern, component in
            compileRegex(pattern, name: name).map { ($0, component) }
        }
    }()

    private static let embeddedAgoRegexes: [(NSRegularExpression, Calendar.Component)] = {
        let specs: [(String, String, Calendar.Component)] = [
            ("embeddedAgo.min", #"(\d+)\s*(?:分钟前|分鐘前)"#, .minute),
            ("embeddedAgo.hour", #"(\d+)\s*(?:小时前|小時前)"#, .hour),
            ("embeddedAgo.day", #"(\d+)\s*(?:天前|日前)"#, .day)
        ]
        return specs.compactMap { name, pattern, component in
            compileRegex(pattern, name: name).map { ($0, component) }
        }
    }()

    static func parse(_ raw: String?, now: Date = Date(), calendar: Calendar = .current) -> Date? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        if let exact = parseExact(value, now: now, calendar: calendar) {
            return exact
        }
        if let relative = parseRelativeDate(value, exactOnly: false, now: now, calendar: calendar) {
            return relative
        }
        return parseEmbeddedDate(value, now: now, calendar: calendar)
    }

    /// 源提供混合文本（如「📆2026-11-27  ⏱️3」）时保留原始信息；纯日期按今天/昨天/今年/跨年格式化；无日期时标明收录时间。
    static func displayText(pubDate: Date?, pubDateText: String?, fetchedAt: Date,
                            now: Date = Date(), calendar: Calendar = .current,
                            locale: Locale = .current) -> String {
        let cleanedRaw = pubDateText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanedRaw.isEmpty, parseExact(cleanedRaw, now: now, calendar: calendar) == nil {
            return cleanedRaw
        }
        if let pubDate {
            return formattedDate(pubDate, now: now, calendar: calendar, locale: locale)
        }
        if !cleanedRaw.isEmpty {
            return cleanedRaw
        }
        let fetchedText = formattedDate(fetchedAt, now: now, calendar: calendar, locale: locale, includeTimeForRecent: false)
        return String(format: localized("收錄於 %@"), fetchedText)
    }

    static func formattedDate(_ date: Date, now: Date = Date(), calendar: Calendar = .current,
                              locale: Locale = .current, includeTimeForRecent: Bool = true) -> String {
        let timeText = cache.format(date: date, template: nil, fixedFormat: "HH:mm", locale: locale, timeZone: calendar.timeZone)
        if calendar.isDate(date, inSameDayAs: now) {
            if includeTimeForRecent {
                return String(format: localized("今天 %@"), timeText)
            }
            return localized("今天")
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            if includeTimeForRecent {
                return String(format: localized("昨天 %@"), timeText)
            }
            return localized("昨天")
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return cache.format(date: date, template: sameYear ? "Md" : "yMd", fixedFormat: nil, locale: locale, timeZone: calendar.timeZone)
    }

    private static func strictDate(from comps: DateComponents, calendar: Calendar) -> Date? {
        var check = comps
        check.calendar = calendar
        check.timeZone = calendar.timeZone
        guard check.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: check)
    }

    private static func parseExact(_ value: String, now: Date, calendar: Calendar) -> Date? {
        if let iso = cache.parseISO8601(value) {
            return iso
        }
        if let (format, date) = cache.parsePOSIX(value, timeZone: calendar.timeZone) {
            if format == "MM-dd HH:mm" {
                return adjustMissingYear(date, now: now, calendar: calendar)
            }
            return date
        }
        if let epoch = Double(value), value.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) {
            if epoch > 1_000_000_000_000 { return Date(timeIntervalSince1970: epoch / 1000) }
            if epoch > 1_000_000_000 { return Date(timeIntervalSince1970: epoch) }
        }
        if let cjk = parseExactCJK(value, now: now, calendar: calendar) {
            return cjk
        }
        return parseRelativeDate(value, exactOnly: true, now: now, calendar: calendar)
    }

    private static func parseExactCJK(_ text: String, now: Date, calendar: Calendar) -> Date? {
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        for (regex, hasYear) in exactCJKPatterns {
            guard let match = regex.firstMatch(in: text, range: fullRange) else { continue }
            if hasYear {
                guard match.numberOfRanges >= 4,
                      let year = Int(nsText.substring(with: match.range(at: 1))),
                      let month = Int(nsText.substring(with: match.range(at: 2))),
                      let day = Int(nsText.substring(with: match.range(at: 3))) else { continue }
                var comps = DateComponents(year: year, month: month, day: day)
                if match.numberOfRanges >= 6, match.range(at: 4).location != NSNotFound {
                    comps.hour = Int(nsText.substring(with: match.range(at: 4)))
                    comps.minute = Int(nsText.substring(with: match.range(at: 5)))
                }
                if match.numberOfRanges >= 7, match.range(at: 6).location != NSNotFound {
                    comps.second = Int(nsText.substring(with: match.range(at: 6)))
                }
                return strictDate(from: comps, calendar: calendar)
            } else {
                guard match.numberOfRanges >= 3,
                      let month = Int(nsText.substring(with: match.range(at: 1))),
                      let day = Int(nsText.substring(with: match.range(at: 2))) else { continue }
                var comps = DateComponents(year: calendar.component(.year, from: now), month: month, day: day)
                if match.numberOfRanges >= 5, match.range(at: 3).location != NSNotFound {
                    comps.hour = Int(nsText.substring(with: match.range(at: 3)))
                    comps.minute = Int(nsText.substring(with: match.range(at: 4)))
                }
                if let date = strictDate(from: comps, calendar: calendar) {
                    return adjustMissingYear(date, now: now, calendar: calendar)
                }
            }
        }
        return nil
    }

    private static func adjustMissingYear(_ parsed: Date, now: Date, calendar: Calendar) -> Date {
        var comps = calendar.dateComponents([.month, .day, .hour, .minute], from: parsed)
        comps.year = calendar.component(.year, from: now)
        guard let candidate = calendar.date(from: comps) else { return parsed }
        if candidate > now.addingTimeInterval(86400),
           let previousYear = calendar.date(byAdding: .year, value: -1, to: candidate) {
            return previousYear
        }
        return candidate
    }

    private static func parseRelativeDate(_ text: String, exactOnly: Bool, now: Date, calendar: Calendar) -> Date? {
        if text == "刚刚" || text == "剛剛" {
            return now
        }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        let dayRegexes = exactOnly ? exactDayKeywordRegexes : embeddedDayKeywordRegexes
        for (regex, dayOffset) in dayRegexes {
            if let match = regex.firstMatch(in: text, range: fullRange),
               match.numberOfRanges >= 3,
               let hour = Int(nsText.substring(with: match.range(at: 1))),
               let minute = Int(nsText.substring(with: match.range(at: 2))),
               (0...23).contains(hour), (0...59).contains(minute),
               let baseDay = calendar.date(byAdding: .day, value: dayOffset, to: now) {
                var comps = calendar.dateComponents([.year, .month, .day], from: baseDay)
                comps.hour = hour
                comps.minute = minute
                comps.second = 0
                return strictDate(from: comps, calendar: calendar)
            }
        }

        let agoRegexes = exactOnly ? exactAgoRegexes : embeddedAgoRegexes
        for (regex, component) in agoRegexes {
            if let match = regex.firstMatch(in: text, range: fullRange),
               match.numberOfRanges >= 2,
               let amount = Int(nsText.substring(with: match.range(at: 1))) {
                return calendar.date(byAdding: component, value: -amount, to: now)
            }
        }
        return nil
    }

    private static func parseEmbeddedDate(_ text: String, now: Date, calendar: Calendar) -> Date? {
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        for (regex, kind) in embeddedDateRegexes {
            guard let match = regex.firstMatch(in: text, range: fullRange) else { continue }
            switch kind {
            case .iso8601WithTimeZone:
                let rawMatch = nsText.substring(with: match.range(at: 1))
                    .replacingOccurrences(of: " ", with: "T")
                if let date = cache.parseISO8601(rawMatch) ?? cache.parsePOSIX(rawMatch, timeZone: calendar.timeZone)?.date {
                    return date
                }
            case .cjkYMD:
                guard match.numberOfRanges >= 4,
                      let year = Int(nsText.substring(with: match.range(at: 1))),
                      let month = Int(nsText.substring(with: match.range(at: 2))),
                      let day = Int(nsText.substring(with: match.range(at: 3))) else { continue }
                var comps = DateComponents(year: year, month: month, day: day)
                if match.numberOfRanges >= 6, match.range(at: 4).location != NSNotFound {
                    comps.hour = Int(nsText.substring(with: match.range(at: 4)))
                    comps.minute = Int(nsText.substring(with: match.range(at: 5)))
                }
                if let date = strictDate(from: comps, calendar: calendar) { return date }
            case .cjkMD:
                guard match.numberOfRanges >= 3,
                      let month = Int(nsText.substring(with: match.range(at: 1))),
                      let day = Int(nsText.substring(with: match.range(at: 2))) else { continue }
                var comps = DateComponents(year: calendar.component(.year, from: now), month: month, day: day)
                if match.numberOfRanges >= 5, match.range(at: 3).location != NSNotFound {
                    comps.hour = Int(nsText.substring(with: match.range(at: 3)))
                    comps.minute = Int(nsText.substring(with: match.range(at: 4)))
                }
                if let date = strictDate(from: comps, calendar: calendar) {
                    return adjustMissingYear(date, now: now, calendar: calendar)
                }
            case .normalizedPOSIX(let format):
                let rawMatch = nsText.substring(with: match.range(at: 1))
                    .replacingOccurrences(of: "/", with: "-")
                    .replacingOccurrences(of: ".", with: "-")
                    .replacingOccurrences(of: "T", with: " ")
                if let date = cache.parseNormalized(rawMatch, format: format, timeZone: calendar.timeZone) {
                    return date
                }
            }
        }
        return nil
    }
}
