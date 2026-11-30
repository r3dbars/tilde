import Foundation

/// The digit spellings of number words in a writer's own request.
///
/// A spoken `@@` instruction says "a hundred percent" or "seven thirty";
/// the reply writes "100 percent" or "7:30". Those digits are the writer's
/// own numbers, not invented ones, so `FactualGroundingPolicy` grounds them:
/// every form here is derived only from number words the writer gave.
/// Numbers the writer never said stay unsupported.
enum SpokenNumberAnchors {
    /// Lowercased anchors the number words in `text` support: each number
    /// in digits ("100"), its comma groups ("1", "000"), ordinals ("5th"),
    /// neighbors written together ("seven thirty" → "730", "twenty twenty
    /// six" → "2026"), and a clock suffix when the writer said one
    /// ("7pm", "30pm").
    static func anchors(in text: String) -> Set<String> {
        let tokens = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        var result = Set<String>()
        var parser = Parser()
        var run: [Parsed] = []

        func closeRun() {
            if let number = parser.flush() { run.append(number) }
            guard !run.isEmpty else { return }
            for number in run {
                result.formUnion(forms(of: number))
            }
            // Neighbors written together: a time, a year, or digits read out.
            let digits = run.prefix(maximumRunLength).map { String($0.value) }
            for start in digits.indices {
                var joined = digits[start]
                for end in digits.indices where end > start {
                    joined += digits[end]
                    guard joined.count <= maximumJoinedDigits else { break }
                    result.insert(joined)
                }
            }
            run = []
        }

        for (index, token) in tokens.enumerated() {
            if token == "oh", !parser.isIdle || !run.isEmpty,
               let next = tokens[safe: index + 1], let unit = units[next], unit < 10 {
                // "seven oh five": the minute is written "05".
                if let number = parser.flush() { run.append(number) }
                result.insert("0\(unit)")
                run.append(Parsed(value: 0, isOrdinal: false))
                continue
            }
            if token == "and", parser.acceptsAnd,
               let next = tokens[safe: index + 1], isNumberWord(next) {
                continue
            }
            if (token == "a" || token == "an"),
               let next = tokens[safe: index + 1], multipliers[next] != nil, parser.isIdle {
                continue
            }
            guard let word = numberWord(token) else {
                closeRun()
                continue
            }
            if let finished = parser.take(word) { run.append(finished) }
            if word.isOrdinal, let finished = parser.flush() { run.append(finished) }
        }
        closeRun()

        let meridiems = meridiems(in: tokens)
        if !meridiems.isEmpty {
            let numeric = result.filter { $0.count <= 4 && $0.allSatisfy(\.isNumber) }
            for meridiem in meridiems {
                result.insert(meridiem)
                for number in numeric { result.insert(number + meridiem) }
            }
        }
        return result
    }

    // MARK: Parsing

    private struct Parsed {
        let value: Int
        let isOrdinal: Bool
    }

    private struct Word {
        enum Kind { case unit, teen, tens, hundred, big }
        let kind: Kind
        let value: Int
        let isOrdinal: Bool
    }

    /// Reads one number word at a time: "two thousand twenty six" is one
    /// number, "twenty twenty six" is two.
    private struct Parser {
        private enum Last { case none, unit, teen, tens, tensUnit, hundred, big }
        private var total = 0
        private var current = 0
        private var last = Last.none
        private var isOrdinal = false

        var isIdle: Bool { last == .none }
        var acceptsAnd: Bool { last == .hundred || last == .big }

        /// Adds `word`; returns the previous number when `word` starts a
        /// new one.
        mutating func take(_ word: Word) -> Parsed? {
            var finished: Parsed?
            switch word.kind {
            case .unit:
                if last == .tens || last == .hundred || last == .big {
                    current += word.value
                    last = .tensUnit
                } else {
                    finished = flush()
                    current = word.value
                    last = .unit
                }
            case .teen:
                if last == .hundred || last == .big {
                    current += word.value
                    last = .tensUnit
                } else {
                    finished = flush()
                    current = word.value
                    last = .teen
                }
            case .tens:
                if last == .hundred || last == .big {
                    current += word.value
                } else {
                    finished = flush()
                    current = word.value
                }
                last = .tens
            case .hundred:
                if last == .none || last == .big {
                    current += 100
                } else if current > 0, current < 100 {
                    current *= 100
                } else {
                    finished = flush()
                    current = 100
                }
                last = .hundred
            case .big:
                if last == .none {
                    total = word.value
                } else if current == 0 {
                    // "two thousand million" is not a number we read.
                    finished = flush()
                    total = word.value
                } else {
                    total += current * word.value
                }
                current = 0
                last = .big
            }
            isOrdinal = word.isOrdinal
            return finished
        }

        mutating func flush() -> Parsed? {
            guard last != .none else { return nil }
            let parsed = Parsed(value: total + current, isOrdinal: isOrdinal)
            self = Parser()
            return parsed
        }
    }

    private static let maximumRunLength = 16
    private static let maximumJoinedDigits = 16

    private static func forms(of number: Parsed) -> Set<String> {
        let digits = String(number.value)
        var forms: Set<String> = [digits]
        if number.value >= 1_000 {
            // "1,000" reads as the anchors "1" and "000".
            var groups: [String] = []
            var rest = Substring(digits)
            while rest.count > 3 {
                groups.append(String(rest.suffix(3)))
                rest = rest.dropLast(3)
            }
            groups.append(String(rest))
            forms.formUnion(groups)
        }
        if number.isOrdinal {
            forms.insert(digits + ordinalSuffix(number.value))
        }
        return forms
    }

    private static func ordinalSuffix(_ value: Int) -> String {
        if (11...13).contains(value % 100) { return "th" }
        switch value % 10 {
        case 1: return "st"
        case 2: return "nd"
        case 3: return "rd"
        default: return "th"
        }
    }

    private static func meridiems(in tokens: [String]) -> Set<String> {
        var found = Set<String>()
        for (index, token) in tokens.enumerated() {
            if token == "am" || token == "pm" {
                found.insert(token)
            } else if (token == "a" || token == "p"), tokens[safe: index + 1] == "m" {
                // "a.m." and "p.m." split into two letters.
                found.insert(token + "m")
            }
        }
        return found
    }

    private static func isNumberWord(_ token: String) -> Bool {
        numberWord(token) != nil
    }

    private static func numberWord(_ token: String) -> Word? {
        if let value = units[token] {
            return Word(kind: value < 10 ? .unit : .teen, value: value, isOrdinal: false)
        }
        if let value = tens[token] { return Word(kind: .tens, value: value, isOrdinal: false) }
        if token == "hundred" { return Word(kind: .hundred, value: 100, isOrdinal: false) }
        if let value = multipliers[token], value > 100 {
            return Word(kind: .big, value: value, isOrdinal: false)
        }
        if let value = ordinalUnits[token] {
            return Word(kind: value < 10 ? .unit : .teen, value: value, isOrdinal: true)
        }
        if let value = ordinalTens[token] { return Word(kind: .tens, value: value, isOrdinal: true) }
        if token == "hundredth" { return Word(kind: .hundred, value: 100, isOrdinal: true) }
        if token == "thousandth" { return Word(kind: .big, value: 1_000, isOrdinal: true) }
        return nil
    }

    private static let units: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6,
        "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12,
        "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17,
        "eighteen": 18, "nineteen": 19, "dozen": 12,
    ]

    private static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60,
        "seventy": 70, "eighty": 80, "ninety": 90,
    ]

    private static let multipliers: [String: Int] = [
        "hundred": 100, "thousand": 1_000, "million": 1_000_000, "billion": 1_000_000_000,
    ]

    private static let ordinalUnits: [String: Int] = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6,
        "seventh": 7, "eighth": 8, "ninth": 9, "tenth": 10, "eleventh": 11,
        "twelfth": 12, "thirteenth": 13, "fourteenth": 14, "fifteenth": 15,
        "sixteenth": 16, "seventeenth": 17, "eighteenth": 18, "nineteenth": 19,
    ]

    private static let ordinalTens: [String: Int] = [
        "twentieth": 20, "thirtieth": 30, "fortieth": 40, "fiftieth": 50,
        "sixtieth": 60, "seventieth": 70, "eightieth": 80, "ninetieth": 90,
    ]
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
