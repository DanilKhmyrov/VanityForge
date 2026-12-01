import Foundation

struct GPUInfo: Codable, Hashable {
    let available: Bool
    let path: String?
    /// "metal" (видеокарта) или "ethvanity" (CPU) — какой движок реально ищет.
    let tool: String?

    var toolLabel: String? {
        switch tool {
        case "ethvanity": return "ethvanity"
        case "metal": return "Metal GPU"
        default: return nil
        }
    }
}

struct StartedEvent: Codable, Hashable {
    let networks: [String]
    let networksFull: [String: String]
    let preset: String
    let presetDesc: String
    let cpuCount: Int
    let workersTotal: Int
    let gpu: GPUInfo
    let fake: Bool
    /// Видеокарта ловит побочный улов (только кошельки на GPU).
    let bycatch: Bool?

    enum CodingKeys: String, CodingKey {
        case networks
        case networksFull = "networks_full"
        case preset
        case presetDesc = "preset_desc"
        case cpuCount = "cpu_count"
        case workersTotal = "workers_total"
        case gpu
        case fake
        case bycatch
    }
}

struct StatsEvent: Codable, Hashable {
    let elapsedSeconds: Double
    let totalChecked: UInt64
    let speed: Int
    let workersTotal: Int

    enum CodingKeys: String, CodingKey {
        case elapsedSeconds = "elapsed_seconds"
        case totalChecked = "total_checked"
        case speed
        case workersTotal = "workers_total"
    }
}

struct FoundEvent: Codable, Hashable, Identifiable {
    let seq: Int
    let network: String
    let networkFull: String
    let address: String
    let checksumAddress: String?
    let privateKey: String
    let matched: [String]
    let matchedDesc: [String]
    let conditionsStr: String
    let foundWords: [String]
    /// Куски адреса, совпавшие с условиями (серии, слова, текст) — для подсветки.
    let highlights: [String]?
    let filepath: String
    let foundAt: String
    /// Только для режима CREATE2: вместо приватного ключа — salt и параметры
    /// развёртывания, которые нужно отдать заказчику.
    let salt: String?
    let factory: String?
    let initCodeHash: String?
    let caller: String?
    let leadingZeroBytes: Int?
    let zeroBytes: Int?
    /// Только для split-key: добавка k и публичный ключ заказчика.
    let tweak: String?
    let clientPubkey: String?
    /// Побочный улов: адрес не по условию, но красив сам по себе (bycatch.py).
    let bycatch: BycatchInfo?
    /// Подкошелёк TON: номер (subwallet_id) и ключ владельца — приватного ключа нет.
    let walletId: Int?
    let ownerPubkey: String?

    var id: Int { seq }
    var isContract: Bool { salt != nil }
    var isSplitKey: Bool { tweak != nil }
    var isBycatch: Bool { bycatch != nil }
    var isTonSubwallet: Bool { walletId != nil }

    enum CodingKeys: String, CodingKey {
        case seq
        case network
        case networkFull = "network_full"
        case address
        case checksumAddress = "checksum_address"
        case privateKey = "private_key"
        case matched
        case matchedDesc = "matched_desc"
        case conditionsStr = "conditions_str"
        case foundWords = "found_words"
        case highlights
        case filepath
        case foundAt = "found_at"
        case salt
        case factory
        case initCodeHash = "init_code_hash"
        case caller
        case leadingZeroBytes = "leading_zero_bytes"
        case zeroBytes = "zero_bytes"
        case tweak
        case clientPubkey = "client_pubkey"
        case bycatch
        case walletId = "wallet_id"
        case ownerPubkey = "owner_pubkey"
    }
}

struct BycatchInfo: Codable, Hashable {
    /// "run" — серия одинаковых символов, "word" — слово из словаря.
    let kind: String
    /// "start" или "end".
    let position: String
    let text: String
    let word: String?
    let length: Int
    let rarity1In: UInt64
    let desc: String

    enum CodingKeys: String, CodingKey {
        case kind
        case position = "where"
        case text
        case word
        case length
        case rarity1In = "rarity_1_in"
        case desc
    }
}

struct BycatchWord: Codable, Hashable {
    let hex: String
    let word: String
}

struct BalanceEvent: Codable, Hashable {
    let seq: Int
    let address: String
    let balances: [String: Double]?
}

struct StoppedEvent: Codable, Hashable {
    let reason: String
    let totalChecked: UInt64
    let foundCount: Int
    let elapsedSeconds: Double
    let rarity1In: UInt64?

    enum CodingKeys: String, CodingKey {
        case reason
        case totalChecked = "total_checked"
        case foundCount = "found_count"
        case elapsedSeconds = "elapsed_seconds"
        case rarity1In = "rarity_1_in"
    }
}

struct ErrorEvent: Codable, Hashable {
    let message: String
    let fatal: Bool
}

struct PresetsEvent: Codable, Hashable {
    let networkOrder: [String]
    let networks: [String: String]
    let alphabetSizes: [String: Int]
    let bodyLengths: [String: Int]
    /// Шаблоны условий по сетям — спецификации правил (rules.TEMPLATES).
    let templates: [String: [String]]
    /// Популярные слова по сетям (rules.WORDS).
    let words: [String: [String]]
    let bycatchDefaults: [String: BycatchDefaults]
    let defaultWords: [String]
    let bycatchWords: [BycatchWord]?

    enum CodingKeys: String, CodingKey {
        case networkOrder = "network_order"
        case networks
        case alphabetSizes = "alphabet_sizes"
        case bodyLengths = "body_lengths"
        case templates
        case words
        case bycatchDefaults = "bycatch_defaults"
        case defaultWords = "default_words"
        case bycatchWords = "bycatch_words"
    }
}

enum BridgeEvent {
    case started(StartedEvent)
    case stats(StatsEvent)
    case found(FoundEvent)
    case stopped(StoppedEvent)
    case error(ErrorEvent)
    case presets(PresetsEvent)
    case balance(BalanceEvent)

    private struct TypeProbe: Decodable {
        let type: String
    }

    static func parse(line: String) -> BridgeEvent? {
        guard let data = line.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        guard let probe = try? decoder.decode(TypeProbe.self, from: data) else { return nil }
        switch probe.type {
        case "started":
            return (try? decoder.decode(StartedEvent.self, from: data)).map(BridgeEvent.started)
        case "stats":
            return (try? decoder.decode(StatsEvent.self, from: data)).map(BridgeEvent.stats)
        case "found":
            return (try? decoder.decode(FoundEvent.self, from: data)).map(BridgeEvent.found)
        case "stopped":
            return (try? decoder.decode(StoppedEvent.self, from: data)).map(BridgeEvent.stopped)
        case "error":
            return (try? decoder.decode(ErrorEvent.self, from: data)).map(BridgeEvent.error)
        case "presets":
            return (try? decoder.decode(PresetsEvent.self, from: data)).map(BridgeEvent.presets)
        case "balance":
            return (try? decoder.decode(BalanceEvent.self, from: data)).map(BridgeEvent.balance)
        default:
            return nil
        }
    }
}
