import Foundation

/// Доля адресов сети, подходящих под правило (0 — так не бывает), — та же
/// семантика, что у rules.matches в Python. Начала TRON, Solana и TON считаются
/// точно (у них первые символы распределены неравномерно), остальное — по
/// алфавиту: символ на своём месте с вероятностью 1/|алфавит|.
extension AppCatalog {
    /// Что есть у каждого адреса сети и правилом не видно.
    static let leadText: [String: String] = ["eth": "0x", "trx": "T", "btc1": "1", "btc": "bc1q", "ton": "UQ", "sol": ""]
    static let leadChar: [String: Character] = ["trx": "T", "btc1": "1"]

    private static let ordered: [String: [Character]] = [
        "eth": Array("0123456789abcdef"),
        "btc": Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l"),
        "ton": Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"),
        "b58": Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"),
    ]

    private func characters(_ network: String) -> [Character] {
        Self.ordered[network] ?? Self.ordered["b58"]!
    }

    private func alphabet(_ network: String) -> Double { Double(alphabetSizes[network] ?? characters(network).count) }
    private func bodyLength(_ network: String) -> Double { Double(bodyLengths[network] ?? 40) }

    /// Написания текста, которые бывают в адресах сети (без учёта регистра — все
    /// допустимые сочетания регистров). EVM и bc1q сравниваются в нижнем регистре.
    func spellings(_ text: String, network: String, caseSensitive: Bool) -> [String] {
        guard let chars = Self.alphabetChars[network], !text.isEmpty else { return [] }
        if network == "eth" || network == "btc" {
            let lower = text.lowercased()
            return lower.allSatisfy { chars.contains($0) } ? [lower] : []
        }
        if caseSensitive { return text.allSatisfy { chars.contains($0) } ? [text] : [] }
        var out = [""]
        for c in text {
            let options = Set([Character(c.lowercased()), Character(c.uppercased())]).filter { chars.contains($0) }
            guard !options.isEmpty else { return [] }
            out = out.flatMap { v in options.map { v + String($0) } }
            if out.count > 4096 { return out }
        }
        return out
    }

    /// Доля адресов, у которых тело (после «0x», «T»…) начинается ровно с v.
    private func startShare(_ v: String, network: String) -> Double {
        switch network {
        case "trx": return Self.tronPrefixProbability("T" + v, caseSensitive: true)
        case "sol": return Self.solPrefixProbability(v, caseSensitive: true)
        case "ton": return Self.tonPrefixProbability(v, caseSensitive: true)
        default: return pow(alphabet(network), -Double(v.count))
        }
    }

    private func endShare(_ v: String, network: String) -> Double {
        pow(alphabet(network), -Double(v.count))
    }

    /// Слово из списка → (что в начале тела, что в конце), как rules._word_parts:
    /// EVM — «хакерский» hex, bc1q — строчные, «TRON…» у TRON — это T + «RON».
    static func wordParts(_ word: String, network: String) -> (start: String?, end: String?) {
        if network == "eth" {
            let hex = Leet.hex(word)
            return (hex, hex)
        }
        if network == "btc" { return (word.lowercased(), word.lowercased()) }
        if let lead = leadChar[network], word.first == lead {
            let rest = String(word.dropFirst())
            return (rest.isEmpty ? nil : rest, word)
        }
        return (word, word)
    }

    /// Текст правила так, как его сравнивает Python: без «0x» у EVM, без «bc1q» в начале bc1q.
    private func ruleText(_ rule: SearchRule, network: String) -> String {
        var text = rule.text
        if network == "eth", text.lowercased().hasPrefix("0x") { text = String(text.dropFirst(2)) }
        if network == "btc", [.start, .both].contains(rule.place), text.lowercased().hasPrefix("bc1q") {
            text = String(text.dropFirst(4))
        }
        return text
    }

    func probability(_ rule: SearchRule, network: String) -> Double {
        let a = alphabet(network)
        switch rule.kind {
        case .run:
            let n = Double(rule.n)
            let end = pow(a, -(n - 1))
            var start: Double {
                switch network {
                case "trx", "sol", "ton":
                    return characters(network).reduce(0) { $0 + startShare(String(repeating: $1, count: rule.n), network: network) }
                default:
                    return end
                }
            }
            switch rule.place {
            case .start: return start
            case .end: return end
            case .edge: return min(1, start + end)
            case .both: return start * end
            case .anywhere: return min(1, max(1, bodyLength(network) - n + 1) * end)
            }
        case .word:
            guard let chars = Self.alphabetChars[network] else { return 0 }
            let parts = Self.wordParts(rule.text, network: network)
            guard let endPart = parts.end, endPart.allSatisfy({ chars.contains($0) }) else { return 0 }
            let start = parts.start.map { startShare($0, network: network) } ?? 0
            return min(1, start + endShare(endPart, network: network))
        case .pair:
            // Начало и конец независимы: доли перемножаются.
            var start = rule
            start.kind = .text
            start.place = .start
            var end = rule
            end.kind = .text
            end.place = .end
            end.text = rule.text2
            return probability(start, network: network) * probability(end, network: network)
        case .text:
            let text = ruleText(rule, network: network)
            let variants = spellings(text, network: network, caseSensitive: rule.caseSensitive)
            guard !variants.isEmpty else { return 0 }
            // EVM с учётом регистра — совпадение по EIP-55: каждая буква a–f ещё ~1/2.
            let checksum = network == "eth" && rule.caseSensitive
                ? pow(0.5, Double(text.filter { "abcdefABCDEF".contains($0) }.count)) : 1
            let start = variants.reduce(0) { $0 + startShare($1, network: network) } * checksum
            let end = variants.reduce(0) { $0 + endShare($1, network: network) } * checksum
            switch rule.place {
            case .start: return start
            case .end: return end
            case .edge: return min(1, start + end)
            case .both: return start * end
            case .anywhere: return min(1, max(1, bodyLength(network) - Double(text.count) + 1) * end)
            }
        }
    }

    /// «1 из N» по сумме вероятностей правил на самой «частой» из сетей.
    static func rarity(fromProbability p: Double) -> UInt64? {
        guard p > 0 else { return nil }
        let rarity = 1 / p
        guard rarity.isFinite, rarity < Double(UInt64.max) else { return nil }
        return UInt64(max(1, rarity))
    }

    func rarity(_ rules: [SearchRule], network: String) -> UInt64? {
        Self.rarity(fromProbability: min(1, rules.reduce(0) { $0 + probability($1, network: network) }))
    }

    /// Слово улова как правило: у Solana — без учёта регистра (так ловит её ядро).
    static func bycatchRule(_ word: String, network: String) -> SearchRule {
        network == "sol" ? SearchRule(kind: .text, place: .edge, text: word) : .word(word)
    }

    /// Доля адресов, которые попадут в улов сети при такой настройке.
    func bycatchProbability(run: Int, words: [String], network: String) -> Double {
        var p = run >= 2 ? probability(.run(.edge, run), network: network) : 0
        for word in words { p += probability(Self.bycatchRule(word, network: network), network: network) }
        return min(1, p)
    }
}
