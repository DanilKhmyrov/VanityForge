import Foundation

/// Условие поиска из конструктора — то же правило, что и в python/rules.py.
/// Спецификация (она же ключ): `run:<где>:<N>`, `text:<где>:<текст>[:cs]`,
/// `word:<слово>`, `pair:<начало>:<конец>[:cs]`. Правило смотрит на адрес без того, что есть у каждого адреса
/// сети: «0x», «T» у TRON, «1» у Bitcoin 1…, «bc1q», «UQ»/«EQ» у TON.
enum RuleKind: String, Codable, CaseIterable, Identifiable {
    /// pair — разный текст в начале (text) и в конце (text2).
    case run, text, word, pair
    var id: String { rawValue }
}

enum RulePlace: String, Codable, CaseIterable, Identifiable {
    case start, end, edge, both, anywhere
    var id: String { rawValue }

    func label(_ lang: AppLanguage) -> String {
        switch self {
        case .start: return L.placeStart.s(lang)
        case .end: return L.placeEnd.s(lang)
        case .edge: return L.placeEdge.s(lang)
        case .both: return L.placeBoth.s(lang)
        case .anywhere: return L.placeAnywhere.s(lang)
        }
    }
}

struct SearchRule: Hashable, Identifiable {
    var kind: RuleKind
    var place: RulePlace = .edge
    var n: Int = 0
    var text: String = ""
    var caseSensitive: Bool = false
    /// У pair — текст в конце.
    var text2: String = ""

    static let maxRun = 24
    static let maxText = 46

    var id: String { spec }

    var spec: String {
        switch kind {
        case .run: return "run:\(place.rawValue):\(n)"
        case .word: return "word:\(text)"
        case .pair: return "pair:\(text):\(text2)" + (caseSensitive ? ":cs" : "")
        case .text: return "text:\(place.rawValue):\(text)" + (caseSensitive ? ":cs" : "")
        }
    }

    static func run(_ place: RulePlace, _ n: Int) -> SearchRule { SearchRule(kind: .run, place: place, n: n) }
    static func word(_ text: String) -> SearchRule { SearchRule(kind: .word, text: text) }

    init(kind: RuleKind, place: RulePlace = .edge, n: Int = 0, text: String = "", caseSensitive: Bool = false,
         text2: String = "") {
        self.kind = kind
        self.place = place
        self.n = n
        self.text = text
        self.caseSensitive = caseSensitive
        self.text2 = text2
    }

    init?(spec: String) {
        let parts = spec.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard let kind = parts.first.flatMap(RuleKind.init(rawValue:)) else { return nil }
        switch kind {
        case .run:
            guard parts.count == 3, let place = RulePlace(rawValue: parts[1]), let n = Int(parts[2]),
                  (2...Self.maxRun).contains(n) else { return nil }
            self.init(kind: .run, place: place, n: n)
        case .word:
            guard parts.count == 2, !parts[1].isEmpty, parts[1].count <= Self.maxText else { return nil }
            self.init(kind: .word, text: parts[1])
        case .pair:
            guard parts.count == 3 || (parts.count == 4 && parts[3] == "cs"),
                  !parts[1].isEmpty, !parts[2].isEmpty, parts[1].count <= Self.maxText, parts[2].count <= Self.maxText
            else { return nil }
            self.init(kind: .pair, place: .both, text: parts[1], caseSensitive: parts.count == 4, text2: parts[2])
        case .text:
            guard parts.count == 3 || (parts.count == 4 && parts[3] == "cs"),
                  let place = RulePlace(rawValue: parts[1]), !parts[2].isEmpty, parts[2].count <= Self.maxText
            else { return nil }
            self.init(kind: .text, place: place, text: parts[2], caseSensitive: parts.count == 4)
        }
    }

    /// Как rules.describe в Python — то же описание уходит в карточки и файлы находок.
    func description(_ lang: AppLanguage) -> String {
        let en = lang == .en
        switch kind {
        case .run:
            let place: String
            switch self.place {
            case .start: place = en ? "at the start" : "в начале"
            case .end: place = en ? "at the end" : "в конце"
            case .edge: place = en ? "at the start or end" : "в начале или в конце"
            case .both: place = en ? "at the start and end" : "в начале и в конце"
            case .anywhere: place = en ? "in a row" : "подряд"
            }
            return en ? "\(n) same chars \(place)" : "\(n) одинаковых \(place)"
        case .word:
            return en ? "Word «\(text)»" : "Слово «\(text)»"
        case .pair:
            let caseMark = caseSensitive ? " [Aa]" : ""
            return (en ? "«\(text)» at the start and «\(text2)» at the end" : "«\(text)» в начале и «\(text2)» в конце") + caseMark
        case .text:
            let quoted = "«\(text)»"
            let caseMark = caseSensitive ? " [Aa]" : ""
            switch place {
            case .start: return (en ? "Starts with \(quoted)" : "Начало \(quoted)") + caseMark
            case .end: return (en ? "Ends with \(quoted)" : "Конец \(quoted)") + caseMark
            case .anywhere: return (en ? "Contains \(quoted)" : "Содержит \(quoted)") + caseMark
            case .edge: return "\(quoted) " + (en ? "at the start or end" : "в начале или в конце") + caseMark
            case .both: return "\(quoted) " + (en ? "at the start and end" : "в начале и в конце") + caseMark
            }
        }
    }
}

/// Настройки побочного улова одной сети (как bycatch.DEFAULTS в Python).
struct BycatchDefaults: Codable, Hashable {
    let on: Bool
    let run: Int
    let words: [String]
}

/// Выбор пользователя по улову сети — поверх настроек по умолчанию.
struct BycatchSetting: Codable, Hashable {
    var on: Bool
    /// Серия от стольких одинаковых символов на краю; 0 — серии не ловить.
    var run: Int
    /// Слова по умолчанию, которые пользователь снял.
    var offWords: Set<String> = []
    /// Свои слова.
    var customWords: [String] = []
    var offCustom: Set<String> = []
}

/// Слова EVM пишутся «хакерским» hex — как rules.LEET в Python.
enum Leet {
    private static let map: [Character: Character] = {
        var m: [Character: Character] = [:]
        for c in "0123456789abcdef" { m[c] = c }
        for (k, v) in [("o", "0"), ("i", "1"), ("l", "1"), ("s", "5"), ("t", "7"), ("g", "9"), ("z", "2")] {
            m[Character(k)] = Character(v)
        }
        return m
    }()

    static func hex(_ word: String) -> String? {
        let lower = word.lowercased()
        guard !lower.isEmpty else { return nil }
        var out = ""
        for c in lower {
            guard let h = map[c] else { return nil }
            out.append(h)
        }
        return out
    }
}
