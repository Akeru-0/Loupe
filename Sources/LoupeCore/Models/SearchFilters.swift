import Foundation

/// What the sidebar's Search field says: filter words (`>1.9.2026`, `tag:work`, `-raw`…) as smart-album rules, and the
/// plain words left over, each matched on its own. Every part must match (AND). `|` splits the search into groups of
/// which any one may match (`a b | c` is (a and b) or c); see `groups`. Pure; the index turns it into SQL.
public struct SearchFilters: Hashable, Sendable {
    /// The filters, as the rules a smart album would have (all of them must match).
    public var rules: [SmartRule] = []
    /// Plain text: each word (or quoted phrase) is looked for in names, folders, cameras, lenses, tags and albums.
    public var words: [String] = []
    /// Words that look like filters but aren't understood (`rating:9`, `31.2.2026`); they're searched as text.
    public var unrecognized: [String] = []

    public init(rules: [SmartRule] = [], words: [String] = [], unrecognized: [String] = []) {
        self.rules = rules
        self.words = words
        self.unrecognized = unrecognized
    }

    /// The smart album the search makes: its filters, and each plain word as "Filename contains".
    public var smartAlbumRules: [SmartRule] {
        rules + words.map { SmartRule(field: .filename, op: .contains, value: $0) }
    }

    /// Every group's parts together, whatever the `|` between them: what isn't understood, and whether there are
    /// filters. How they combine is `groups`.
    public static func parse(_ text: String) -> SearchFilters {
        parse(tokens(text).filter { !$0.bar })
    }

    /// The groups between `|` (outside quotes), any one of which may match; within each, everything must. Groups
    /// with nothing in them (`fav |`, `fav || edited`) are left out.
    public static func groups(_ text: String) -> [SearchFilters] {
        split(text).filter { !$0.isEmpty }
    }

    /// A `|` with nothing on one side (`fav |`, `| fav`, `fav || edited`), which is left out.
    public static func hasStrayBar(_ text: String) -> Bool {
        let groups = split(text)
        return groups.count > 1 && groups.contains(where: \.isEmpty)
    }

    /// Nothing to look for.
    var isEmpty: Bool { rules.isEmpty && words.isEmpty }

    private static func split(_ text: String) -> [SearchFilters] {
        var groups: [[Token]] = [[]]
        for token in tokens(text) {
            if token.bar { groups.append([]) } else { groups[groups.count - 1].append(token) }
        }
        return groups.map(parse)
    }

    private static func parse(_ tokens: [Token]) -> SearchFilters {
        var result = SearchFilters()
        for token in tokens {
            if token.quoted {  // "a phrase": plain text, whatever it says
                if !token.text.isEmpty { result.words.append(token.text) }
                continue
            }
            switch filter(token.text) {
            case .rules(let rules): result.rules += rules
            case .invalid:
                result.unrecognized.append(token.text)
                result.words.append(token.text)
            case .text: result.words.append(token.text)
            }
        }
        return result
    }

    // MARK: Tokens

    struct Token: Equatable {
        /// Without its quotes.
        var text: String
        /// Started with a quote (a phrase), rather than having one after a filter's name (`album:"A B"`).
        var quoted: Bool
        /// A `|` outside quotes, between groups.
        var bar = false
    }

    static let quotes: Set<Character> = ["\"", "“", "”", "„"]

    /// Splits at spaces outside quotes; a `|` outside quotes is a token of its own. A quote left open runs to the end.
    static func tokens(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var current = ""
        var inQuote = false
        var startedQuoted = false
        var started = false
        func finish() {
            if started { tokens.append(Token(text: current, quoted: startedQuoted)) }
            (current, started, startedQuoted) = ("", false, false)
        }
        for c in text {
            if quotes.contains(c) {
                if !started { startedQuoted = true }
                started = true
                inQuote.toggle()
            } else if c.isWhitespace && !inQuote {
                finish()
            } else if c == "|" && !inQuote {
                finish()
                tokens.append(Token(text: "|", quoted: false, bar: true))
            } else {
                started = true
                current.append(c)
            }
        }
        finish()
        return tokens
    }

    // MARK: Filters

    enum Parsed: Equatable {
        case rules([SmartRule])
        /// Looked like a filter but wasn't one.
        case invalid
        case text
    }

    static let kinds: [String: SmartRule.Kind] = [
        "fav": .favorite, "favorite": .favorite, "edited": .edited, "raw": .raw, "video": .video,
        "pano": .panorama, "panorama": .panorama,
    ]

    static func filter(_ token: String) -> Parsed {
        let negated = token.count > 1 && token.hasPrefix("-")
        let body = negated ? String(token.dropFirst()) : token
        if let kind = kinds[body.lowercased()] {
            return .rules([SmartRule(field: .photo, op: negated ? .isNot : .is, value: kind.rawValue)])
        }
        if let colon = body.firstIndex(of: ":") {
            let key = body[..<colon].lowercased()
            let value = body[body.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            return named(key, value, negated: negated)
        }
        if let rules = dates(body, negated: negated) { return .rules(rules) }
        return looksLikeDate(body) ? .invalid : .text
    }

    private static func named(_ key: String, _ value: String, negated: Bool) -> Parsed {
        let field: SmartRule.Field
        switch key {
        case "camera": field = .camera
        case "lens": field = .lens
        case "name": field = .filename
        case "tag": field = .keyword
        case "album": field = .album
        case "person": field = .person
        case "rating": return rating(value, negated: negated).map { .rules([$0]) } ?? .invalid
        default: return .text  // "12:30", "http://…": not a filter
        }
        guard !value.isEmpty else { return .invalid }
        let op: SmartRule.Operator = switch field {
        case .camera, .lens, .filename: negated ? .doesNotContain : .contains
        default: negated ? .isNot : .is
        }
        return .rules([SmartRule(field: field, op: op, value: value)])
    }

    /// `4` exactly four stars, `4+` or `>=4` at least four, `>3` more than three, `<3` fewer than three, `<=3` at most
    /// three. `-` turns a bound around; "not exactly" isn't a single rule.
    static func rating(_ value: String, negated: Bool) -> SmartRule? {
        var text = value
        var op = SmartRule.Operator.is
        var shift = 0
        if text.hasSuffix("+") { text.removeLast(); op = .isAtLeast }
        else if text.hasPrefix(">=") { text.removeFirst(2); op = .isAtLeast }
        else if text.hasPrefix("<=") { text.removeFirst(2); op = .isAtMost }
        else if text.hasPrefix(">") { text.removeFirst(); op = .isAtLeast; shift = 1 }
        else if text.hasPrefix("<") { text.removeFirst(); op = .isAtMost; shift = -1 }
        guard text.allSatisfy(\.isASCII), let n = Int(text), (0...5).contains(n) else { return nil }
        var stars = n + shift
        if negated {
            switch op {
            case .isAtLeast: (op, stars) = (.isAtMost, stars - 1)
            case .isAtMost: (op, stars) = (.isAtLeast, stars + 1)
            default: return nil
            }
        }
        guard (0...5).contains(stars) else { return nil }
        return SmartRule(field: .rating, op: op, value: String(stars))
    }

    // MARK: Dates

    /// A calendar day, as smart-album date rules write it (`yyyy-MM-dd`, read as that day where the Mac is).
    struct Day: Comparable, Hashable {
        var year: Int, month: Int, day: Int

        static func < (a: Day, b: Day) -> Bool { (a.year, a.month, a.day) < (b.year, b.month, b.day) }

        var string: String { String(format: "%04d-%02d-%02d", year, month, day) }

        var next: Day {
            if day < Day.days(year, month) { return Day(year: year, month: month, day: day + 1) }
            return month == 12 ? Day(year: year + 1, month: 1, day: 1) : Day(year: year, month: month + 1, day: 1)
        }

        var previous: Day {
            if day > 1 { return Day(year: year, month: month, day: day - 1) }
            return month == 1
                ? Day(year: year - 1, month: 12, day: 31)
                : Day(year: year, month: month - 1, day: Day.days(year, month - 1))
        }

        static func days(_ year: Int, _ month: Int) -> Int {
            switch month {
            case 2: (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
            case 4, 6, 9, 11: 30
            default: 31
            }
        }
    }

    /// Years written alone count as dates only in this span, so "1234" or "70200" stay text.
    static let years = 1800...2199

    /// A year, a month or a day: its first and last day. `2026`, `9.2026`, `1.9.2026`, `2026-09`, `2026-09-01`.
    static func period(_ text: String) -> (first: Day, last: Day)? {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "." || $0 == "-") }) else { return nil }
        let dotted = text.split(separator: ".", omittingEmptySubsequences: false)
        let dashed = text.split(separator: "-", omittingEmptySubsequences: false)
        let parts: [Substring]  // year, month, day
        if dotted.count > 1 && !text.contains("-") {
            parts = dotted.reversed()
        } else if dashed.count > 1 && !text.contains(".") {
            guard dashed[0].count == 4 else { return nil }
            parts = dashed
        } else if dotted.count == 1 && dashed.count == 1 {
            parts = [dotted[0]]
        } else {
            return nil
        }
        guard parts.count <= 3, parts[0].count == 4, parts.dropFirst().allSatisfy({ (1...2).contains($0.count) }) else {
            return nil
        }
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == parts.count, years.contains(numbers[0]) else { return nil }
        let year = numbers[0]
        if numbers.count == 1 { return (Day(year: year, month: 1, day: 1), Day(year: year, month: 12, day: 31)) }
        let month = numbers[1]
        guard (1...12).contains(month) else { return nil }
        let last = Day.days(year, month)
        if numbers.count == 2 { return (Day(year: year, month: month, day: 1), Day(year: year, month: month, day: last)) }
        guard (1...last).contains(numbers[2]) else { return nil }
        let day = Day(year: year, month: month, day: numbers[2])
        return (day, day)
    }

    /// From `first` through `last`, both included, as smart-album rules ("is after" the day before, "is before" the
    /// day after).
    static func between(_ first: Day?, _ last: Day?) -> [SmartRule] {
        var rules: [SmartRule] = []
        if let first { rules.append(SmartRule(field: .date, op: .isAfter, value: first.previous.string)) }
        if let last { rules.append(SmartRule(field: .date, op: .isBefore, value: last.next.string)) }
        return rules
    }

    /// `>X` from X on, `<X` up to X, `X` within X, `X-Y` (or `–`, `..`) from X through Y; each end included. `-` turns
    /// `>`/`<` around; a negated period or range would be two rules where either may match, so it stays text.
    static func dates(_ text: String, negated: Bool) -> [SmartRule]? {
        for (sign, from) in [(">=", true), ("<=", false), (">", true), ("<", false)] where text.hasPrefix(sign) {
            guard let p = period(String(text.dropFirst(sign.count))) else { return nil }
            switch (from, negated) {
            case (true, false): return between(p.first, nil)
            case (false, false): return between(nil, p.last)
            case (true, true): return between(nil, p.first.previous)  // before X
            case (false, true): return between(p.last.next, nil)  // after X
            }
        }
        if let p = period(text) { return negated ? nil : between(p.first, p.last) }
        guard !negated, let r = range(text) else { return nil }
        return between(min(r.0.first, r.1.first), max(r.0.last, r.1.last))
    }

    /// Two periods around `..`, `–`, `—` or `-` (tried at each dash, as ISO dates have them too).
    private static func range(_ text: String) -> ((first: Day, last: Day), (first: Day, last: Day))? {
        for separator in ["..", "–", "—"] {
            let sides = text.components(separatedBy: separator)
            if sides.count == 2, let a = period(sides[0]), let b = period(sides[1]) { return (a, b) }
        }
        var index = text.startIndex
        while let dash = text[index...].firstIndex(of: "-") {
            if let a = period(String(text[..<dash])), let b = period(String(text[text.index(after: dash)...])) {
                return (a, b)
            }
            index = text.index(after: dash)
        }
        return nil
    }

    /// Something meant as a date that isn't one (`31.2.2026`, `>tomorrow`), to hint at; a plain number isn't.
    static func looksLikeDate(_ text: String) -> Bool {
        if text.hasPrefix("<") || text.hasPrefix(">") { return true }
        let digits = text.filter(\.isNumber).count
        return digits >= 2 && text.contains(where: { ".–—".contains($0) })
            && text.allSatisfy { $0.isNumber || ".-–—".contains($0) }
    }
}
