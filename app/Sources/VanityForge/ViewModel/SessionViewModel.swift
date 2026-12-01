import Foundation
import Observation

struct SpeedSample: Identifiable {
    let id = UUID()
    let elapsed: Double
    let speed: Double
}

enum CustomPatternMode: String, CaseIterable, Identifiable {
    case prefix, suffix, contains

    var id: String { rawValue }

    func label(_ lang: AppLanguage) -> String {
        switch self {
        case .prefix: return L.modePrefix.s(lang)
        case .suffix: return L.modeSuffix.s(lang)
        case .contains: return L.modeContains.s(lang)
        }
    }
}

@MainActor
@Observable
final class SessionViewModel {
    enum Phase: Equatable {
        case idle
        case running
        case stopping
    }

    /// Верхний предел живого списка находок в интерфейсе (не в results/ —
    /// туда бэкенд пишет их всё равно, это только про рендеринг в UI).
    static let maxDisplayedFinds = 150

    let catalog: AppCatalog
    let maxWorkerCount: Int = max(1, ProcessInfo.processInfo.activeProcessorCount)

    var language: AppLanguage = .ru {
        didSet {
            guard language != oldValue else { return }
            saveSettings()
            // Описания пресетов (rarity, "Слово из списка" и т.п.) приходят из
            // bridge.py, а не хранятся в Swift — при смене языка нужно заново
            // спросить их у Python, иначе список условий останется на старом
            // языке до следующего перезапуска приложения.
            Task { await catalog.load(lang: language) }
        }
    }

    func t(_ key: L) -> String { key.s(language) }

    var phase: Phase = .idle {
        didSet {
            guard phase != oldValue else { return }
            if phase == .running {
                sleepGuard.begin(reason: "VanityForge: address search")
            } else if phase == .idle {
                sleepGuard.end()
            }
        }
    }
    private let sleepGuard = SleepGuard()
    private let notifier = FoundNotifier()
    /// Mac не заснёт, пока идёт поиск (см. SleepGuard).
    var keepsAwake: Bool { phase != .idle }
    var searchMode: SearchMode = .wallets {
        didSet { if searchMode != oldValue { saveSettings() } }
    }
    var selectedNetworks: Set<String> = ["eth"]
    var fakeMode: Bool = false
    var workerCount: Int

    /// Шаблон подкошелька TON — один паттерн (начало, конец или где угодно).
    var customPatternText: String = ""
    var customPatternMode: CustomPatternMode = .prefix
    var customPatternCaseSensitive: Bool = false

    var splitKeyEnabled: Bool = false {
        didSet { if splitKeyEnabled != oldValue { saveSettings() } }
    }
    var splitKeyPublic: String = ""
    static let splitKeyNetworks: Set<String> = ["eth", "trx"]
    /// Сети, которые умеет видеокарта (metalvanity-evm): secp256k1 и Solana (ed25519).
    static let gpuNetworks: Set<String> = ["eth", "trx", "btc", "btc1", "sol"]
    /// Solana на GPU — полный SHA-512 и умножение точки на каждый ключ, примерно
    /// 6% скорости EVM (M4: 5,7 против 95 млн/с). Пока своей не намерено — оценка от EVM.
    static let solGPUShare = 0.06

    /// TON: красивый адрес для существующего кошелька — перебор номера подкошелька
    /// (ключ и сид-фраза те же). Только когда выбрана одна сеть TON.
    var tonSubwalletEnabled: Bool = false {
        didSet { if tonSubwalletEnabled != oldValue { saveSettings() } }
    }
    var tonSubwalletKey: String = ""
    static let tonSubwalletSpace = 4_294_967_296.0
    var tonSubwalletAvailable: Bool { searchMode == .wallets && selectedNetworks == ["ton"] }
    var tonSubwalletActive: Bool { tonSubwalletAvailable && tonSubwalletEnabled }
    var tonSubwalletKeyTrimmed: String { tonSubwalletKey.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Публичный ключ (64 hex) или адрес кошелька — ключ по адресу bridge.py берёт из tonapi.
    var tonSubwalletKeyValid: Bool {
        let key = tonSubwalletKeyTrimmed
        let hex = key.lowercased().hasPrefix("0x") ? String(key.dropFirst(2)) : key
        if hex.count == 64, hex.allSatisfy(\.isHexDigit) { return true }
        if key.count == 48, key.allSatisfy({ $0.isLetter || $0.isNumber || "-_+/".contains($0) }) { return true }
        if key.hasPrefix("0:"), key.count == 66, key.dropFirst(2).allSatisfy(\.isHexDigit) { return true }
        return false
    }
    /// Сколько адресов с таким шаблоном в среднем есть среди всех 2^32 подкошельков.
    var tonSubwalletExpectedFinds: Double? {
        guard tonSubwalletActive, let rarity = targetRarity, rarity > 0 else { return nil }
        return Self.tonSubwalletSpace / Double(rarity)
    }

    var splitKeyTrimmed: String { Create2Math.strip(splitKeyPublic) }
    var splitKeyValid: Bool {
        let body = splitKeyTrimmed
        guard body.allSatisfy(\.isHexDigit) else { return false }
        return (body.count == 66 && (body.hasPrefix("02") || body.hasPrefix("03")))
            || (body.count == 130 && body.hasPrefix("04"))
    }
    var splitKeyNetworksOK: Bool { selectedNetworks.isSubset(of: Self.splitKeyNetworks) }

    var contractKind: ContractKind = .create2
    var create2Factory: Create2Factory = .immutable
    var create2CustomFactory: String = ""
    var create2InitCodeHash: String = ""
    var create2Caller: String = ""
    var create2Goal: Create2Goal = .leading
    var create2MinBytes: Int = 4
    var create2Prefix: String = ""
    var create2HookFlags: UInt16 = 0
    /// GPU (Metal) для EVM-кошельков и контрактов; выключается, если видеокарта нужна под другое.
    var useGPU: Bool = true
    /// Потолок нагрузки на видеокарту, % (паузы между пачками): меньше — тише и холоднее.
    var gpuLoad: Int = 100
    static let gpuLoadSteps = [25, 50, 75, 100]

    /// Цель поиска по аватарке blockies (режим .avatar).
    var avatarTarget: AvatarTarget = AvatarTarget(rows: AvatarDrawing.smile.rows) {
        didSet { if avatarTarget != oldValue { saveSettings() } }
    }
    /// Побочный улов на видеокарте: красивые адреса, которые не подходят под условие.
    var bycatchEnabled: Bool = true {
        didSet { if bycatchEnabled != oldValue { saveSettings() } }
    }
    var avatarStyle: AvatarStyle = .blockies {
        didSet { if avatarStyle != oldValue { saveSettings() } }
    }
    /// Выбранная иконка MetaMask — это и есть первые 8 hex-символов адреса.
    var jazziconSeed: UInt32? {
        didSet { if jazziconSeed != oldValue { saveSettings() } }
    }
    var jazziconGallery: [UInt32] = SessionViewModel.randomSeeds()
    static let jazziconGallerySize = 30
    static func randomSeeds() -> [UInt32] { (0..<jazziconGallerySize).map { _ in UInt32.random(in: .min ... .max) } }
    func shuffleJazziconGallery() { jazziconGallery = Self.randomSeeds() }
    var jazziconPrefix: String? { jazziconSeed.map { String(format: "%08x", $0) } }

    /// Наименьший допуск по клеткам, при котором аватарка в среднем находится
    /// не дольше `seconds` — рисунок остаётся как можно точнее.
    func fitAvatarMisses(seconds: Double) {
        let speed = assumedSpeed ?? 90_000_000
        var target = avatarTarget
        for misses in 0...AvatarTarget.maxMisses {
            target.misses = misses
            if let rarity = target.rarity, Double(rarity) / speed <= seconds { break }
        }
        avatarTarget = target
    }
    static let avatarFitTimes: [Double] = [10, 60, 600, 3600]

    /// Улов последнего поиска — отдельно от находок: не входит ни в счётчик, ни в редкость.
    var bycatchItems: [FoundEvent] = []
    static let maxDisplayedBycatch = 100
    /// Улов идёт только на GPU и без split-key (там ключ не наш).
    var bycatchAvailable: Bool {
        switch searchMode {
        case .contracts: return false
        case .avatar: return willUseGPU
        // Улов — у всех сетей видеокарты; какие ловить и что именно — bycatchSettings.
        case .wallets: return willUseGPU && !splitKeyEnabled && !tonSubwalletActive
        }
    }

    var create2FactoryAddress: String {
        create2Factory.address ?? create2CustomFactory.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var create2FactoryValid: Bool { Create2Math.isHex(create2FactoryAddress, bytes: 20) }
    var create2InitCodeHashValid: Bool { Create2Math.isHex(create2InitCodeHash, bytes: 32) }
    var create2CallerTrimmed: String { create2Caller.trimmingCharacters(in: .whitespacesAndNewlines) }
    var create2CallerValid: Bool { create2CallerTrimmed.isEmpty || Create2Math.isHex(create2CallerTrimmed, bytes: 20) }
    var create2PrefixValid: Bool {
        let body = Create2Math.strip(create2Prefix)
        return !body.isEmpty && body.count <= 40 && body.allSatisfy(\.isHexDigit)
    }

    var create2Rarity: UInt64? {
        Create2Math.rarity(goal: create2Goal, minBytes: create2MinBytes, prefix: create2Prefix)
    }

    // MARK: - Условия поиска: шаблоны сетей, свои условия, слова

    /// Отмеченные условия: спецификации правил (шаблоны сетей и свои, см.
    /// SearchRule) и `wordsKey` — «Слова из списка». Шаблон действует в тех
    /// выбранных сетях, у которых он есть среди шаблонов; своё условие — во
    /// всех выбранных сетях, где такое бывает.
    var checkedRules: Set<String> = []
    static let wordsKey = "words"
    /// Свои условия из конструктора, по порядку добавления.
    var userRules: [String] = []
    /// Слова, которые пользователь добавил к спискам сетей (как написаны).
    var customWords: [String] = []
    /// Снятые галочки слов — и из списков сетей, и своих.
    var offWords: Set<String> = []

    struct ConditionRow: Identifiable {
        let spec: String
        let rule: SearchRule
        /// Выбранные сети, в которых условие действует.
        let networks: [String]
        let isUser: Bool
        var id: String { spec }
    }

    /// Шаблоны выбранных сетей — без повторов, в порядке сетей.
    var templateRows: [ConditionRow] {
        var networksOf: [String: [String]] = [:]
        var order: [String] = []
        for net in orderedNetworks {
            for spec in catalog.templates[net] ?? [] {
                if networksOf[spec] == nil { order.append(spec) }
                networksOf[spec, default: []].append(net)
            }
        }
        return order.compactMap { spec in
            SearchRule(spec: spec).map { ConditionRow(spec: spec, rule: $0, networks: networksOf[spec] ?? [], isUser: false) }
        }
    }

    var userRows: [ConditionRow] {
        let templates = Set(templateRows.map(\.spec))
        return userRules.filter { !templates.contains($0) }.compactMap { spec in
            SearchRule(spec: spec).map { rule in
                ConditionRow(spec: spec, rule: rule,
                             networks: orderedNetworks.filter { catalog.probability(rule, network: $0) > 0 }, isUser: true)
            }
        }
    }

    func rowRarity(_ row: ConditionRow) -> UInt64? {
        AppCatalog.rarity(fromProbability: row.networks.map { catalog.probability(row.rule, network: $0) }.max() ?? 0)
    }

    /// Слова для сети — её список и свои, только те, что бывают в её адресах.
    func wordsList(for net: String) -> [String] {
        var out: [String] = []
        for word in (catalog.words[net] ?? []) + customWords where !out.contains(word) {
            if catalog.probability(.word(word), network: net) > 0 { out.append(word) }
        }
        return out
    }

    func activeWords(for net: String) -> [String] { wordsList(for: net).filter { !offWords.contains($0) } }

    /// Слова списков выбранных сетей (по порядку сетей), затем свои.
    var wordChips: [String] {
        var out: [String] = []
        for net in orderedNetworks {
            for word in catalog.words[net] ?? [] where !out.contains(word) { out.append(word) }
        }
        for word in customWords where !out.contains(word) { out.append(word) }
        return out
    }

    /// Бывает ли слово хоть в одной из выбранных сетей.
    func wordPossible(_ word: String) -> Bool {
        orderedNetworks.contains { catalog.probability(.word(word), network: $0) > 0 }
    }

    var wordsRarity: UInt64? {
        let p = orderedNetworks.map { net in
            activeWords(for: net).reduce(0.0) { $0 + catalog.probability(.word($1), network: net) }
        }.max() ?? 0
        return AppCatalog.rarity(fromProbability: min(1, p))
    }

    /// Правила, которые уйдут в поиск по сети: отмеченные шаблоны этой сети,
    /// свои условия и слова — только те, что в её адресах бывают.
    func appliedRules(for net: String) -> [SearchRule] {
        var out: [SearchRule] = []
        var seen: Set<String> = []
        func add(_ rule: SearchRule) {
            guard !seen.contains(rule.spec), catalog.probability(rule, network: net) > 0 else { return }
            seen.insert(rule.spec)
            out.append(rule)
        }
        for spec in catalog.templates[net] ?? [] where checkedRules.contains(spec) {
            if let rule = SearchRule(spec: spec) { add(rule) }
        }
        for spec in userRules where checkedRules.contains(spec) {
            if let rule = SearchRule(spec: spec) { add(rule) }
        }
        if checkedRules.contains(Self.wordsKey) {
            for word in activeWords(for: net) { add(.word(word)) }
        }
        return out
    }

    var rulesByNetwork: [String: [String]] {
        Dictionary(uniqueKeysWithValues: orderedNetworks.map { ($0, appliedRules(for: $0).map(\.spec)) })
    }

    /// «1 из N» по всем отмеченным условиям на самой «частой» из выбранных сетей.
    var rulesRarity: UInt64? {
        let p = orderedNetworks.map { net in
            appliedRules(for: net).reduce(0.0) { $0 + catalog.probability($1, network: net) }
        }.max() ?? 0
        return AppCatalog.rarity(fromProbability: min(1, p))
    }

    /// Отмеченные строки списка условий — для подписи свёрнутого списка.
    var checkedRows: [ConditionRow] { (templateRows + userRows).filter { checkedRules.contains($0.spec) } }

    /// Почему поиск по условиям не запустить, или nil.
    var conditionIssue: String? {
        guard !orderedNetworks.isEmpty else { return nil }
        let empty = orderedNetworks.filter { appliedRules(for: $0).isEmpty }
        guard !empty.isEmpty else { return nil }
        if empty.count == orderedNetworks.count { return t(.conditionNoneSelected) }
        let names = empty.map { catalog.networkNames[$0] ?? $0 }.joined(separator: ", ")
        return t(.conditionNoneForNetwork).replacingOccurrences(of: "{network}", with: names)
    }

    func toggleRule(_ spec: String) {
        if checkedRules.contains(spec) { checkedRules.remove(spec) } else { checkedRules.insert(spec) }
        saveSettings()
    }

    func addUserRule(_ rule: SearchRule) {
        if !userRules.contains(rule.spec), !templateRows.contains(where: { $0.spec == rule.spec }) {
            userRules.append(rule.spec)
        }
        checkedRules.insert(rule.spec)
        saveSettings()
    }

    func removeUserRule(_ spec: String) {
        userRules.removeAll { $0 == spec }
        checkedRules.remove(spec)
        saveSettings()
    }

    /// Первый запуск (или настройки до 1.7): отмечаем первый шаблон каждой сети.
    func initializeRulesIfNeeded() {
        guard checkedRules.isEmpty, !catalog.templates.isEmpty else { return }
        checkedRules = Set(catalog.networkOrder.compactMap { catalog.templates[$0]?.first })
    }

    func addCustomWord(_ raw: String) {
        let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, !word.contains(":"), word.count <= SearchRule.maxText else { return }
        if !customWords.contains(word), !wordChips.contains(word) { customWords.append(word) }
        offWords.remove(word)
        checkedRules.insert(Self.wordsKey)
        saveSettings()
    }

    func removeCustomWord(_ word: String) {
        customWords.removeAll { $0 == word }
        offWords.remove(word)
        saveSettings()
    }

    func toggleWord(_ word: String) {
        if offWords.contains(word) { offWords.remove(word) } else { offWords.insert(word) }
        saveSettings()
    }

    // MARK: - Побочный улов по сетям

    /// Настройки улова, которые пользователь менял (остальное — по умолчанию из bycatch.py).
    var bycatchSettings: [String: BycatchSetting] = [:]

    func bycatchSetting(_ net: String) -> BycatchSetting {
        if let setting = bycatchSettings[net] { return setting }
        let defaults = catalog.bycatchDefaults[net]
        return BycatchSetting(on: defaults?.on ?? false, run: defaults?.run ?? 0)
    }

    func updateBycatch(_ net: String, _ change: (inout BycatchSetting) -> Void) {
        var setting = bycatchSetting(net)
        change(&setting)
        bycatchSettings[net] = setting
        saveSettings()
    }

    func resetBycatch(_ net: String) {
        bycatchSettings[net] = nil
        saveSettings()
    }

    /// Все слова улова сети: по умолчанию и свои.
    func bycatchWordList(_ net: String) -> [String] {
        let setting = bycatchSetting(net)
        var out = catalog.bycatchDefaults[net]?.words ?? []
        for word in setting.customWords where !out.contains(word) { out.append(word) }
        return out
    }

    func bycatchWordOn(_ net: String, _ word: String) -> Bool {
        let setting = bycatchSetting(net)
        return !setting.offWords.contains(word) && !setting.offCustom.contains(word)
    }

    func bycatchActiveWords(_ net: String) -> [String] {
        bycatchWordList(net).filter { bycatchWordOn(net, $0) && catalog.probability(AppCatalog.bycatchRule($0, network: net), network: net) > 0 }
    }

    func toggleBycatchWord(_ net: String, _ word: String) {
        updateBycatch(net) { setting in
            if setting.customWords.contains(word) {
                if setting.offCustom.contains(word) { setting.offCustom.remove(word) } else { setting.offCustom.insert(word) }
            } else if setting.offWords.contains(word) {
                setting.offWords.remove(word)
            } else {
                setting.offWords.insert(word)
            }
        }
    }

    func addBycatchWord(_ net: String, _ raw: String) {
        let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, !word.contains(":"), word.count <= SearchRule.maxText,
              !bycatchWordList(net).contains(word) else { return }
        updateBycatch(net) { $0.customWords.append(word); $0.on = true }
    }

    func removeBycatchWord(_ net: String, _ word: String) {
        updateBycatch(net) { setting in
            setting.customWords.removeAll { $0 == word }
            setting.offCustom.remove(word)
        }
    }

    /// Сети, у которых улов можно настроить при текущем выборе.
    var bycatchConfigurableNetworks: [String] {
        let nets = searchMode == .avatar ? ["eth"] : orderedNetworks
        return nets.filter { catalog.bycatchDefaults[$0] != nil }
    }

    /// Сети, где улов пойдёт в этом поиске.
    var bycatchNetworks: [String] {
        guard bycatchEnabled, bycatchAvailable else { return [] }
        return bycatchConfigurableNetworks.filter { net in
            let setting = bycatchSetting(net)
            return setting.on && (setting.run >= 2 || !bycatchActiveWords(net).isEmpty)
        }
    }

    /// Доля адресов сети, которые попадут в улов.
    func bycatchProbability(_ net: String) -> Double {
        let setting = bycatchSetting(net)
        return catalog.bycatchProbability(run: setting.run, words: bycatchActiveWords(net), network: net)
    }

    /// Скорость видеокарты для сети — для «≈ раз в …» у улова.
    func gpuSpeed(for net: String) -> Double {
        let evm = lastMeasuredGPUSpeed ?? 90_000_000
        return net == "sol" ? (lastMeasuredSolGPUSpeed ?? evm * Self.solGPUShare) : evm
    }

    /// Средняя скорость последнего прогона (только если он шёл ≥10 сек —
    /// короче считать ненадёжно) — используется для оценки времени
    /// нахождения ("1 : N" → "≈ столько-то времени"), сохраняется между
    /// запусками приложения.
    var lastMeasuredSpeed: Double?
    /// Скорость кошельков на видеокарте — в сотни раз выше CPU, поэтому хранится
    /// отдельно: иначе оценка для условия, которое пойдёт на процессор, врала бы.
    var lastMeasuredGPUSpeed: Double?
    /// Solana на видеокарте — своя скорость, в ~17 раз ниже EVM.
    var lastMeasuredSolGPUSpeed: Double?
    /// Подкошельки TON — три SHA-256 на номер: ~75 млн/с на GPU, ~7 млн/с на CPU.
    var lastMeasuredTonSubSpeed: Double?
    /// Перебор salt для CREATE2 в разы быстрее перебора ключей — его скорость
    /// меряется и хранится отдельно, иначе оценки времени врали бы в обе стороны.
    var lastMeasuredCreate2Speed: Double?
    var lastMeasuredCreate3Speed: Double?
    var speedEstimateAuto: Bool = true
    var manualSpeedText: String = ""

    var assumedSpeed: Double? {
        let last: Double?
        switch (searchMode, contractKind) {
        case (.contracts, .create2): last = lastMeasuredCreate2Speed
        case (.contracts, .create3): last = lastMeasuredCreate3Speed
        default:
            if tonSubwalletActive {
                last = lastMeasuredTonSubSpeed ?? (useGPU ? 70_000_000 : 7_000_000)
            } else if willUseGPU, selectedNetworks.contains("sol") {
                // С Solana в выборке оценка — по ней: она самая медленная.
                last = lastMeasuredSolGPUSpeed ?? lastMeasuredGPUSpeed.map { $0 * Self.solGPUShare }
            } else {
                last = willUseGPU ? (lastMeasuredGPUSpeed ?? lastMeasuredSpeed) : lastMeasuredSpeed
            }
        }
        if speedEstimateAuto, let last, last > 0 { return last }
        let cleaned = manualSpeedText.filter { $0.isNumber || $0 == "." }
        guard let value = Double(cleaned), value > 0 else { return nil }
        return value
    }

    func etaSeconds(forRarity rarity: UInt64) -> Double? {
        guard let speed = assumedSpeed, speed > 0 else { return nil }
        return Double(rarity) / speed
    }

    var started: StartedEvent?
    var stats: StatsEvent?
    /// Экспоненциально сглаженное значение скорости для отображения — сырые
    /// показания приходят рывками (движки отдают счётчик пачками), поэтому UI
    /// показывает не «сырое» число, а сглаженное.
    var displaySpeed: Double = 0
    var speedHistory: [SpeedSample] = []
    var foundItems: [FoundEvent] = []
    /// Балансы ETH-находок по seq — приходят отдельным асинхронным событием
    /// (RPC-запрос не блокирует основной поиск), карточка сама подставляет
    /// значение, когда оно появляется здесь.
    var balancesBySeq: [Int: [String: Double]] = [:]
    var lastStopped: StoppedEvent?
    var lastError: String?

    /// Самый большой разрыв (по числу проверенных адресов) между двумя
    /// подряд находками за сессию — неформальный "рекорд редкости", просто
    /// забавная метрика, не влияет ни на что кроме бейджа в шапке.
    var rarestGap: UInt64?
    private var totalFoundCount = 0
    private var lastFoundTotalChecked: UInt64 = 0
    /// Инкрементируется на каждую находку — используется как seed для
    /// частиц (ParticleBurst), чтобы у каждой вспышки был свой узор.
    private(set) var burstSeed = 0

    private let bridge = PythonBridge()
    private var consumeTask: Task<Void, Never>?

    init(catalog: AppCatalog) {
        self.catalog = catalog
        self.workerCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
        loadSettings()
    }

    /// Оценка редкости прямо во время поиска (не только после Stop) —
    /// считается на лету из уже пришедшей статистики/находок.
    var liveRarity: UInt64? {
        guard phase == .running, let total = stats?.totalChecked, !foundItems.isEmpty else { return nil }
        return total / UInt64(foundItems.count)
    }

    var isRunning: Bool { phase != .idle }

    /// Пойдёт ли текущий поиск кошельков на видеокарту: GPU-движок знает EVM и TRON.
    var willUseGPU: Bool {
        if searchMode == .avatar { return useGPU }
        if tonSubwalletActive { return useGPU && !fakeMode }
        return useGPU && !fakeMode && !selectedNetworks.isEmpty && selectedNetworks.isSubset(of: Self.gpuNetworks)
    }

    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    /// Свой паттерн может встретиться хотя бы в одной из выбранных сетей.
    var customPatternPossible: Bool {
        selectedNetworks.contains { net in
            catalog.patternPossible(trimmedCustomPattern, mode: customPatternMode, network: net,
                                    caseSensitive: customPatternCaseSensitive)
        }
    }

    /// Почему свой паттерн невозможен — конкретно: какие символы и в какой сети,
    /// и поможет ли снять «Учитывать регистр». nil — паттерн возможен.
    var customPatternIssue: String? {
        let pattern = trimmedCustomPattern
        guard !pattern.isEmpty, !customPatternPossible else { return nil }
        let net = catalog.networkOrder.first { selectedNetworks.contains($0) } ?? "eth"
        let name = catalog.networkNames[net] ?? net
        let bad = catalog.invalidCharacters(pattern, network: net, caseSensitive: customPatternCaseSensitive)
        var message: String
        if bad.isEmpty {
            switch net {
            case "ton": message = t(.patternTonStart)
            case "btc1": message = t(.patternBtc1Start)
            default: message = t(.patternTronStart)
            }
        } else {
            let list = bad.map { "«\($0)»" }.joined(separator: ", ")
            let alphabet: L = net == "eth" ? .alphabetHex : (net == "ton" ? .alphabetTon : .alphabetBase58)
            message = t(.patternBadChars)
                .replacingOccurrences(of: "{chars}", with: list)
                .replacingOccurrences(of: "{network}", with: name) + " " + t(alphabet)
        }
        if customPatternCaseSensitive, selectedNetworks.contains(where: {
            catalog.patternPossible(pattern, mode: customPatternMode, network: $0, caseSensitive: false)
        }) {
            message += " " + t(.patternTryIgnoreCase)
        }
        return message
    }

    /// Редкость текущего условия (1 к N) — для шанса находки и оценок времени.
    var targetRarity: UInt64? {
        if searchMode == .contracts { return create2Rarity }
        if searchMode == .avatar {
            // Jazzicon — ровно 8 hex-символов в начале: 16^8.
            if avatarStyle == .jazzicon { return jazziconSeed == nil ? nil : 1 << 32 }
            return avatarTarget.rarity
        }
        if tonSubwalletActive {
            return catalog.customPatternRarity(pattern: trimmedCustomPattern, mode: customPatternMode,
                                               networks: selectedNetworks, caseSensitive: customPatternCaseSensitive)
        }
        return rulesRarity
    }

    /// Вероятность, что за уже проверенное число адресов нашлось хотя бы одно
    /// совпадение: 1 − e^(−проверено/N). Не «прогресс»: у перебора нет конца,
    /// 63% — это ровно среднее ожидание, дальше шанс растёт всё медленнее.
    var findChance: Double? {
        guard let rarity = targetRarity, rarity > 0, let checked = stats?.totalChecked else { return nil }
        return 1 - exp(-Double(checked) / Double(rarity))
    }

    /// Среднее время на одну находку при текущей скорости.
    var secondsPerFind: Double? {
        guard let rarity = targetRarity, displaySpeed > 0 else { return nil }
        return Double(rarity) / displaySpeed
    }

    /// Находки, для которых сейчас идёт запрос баланса, и те, где он не удался.
    var balanceLoading: Set<Int> = []
    var balanceFailed: Set<Int> = []

    func checkBalance(for event: FoundEvent) {
        guard !balanceLoading.contains(event.seq) else { return }
        balanceLoading.insert(event.seq)
        balanceFailed.remove(event.seq)
        let address = event.checksumAddress ?? event.address
        Task { @MainActor in
            let balances = await PythonBridge.fetchBalance(address: address)
            balanceLoading.remove(event.seq)
            if let balances { balancesBySeq[event.seq] = balances } else { balanceFailed.insert(event.seq) }
        }
    }

    /// Убирает карточки из ленты (файлы находок на диске не трогает).
    func clearFeed() {
        foundItems = []
        bycatchItems = []
        balancesBySeq = [:]
        balanceLoading = []
        balanceFailed = []
        DockBadge.set(nil)
    }

    var orderedNetworks: [String] { catalog.networkOrder.filter { selectedNetworks.contains($0) } }

    /// Ключ цвета для фона/кнопок: у режима контрактов свой акцент.
    var accentKey: String? {
        switch searchMode {
        case .contracts: return contractKind.rawValue
        case .avatar: return "avatar"
        case .wallets: return orderedNetworks.first
        }
    }

    private var trimmedCustomPattern: String {
        customPatternText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var canStart: Bool {
        if searchMode == .contracts {
            guard create2CallerValid else { return false }
            if contractKind == .create2 { guard create2FactoryValid, create2InitCodeHashValid else { return false } }
            if create2Goal == .prefix { return create2PrefixValid }
            return true
        }
        if searchMode == .avatar { return avatarStyle == .jazzicon ? jazziconSeed != nil : !avatarTarget.isEmpty }
        guard !selectedNetworks.isEmpty else { return false }
        if tonSubwalletActive {
            return tonSubwalletKeyValid && !fakeMode && !trimmedCustomPattern.isEmpty
                && trimmedCustomPattern.count <= 46 && customPatternPossible
                && trimmedCustomPattern.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
        if splitKeyEnabled { guard splitKeyValid, splitKeyNetworksOK, !fakeMode else { return false } }
        return conditionIssue == nil
    }

    func toggleNetwork(_ key: String) {
        guard phase == .idle else { return }
        if selectedNetworks.contains(key) {
            selectedNetworks.remove(key)
        } else {
            selectedNetworks.insert(key)
        }
    }

    private static let settingsKey = "VanityForge.lastSettings"

    private struct PersistedSettings: Codable {
        var networks: [String]
        var preset: String
        var workerCount: Int
        var customPatternText: String
        var customPatternMode: String
        var customPatternCaseSensitive: Bool?
        var lastMeasuredSpeed: Double?
        var lastMeasuredGPUSpeed: Double?
        var lastMeasuredSolGPUSpeed: Double?
        var lastMeasuredTonSubSpeed: Double?
        var tonSubwalletEnabled: Bool?
        var tonSubwalletKey: String?
        var speedEstimateAuto: Bool?
        var manualSpeedText: String?
        var language: String?
        var selectedWords: [String]?
        var customWords: [String]?
        var checkedRules: [String]?
        var userRules: [String]?
        var offWords: [String]?
        var bycatchSettings: [String: BycatchSetting]?
        var searchMode: String?
        var splitKeyEnabled: Bool?
        var splitKeyPublic: String?
        var contractKind: String?
        var create2Factory: String?
        var create2CustomFactory: String?
        var create2InitCodeHash: String?
        var create2Caller: String?
        var create2Goal: String?
        var create2MinBytes: Int?
        var create2Prefix: String?
        var create2HookFlags: UInt16?
        var useGPU: Bool?
        var gpuLoad: Int?
        var lastMeasuredCreate2Speed: Double?
        var lastMeasuredCreate3Speed: Double?
        var avatarTarget: AvatarTarget?
        var bycatchEnabled: Bool?
        var avatarStyle: String?
        var jazziconSeed: UInt32?
    }

    /// Настройки запоминаются между запусками приложения — чтобы не
    /// перевыбирать сети/условие/число процессов каждый раз заново.
    /// Пока идёт loadSettings(), didSet-ы (language, searchMode) не должны
    /// сохранять: иначе на диск уходят ещё не прочитанные поля по умолчанию
    /// и затирают настоящие значения (хеш, кошелёк, выбранные слова).
    private var isLoadingSettings = false

    private func saveSettings() {
        guard !isLoadingSettings else { return }
        let settings = PersistedSettings(
            networks: Array(selectedNetworks),
            preset: "rules",
            workerCount: workerCount,
            customPatternText: customPatternText,
            customPatternMode: customPatternMode.rawValue,
            customPatternCaseSensitive: customPatternCaseSensitive,
            lastMeasuredSpeed: lastMeasuredSpeed,
            lastMeasuredGPUSpeed: lastMeasuredGPUSpeed,
            lastMeasuredSolGPUSpeed: lastMeasuredSolGPUSpeed,
            lastMeasuredTonSubSpeed: lastMeasuredTonSubSpeed,
            tonSubwalletEnabled: tonSubwalletEnabled,
            tonSubwalletKey: tonSubwalletKey,
            speedEstimateAuto: speedEstimateAuto,
            manualSpeedText: manualSpeedText,
            language: language.rawValue,
            selectedWords: nil,
            customWords: customWords,
            checkedRules: Array(checkedRules),
            userRules: userRules,
            offWords: Array(offWords),
            bycatchSettings: bycatchSettings,
            searchMode: searchMode.rawValue,
            splitKeyEnabled: splitKeyEnabled,
            splitKeyPublic: splitKeyPublic,
            contractKind: contractKind.rawValue,
            create2Factory: create2Factory.rawValue,
            create2CustomFactory: create2CustomFactory,
            create2InitCodeHash: create2InitCodeHash,
            create2Caller: create2Caller,
            create2Goal: create2Goal.rawValue,
            create2MinBytes: create2MinBytes,
            create2Prefix: create2Prefix,
            create2HookFlags: create2HookFlags,
            useGPU: useGPU,
            gpuLoad: gpuLoad,
            lastMeasuredCreate2Speed: lastMeasuredCreate2Speed,
            lastMeasuredCreate3Speed: lastMeasuredCreate3Speed,
            avatarTarget: avatarTarget,
            bycatchEnabled: bycatchEnabled,
            avatarStyle: avatarStyle.rawValue,
            jazziconSeed: jazziconSeed
        )
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: Self.settingsKey)
    }

    private func loadSettings() {
        guard let data = UserDefaults.standard.data(forKey: Self.settingsKey),
              let settings = try? JSONDecoder().decode(PersistedSettings.self, from: data) else { return }
        isLoadingSettings = true
        defer { isLoadingSettings = false }
        if !settings.networks.isEmpty { selectedNetworks = Set(settings.networks) }
        if settings.workerCount > 0 { workerCount = min(settings.workerCount, maxWorkerCount) }
        customPatternText = settings.customPatternText
        if let mode = CustomPatternMode(rawValue: settings.customPatternMode) { customPatternMode = mode }
        customPatternCaseSensitive = settings.customPatternCaseSensitive ?? false
        lastMeasuredSpeed = settings.lastMeasuredSpeed
        lastMeasuredGPUSpeed = settings.lastMeasuredGPUSpeed
        lastMeasuredSolGPUSpeed = settings.lastMeasuredSolGPUSpeed
        lastMeasuredTonSubSpeed = settings.lastMeasuredTonSubSpeed
        tonSubwalletEnabled = settings.tonSubwalletEnabled ?? false
        tonSubwalletKey = settings.tonSubwalletKey ?? ""
        // До 1.2.2 скорость GPU-прогонов писалась в общую ячейку; CPU здесь
        // не выдаёт и 10 млн/с, так что такое значение — точно от видеокарты.
        if lastMeasuredGPUSpeed == nil, let speed = lastMeasuredSpeed, speed > 10_000_000 {
            lastMeasuredGPUSpeed = speed
            lastMeasuredSpeed = nil
        }
        speedEstimateAuto = settings.speedEstimateAuto ?? true
        manualSpeedText = settings.manualSpeedText ?? ""
        if let lang = settings.language.flatMap(AppLanguage.init(rawValue:)) { language = lang }
        customWords = settings.customWords ?? []
        offWords = Set(settings.offWords ?? [])
        userRules = settings.userRules ?? []
        checkedRules = Set(settings.checkedRules ?? [])
        bycatchSettings = settings.bycatchSettings ?? [:]
        if settings.checkedRules == nil {
            // Настройки до конструктора условий: свой паттерн становится своим
            // условием, «Слово из списка» — словами.
            let text = settings.customPatternText.trimmingCharacters(in: .whitespacesAndNewlines)
            if settings.preset == "_custom", !text.isEmpty, !text.contains(":") {
                let place: RulePlace = settings.customPatternMode == "suffix" ? .end
                    : settings.customPatternMode == "contains" ? .anywhere : .start
                let rule = SearchRule(kind: .text, place: place, text: text,
                                      caseSensitive: settings.customPatternCaseSensitive ?? false)
                userRules = [rule.spec]
                checkedRules = [rule.spec]
            } else if settings.preset == "word" {
                checkedRules = [Self.wordsKey]
            }
        }
        if let mode = settings.searchMode.flatMap(SearchMode.init(rawValue:)) { searchMode = mode }
        splitKeyEnabled = settings.splitKeyEnabled ?? false
        splitKeyPublic = settings.splitKeyPublic ?? ""
        if let kind = settings.contractKind.flatMap(ContractKind.init(rawValue:)) { contractKind = kind }
        if let factory = settings.create2Factory.flatMap(Create2Factory.init(rawValue:)) { create2Factory = factory }
        create2CustomFactory = settings.create2CustomFactory ?? ""
        create2InitCodeHash = settings.create2InitCodeHash ?? ""
        create2Caller = settings.create2Caller ?? ""
        if let goal = settings.create2Goal.flatMap(Create2Goal.init(rawValue:)) { create2Goal = goal }
        if let minBytes = settings.create2MinBytes { create2MinBytes = min(max(minBytes, 1), Create2Math.addressBytes) }
        create2Prefix = settings.create2Prefix ?? ""
        create2HookFlags = settings.create2HookFlags ?? 0
        useGPU = settings.useGPU ?? true
        if let load = settings.gpuLoad, Self.gpuLoadSteps.contains(load) { gpuLoad = load }
        lastMeasuredCreate2Speed = settings.lastMeasuredCreate2Speed
        lastMeasuredCreate3Speed = settings.lastMeasuredCreate3Speed
        if let target = settings.avatarTarget, target.cells.count == AvatarTarget.cellCount { avatarTarget = target }
        bycatchEnabled = settings.bycatchEnabled ?? true
        if let style = settings.avatarStyle.flatMap(AvatarStyle.init(rawValue:)) { avatarStyle = style }
        jazziconSeed = settings.jazziconSeed
        if let seed = jazziconSeed, !jazziconGallery.contains(seed) { jazziconGallery[0] = seed }
    }

    func start() {
        guard phase == .idle, canStart else { return }
        saveSettings()
        foundItems = []
        bycatchItems = []
        stats = nil
        displaySpeed = 0
        speedHistory = []
        balancesBySeq = [:]
        balanceLoading = []
        balanceFailed = []
        started = nil
        lastStopped = nil
        lastError = nil
        rarestGap = nil
        totalFoundCount = 0
        lastFoundTotalChecked = 0
        DockBadge.set(nil)
        notifier.prepare()
        phase = .running

        if searchMode == .contracts {
            let stream = bridge.startCreate2(
                kind: contractKind, factory: create2FactoryAddress, initCodeHash: create2InitCodeHash.trimmingCharacters(in: .whitespacesAndNewlines),
                caller: create2CallerTrimmed, goal: create2Goal, minBytes: create2MinBytes,
                prefix: Create2Math.strip(create2Prefix), hookFlags: create2HookFlags, useGPU: useGPU, gpuLoad: gpuLoad,
                workerCount: workerCount, language: language
            )
            consume(stream)
            return
        }

        if searchMode == .avatar, avatarStyle == .jazzicon, let prefix = jazziconPrefix {
            // Иконка MetaMask = первые 8 символов адреса: обычный поиск по началу.
            let stream = bridge.start(
                networks: ["eth"], rules: ["eth": [SearchRule(kind: .text, place: .start, text: prefix).spec]],
                workerCount: workerCount, language: language,
                useGPU: useGPU, gpuLoad: gpuLoad, bycatch: bycatchArguments
            )
            consume(stream)
            return
        }

        if searchMode == .avatar {
            let stream = bridge.start(
                networks: ["eth"], rules: [:], workerCount: workerCount, language: language,
                useGPU: useGPU, gpuLoad: gpuLoad, avatarSpec: avatarTarget.spec,
                bycatch: bycatchArguments
            )
            consume(stream)
            return
        }

        if tonSubwalletActive {
            let stream = bridge.startTonSubwallet(
                key: tonSubwalletKeyTrimmed, pattern: trimmedCustomPattern, mode: customPatternMode,
                caseSensitive: customPatternCaseSensitive, useGPU: useGPU, gpuLoad: gpuLoad,
                workerCount: workerCount, language: language
            )
            consume(stream)
            return
        }

        let networks = orderedNetworks
        let fake = fakeMode ? 0.8 : nil
        let stream = bridge.start(
            networks: networks, rules: rulesByNetwork, fakeFoundInterval: fake,
            workerCount: workerCount, language: language,
            splitKey: splitKeyEnabled ? splitKeyTrimmed : nil, useGPU: useGPU, gpuLoad: gpuLoad,
            bycatch: bycatchArguments
        )
        consume(stream)
    }

    func saveCreate2Settings() { saveSettings() }

    /// Улов для bridge.py: сеть → (серия, слова); пусто — без улова.
    private var bycatchArguments: [String: (run: Int, words: [String])] {
        var out: [String: (run: Int, words: [String])] = [:]
        for net in bycatchNetworks {
            out[net] = (bycatchSetting(net).run, bycatchActiveWords(net))
        }
        return out
    }

    private func consume(_ stream: AsyncStream<BridgeEvent>) {
        consumeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await event in stream {
                self.handle(event)
            }
            self.phase = .idle
        }
    }

    func stop() {
        guard phase == .running else { return }
        phase = .stopping
        bridge.stop()
    }

    private func handle(_ event: BridgeEvent) {
        switch event {
        case .started(let e):
            started = e
        case .stats(let e):
            stats = e
            let smoothing = 0.35
            displaySpeed = displaySpeed == 0 ? Double(e.speed) : (smoothing * Double(e.speed) + (1 - smoothing) * displaySpeed)
            speedHistory.append(SpeedSample(elapsed: e.elapsedSeconds, speed: displaySpeed))
            if speedHistory.count > 180 { speedHistory.removeFirst(speedHistory.count - 180) }
        case .found(let e) where e.isBycatch:
            burstSeed += 1
            bycatchItems.insert(e, at: 0)
            if bycatchItems.count > Self.maxDisplayedBycatch {
                bycatchItems.removeLast(bycatchItems.count - Self.maxDisplayedBycatch)
            }
        case .found(let e):
            totalFoundCount += 1
            burstSeed += 1
            if let total = stats?.totalChecked, total >= lastFoundTotalChecked {
                let gap = total - lastFoundTotalChecked
                if gap > 0, (rarestGap == nil || gap > rarestGap!) { rarestGap = gap }
                lastFoundTotalChecked = total
            }
            // Жёсткий потолок на размер списка: при слишком "широком" паттерне
            // (например короткий префикс) находки могут сыпаться тысячами в
            // секунду — без ограничения список и анимации вставки заваливали
            // весь UI. Полная история всё равно остаётся на диске (results/).
            foundItems.insert(e, at: 0)
            DockBadge.set(totalFoundCount)
            notifier.found(e, lang: language)
            if foundItems.count > Self.maxDisplayedFinds {
                let removed = foundItems.suffix(from: Self.maxDisplayedFinds)
                for old in removed { balancesBySeq.removeValue(forKey: old.seq) }
                foundItems.removeLast(foundItems.count - Self.maxDisplayedFinds)
            }
        case .stopped(let e):
            lastStopped = e
            phase = .idle
            // Итог из stopped точнее последней статистики: у конечного перебора
            // (подкошельки TON) иначе осталось бы «4,18 из 4,29 млрд».
            if let last = stats, e.totalChecked > last.totalChecked {
                stats = StatsEvent(elapsedSeconds: e.elapsedSeconds, totalChecked: e.totalChecked,
                                   speed: last.speed, workersTotal: last.workersTotal)
            }
            // Короткие прогоны (<10с) слишком шумные для оценки скорости —
            // не перезаписываем ими предыдущее, более надёжное измерение.
            if e.elapsedSeconds >= 10, e.totalChecked > 0 {
                let speed = Double(e.totalChecked) / e.elapsedSeconds
                if let net = started?.networks.first, let kind = ContractKind(rawValue: net) {
                    if kind == .create3 { lastMeasuredCreate3Speed = speed } else { lastMeasuredCreate2Speed = speed }
                } else if started?.networks == ["tonsub"] {
                    lastMeasuredTonSubSpeed = speed
                } else if started?.gpu.tool == "metal", started?.networks == ["sol"] {
                    lastMeasuredSolGPUSpeed = speed
                } else if started?.gpu.tool == "metal" {
                    // Вместе с Solana скорость — сумма двух разных движков, ни на что не годится.
                    if started?.networks.contains("sol") != true { lastMeasuredGPUSpeed = speed }
                } else {
                    lastMeasuredSpeed = speed
                }
                saveSettings()
            }
        case .error(let e):
            lastError = e.message
            if e.fatal { phase = .idle }
        case .presets:
            break
        case .balance(let e):
            if let balances = e.balances {
                balancesBySeq[e.seq] = balances
            }
        }
    }
}
