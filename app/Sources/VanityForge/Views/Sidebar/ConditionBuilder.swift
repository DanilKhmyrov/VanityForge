import SwiftUI

/// Условия поиска: шаблоны выбранных сетей, слова из списка и свои условия из
/// конструктора — галочками, поиск находит адрес, подходящий под любое из
/// отмеченных. Свёрнутый список показывает только отмеченное и общую оценку.
struct ConditionDropdown: View {
    @Environment(SessionViewModel.self) private var session
    @State private var expanded = false
    @State private var building = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.tonSubwalletActive {
                // Подкошелёк TON — один шаблон (его ищет отдельный перебор).
                CustomPatternInput()
            } else {
                header
                if expanded {
                    panel
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if let issue = session.conditionIssue, !session.isRunning {
                    Label(issue, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                }
            }
        }
        .animation(.easeOut(duration: 0.16), value: expanded)
        .animation(.easeOut(duration: 0.16), value: building)
    }

    private var header: some View {
        Button {
            withAnimation(.easeOut(duration: 0.16)) { expanded.toggle() }
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(summary)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let rarity = session.targetRarity {
                        RarityLine(rarity: rarity)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .rotationEffect(.degrees(expanded ? 180 : 0))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(session.isRunning)
    }

    private var summary: String {
        var titles = session.checkedRows.map { $0.rule.description(session.language) }
        if session.checkedRules.contains(SessionViewModel.wordsKey) { titles.append(session.t(.conditionsWords)) }
        guard let first = titles.first else { return session.t(.selectCondition) }
        if titles.count == 1 { return first }
        return first + " " + session.t(.conditionsMore).replacingOccurrences(of: "{n}", with: "\(titles.count - 1)")
    }

    private var multiNetwork: Bool { session.orderedNetworks.count > 1 }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 8) {
            SpeedSourceControl()

            Divider().overlay(Color.white.opacity(0.08))

            sectionLabel(session.t(.conditionsTemplates))
            VStack(spacing: 2) {
                ForEach(session.templateRows) { row in
                    ConditionCheckRow(
                        title: row.rule.description(session.language),
                        rarity: session.rowRarity(row),
                        checked: session.checkedRules.contains(row.spec),
                        networks: multiNetwork ? row.networks : []
                    ) { session.toggleRule(row.spec) }
                }
                ConditionCheckRow(
                    title: session.t(.conditionsWords),
                    rarity: session.wordsRarity,
                    checked: session.checkedRules.contains(SessionViewModel.wordsKey)
                ) { session.toggleRule(SessionViewModel.wordsKey) }
                if session.checkedRules.contains(SessionViewModel.wordsKey) {
                    WordListInput()
                        .padding(.leading, 22)
                        .padding(.bottom, 4)
                }
            }

            if !session.userRows.isEmpty {
                sectionLabel(session.t(.conditionsMine))
                VStack(spacing: 2) {
                    ForEach(session.userRows) { row in
                        ConditionCheckRow(
                            title: row.rule.description(session.language),
                            rarity: session.rowRarity(row),
                            checked: session.checkedRules.contains(row.spec),
                            networks: multiNetwork ? row.networks : [],
                            note: row.networks.isEmpty ? session.t(.ruleNotInNetworks) : nil,
                            onToggle: { session.toggleRule(row.spec) },
                            onDelete: { session.removeUserRule(row.spec) }
                        )
                    }
                }
            }

            if building {
                RuleBuilder { building = false }
                    .transition(.opacity.combined(with: .move(edge: .top)))
            } else {
                Button {
                    building = true
                } label: {
                    Label(session.t(.conditionsAdd), systemImage: "plus.circle.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 9).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.04)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .elevatedGlass(cornerRadius: 12, intensity: 0.6)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.tertiary)
            .tracking(0.4)
            .padding(.horizontal, 4)
    }
}

/// «1 : N · ≈ время» — редкость условия и оценка времени при текущей скорости.
struct RarityLine: View {
    let rarity: UInt64
    @Environment(SessionViewModel.self) private var session

    var body: some View {
        HStack(spacing: 5) {
            Text("1 : \(Format.compact(rarity, session.language))")
                .font(.system(size: 10, design: .monospaced))
            if let eta = session.etaSeconds(forRarity: rarity) {
                Text("· ≈ \(Format.duration(seconds: eta, session.language))")
                    .font(.system(size: 10))
            }
        }
        .foregroundStyle(.tertiary)
        .lineLimit(1)
    }
}

struct ConditionCheckRow: View {
    let title: String
    let rarity: UInt64?
    let checked: Bool
    var networks: [String] = []
    var note: String? = nil
    let onToggle: () -> Void
    var onDelete: (() -> Void)? = nil

    @Environment(SessionViewModel.self) private var session
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            Button(action: onToggle) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: checked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 13))
                        .foregroundStyle(checked ? Color.accentColor : Color.white.opacity(0.3))
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 12, weight: checked ? .semibold : .regular))
                            .foregroundStyle(checked ? .primary : .secondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        if let note {
                            Text(note)
                                .font(.system(size: 10))
                                .foregroundStyle(.orange)
                        } else if let rarity {
                            RarityLine(rarity: rarity)
                        }
                    }
                    Spacer(minLength: 0)
                    if !networks.isEmpty {
                        HStack(spacing: 2) {
                            ForEach(networks, id: \.self) { NetworkIcon(key: $0, size: 11) }
                        }
                        .padding(.top, 2)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let onDelete {
                Button(action: onDelete) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .opacity(hovering ? 1 : 0.4)
                .help(session.t(.ruleDelete))
                .padding(.top, 1)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(hovering ? Color.white.opacity(0.07) : (checked ? Color.accentColor.opacity(0.1) : Color.clear))
        )
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.1), value: hovering)
    }
}

/// Конструктор своего условия: «N одинаковых» или текст и где его искать.
struct RuleBuilder: View {
    let onClose: () -> Void

    @Environment(SessionViewModel.self) private var session
    @Environment(AppCatalog.self) private var catalog
    @State private var kind: RuleKind = .run
    @State private var place: RulePlace = .start
    @State private var count = 7
    @State private var text = ""
    /// «Начало и конец»: свой текст в конце; пусто — тот же, что в начале.
    @State private var endText = ""
    @State private var caseSensitive = false

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var endTrimmed: String { endText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isPair: Bool { kind != .run && place == .both && !endTrimmed.isEmpty && endTrimmed != trimmed }

    private var rule: SearchRule? {
        switch kind {
        case .run:
            return .run(place, count)
        case .text, .word, .pair:
            let valid = { (t: String) in !t.isEmpty && !t.contains(":") && t.count <= SearchRule.maxText }
            guard valid(trimmed) else { return nil }
            if isPair {
                guard valid(endTrimmed) else { return nil }
                return SearchRule(kind: .pair, place: .both, text: trimmed, caseSensitive: caseSensitive, text2: endTrimmed)
            }
            return SearchRule(kind: .text, place: place, text: trimmed, caseSensitive: caseSensitive)
        }
    }

    /// Во сколько раз поиск без учёта регистра быстрее точного написания — по
    /// первой сети, где регистр важен (у TRON «y» вторым символом не бывает,
    /// поэтому это не просто число написаний).
    private var caseSpeedup: Int? {
        guard kind != .run, let rule else { return nil }
        var any = rule
        any.caseSensitive = false
        var exact = rule
        exact.caseSensitive = true
        for net in session.orderedNetworks where !["eth", "btc"].contains(net) {
            let pExact = catalog.probability(exact, network: net)
            guard pExact > 0 else { continue }
            let ratio = Int((catalog.probability(any, network: net) / pExact).rounded())
            return ratio > 1 ? ratio : nil
        }
        return nil
    }

    private var possibleNetworks: [String] {
        guard let rule else { return [] }
        return session.orderedNetworks.filter { catalog.probability(rule, network: $0) > 0 }
    }

    private var rarity: UInt64? {
        guard let rule else { return nil }
        return AppCatalog.rarity(fromProbability: possibleNetworks.map { catalog.probability(rule, network: $0) }.max() ?? 0)
    }

    private var exists: Bool {
        guard let spec = rule?.spec else { return false }
        return session.userRules.contains(spec) || session.templateRows.contains { $0.spec == spec }
    }

    /// Почему так не бывает: какие символы не из алфавита или что адрес так не начинается.
    private var issue: String? {
        guard rule != nil, kind != .run else { return nil }
        let impossible = session.orderedNetworks.filter { !possibleNetworks.contains($0) }
        guard let net = impossible.first else { return nil }
        let name = catalog.networkNames[net] ?? net
        let bad = catalog.invalidCharacters(trimmed + (isPair ? endTrimmed : ""), network: net, caseSensitive: caseSensitive)
        var message: String
        if !bad.isEmpty {
            let list = bad.map { "«\($0)»" }.joined(separator: ", ")
            let alphabet: L = net == "eth" ? .alphabetHex : (net == "ton" ? .alphabetTon : .alphabetBase58)
            message = session.t(.patternBadChars)
                .replacingOccurrences(of: "{chars}", with: list)
                .replacingOccurrences(of: "{network}", with: name) + " " + session.t(alphabet)
        } else {
            message = session.t(.ruleStartImpossible).replacingOccurrences(of: "{network}", with: name)
        }
        if possibleNetworks.isEmpty { return message }
        let others = impossible.map { catalog.networkNames[$0] ?? $0 }.joined(separator: ", ")
        return session.t(.ruleSkipsNetworks).replacingOccurrences(of: "{network}", with: others) + " " + message
    }

    /// Начало адреса, которое правило не видит, — когда сеть одна и текст в начале.
    private var lead: String? {
        guard kind != .run, [.start, .edge, .both].contains(place), session.orderedNetworks.count == 1,
              let net = session.orderedNetworks.first, let lead = AppCatalog.leadText[net], !lead.isEmpty else { return nil }
        return lead
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 4) {
                kindButton(.run, session.t(.ruleKindRun))
                kindButton(.text, session.t(.ruleKindText))
            }
            .padding(3)
            .background(Capsule().fill(Color.white.opacity(0.04)))

            FlowLayout(spacing: 5) {
                ForEach(RulePlace.allCases) { option in
                    Button {
                        place = option
                    } label: {
                        Text(option.label(session.language))
                            .font(.system(size: 10.5, weight: .medium))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Capsule().fill(place == option ? Color.white.opacity(0.14) : Color.white.opacity(0.03)))
                            .overlay(Capsule().strokeBorder(Color.white.opacity(place == option ? 0.2 : 0.07), lineWidth: 1))
                            .foregroundStyle(place == option ? .primary : .secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            if kind == .run {
                HStack(spacing: 8) {
                    Text(session.t(.ruleRunCount))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button { count = max(2, count - 1) } label: { Image(systemName: "minus.circle.fill").font(.system(size: 15)) }
                        .buttonStyle(.plain)
                        .disabled(count <= 2)
                    Text("\(count)")
                        .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                        .frame(minWidth: 22)
                    Button { count = min(SearchRule.maxRun, count + 1) } label: { Image(systemName: "plus.circle.fill").font(.system(size: 15)) }
                        .buttonStyle(.plain)
                        .disabled(count >= SearchRule.maxRun)
                }
                .foregroundStyle(.secondary)
            } else {
                if place == .both {
                    fieldCaption(session.t(.ruleStartField))
                }
                HStack(spacing: 6) {
                    textField(lead: lead, placeholder: session.t(.ruleTextPlaceholder), text: $text)
                    AlphabetHintButton(networks: session.selectedNetworks)
                }
                if place == .both {
                    fieldCaption(session.t(.ruleEndField))
                    HStack(spacing: 6) {
                        textField(lead: nil, placeholder: session.t(.ruleEndPlaceholder), text: $endText)
                        Color.clear.frame(width: 13, height: 1)
                    }
                }
                if !session.selectedNetworks.isSubset(of: ["btc"]) {
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle(isOn: $caseSensitive) {
                            Text(session.t(.ruleCaseToggle))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        Text(caseHint)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if exists {
                Text(session.t(.ruleExists))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            if let rarity, let rule {
                VStack(alignment: .leading, spacing: 2) {
                    Text(rule.description(session.language))
                        .font(.system(size: 11, weight: .medium))
                    RarityLine(rarity: rarity)
                }
                .foregroundStyle(Format.rarityIsDangerous(rarity) ? Color.orange : Color.secondary)
            }

            HStack(spacing: 8) {
                Button(action: add) {
                    Text(session.t(.conditionsAddButton))
                        .font(.system(size: 11.5, weight: .semibold))
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(Capsule().fill(Color.accentColor.opacity(canAdd ? 0.85 : 0.25)))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(!canAdd)
                Button(session.t(.ruleCancel), action: onClose)
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
    }

    private var canAdd: Bool { rule != nil && !possibleNetworks.isEmpty }

    /// Что меняет галочка регистра: сколько написаний подходит без неё.
    private var caseHint: String {
        if session.selectedNetworks == ["eth"] { return session.t(.ruleCaseHintEvm) }
        guard let n = caseSpeedup else { return session.t(.ruleCaseHint) }
        let key: L = caseSensitive ? .ruleCaseHintOn : .ruleCaseHintOff
        return session.t(key).replacingOccurrences(of: "{n}", with: "\(n)")
    }

    private func fieldCaption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.tertiary)
    }

    private func textField(lead: String?, placeholder: String, text: Binding<String>) -> some View {
        HStack(spacing: 0) {
            if let lead {
                Text(lead)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, design: .monospaced))
                .onSubmit(add)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
    }

    private func add() {
        guard canAdd, let rule else { return }
        session.addUserRule(rule)
        onClose()
    }

    private func kindButton(_ value: RuleKind, _ title: String) -> some View {
        Button {
            kind = value
            if value == .text, place == .anywhere, trimmed.isEmpty { place = .start }
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
                .padding(.horizontal, 8).padding(.vertical, 5)
                .frame(maxWidth: .infinity)
                .background(Capsule().fill(kind == value ? Color.white.opacity(0.12) : Color.clear))
                .foregroundStyle(kind == value ? .primary : .secondary)
        }
        .buttonStyle(.plain)
    }
}

/// «Слова из списка»: популярные слова выбранных сетей и свои — галочками.
struct WordListInput: View {
    @Environment(SessionViewModel.self) private var session
    @State private var newWordText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            FlowLayout(spacing: 5) {
                ForEach(session.wordChips, id: \.self) { word in
                    WordChip(
                        word: word,
                        isSelected: !session.offWords.contains(word),
                        removable: session.customWords.contains(word),
                        disabled: session.isRunning,
                        impossible: !session.wordPossible(word),
                        help: session.selectedNetworks.contains("eth") ? Leet.hex(word).map { "EVM: \($0)" } : nil
                    ) {
                        session.toggleWord(word)
                    } onRemove: {
                        session.removeCustomWord(word)
                    }
                }
            }

            AddWordField(placeholder: session.t(.wordListAddPlaceholder), text: $newWordText, disabled: session.isRunning) {
                session.addCustomWord(newWordText)
                newWordText = ""
            }

            if session.selectedNetworks.contains("eth") {
                Text(session.t(.wordsEvmLeet))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct AddWordField: View {
    let placeholder: String
    @Binding var text: String
    var disabled = false
    let onAdd: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5, design: .monospaced))
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.05)))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
                .onSubmit(onAdd)
                .disabled(disabled)
            Button(action: onAdd) {
                Image(systemName: "plus.circle.fill").font(.system(size: 15))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .disabled(disabled || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}

struct WordChip: View {
    let word: String
    let isSelected: Bool
    let removable: Bool
    let disabled: Bool
    var impossible = false
    var help: String? = nil
    let onToggle: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onToggle) {
                HStack(spacing: 4) {
                    if impossible {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(.orange)
                    }
                    Text(word)
                        .font(.system(size: 10.5, design: .monospaced))
                        .strikethrough(impossible)
                }
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            if removable {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 9))
                }
                .buttonStyle(.plain)
                .opacity(0.55)
                .disabled(disabled)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Capsule().fill(isSelected && !impossible ? Color.accentColor.opacity(0.22) : Color.white.opacity(0.05)))
        .overlay(Capsule().strokeBorder(isSelected && !impossible ? Color.accentColor.opacity(0.5) : Color.white.opacity(0.1), lineWidth: 1))
        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
        .opacity(disabled ? 0.5 : 1)
        .help(help ?? "")
    }
}

/// Настройки улова по сетям: ловить ли, серии от скольких символов, какие слова.
struct BycatchSettingsView: View {
    @Environment(SessionViewModel.self) private var session

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(session.t(.bycatchSettingsTitle))
                    .font(.system(size: 13, weight: .semibold))
                Text(session.t(.bycatchSettingsHint))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if session.bycatchConfigurableNetworks.isEmpty {
                    Text(session.t(.bycatchNoNetworks))
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                ForEach(session.bycatchConfigurableNetworks, id: \.self) { net in
                    BycatchNetworkSection(net: net)
                }
            }
            .padding(14)
        }
        .frame(width: 320)
        .frame(maxHeight: 560)
    }
}

private struct BycatchNetworkSection: View {
    let net: String
    @Environment(SessionViewModel.self) private var session
    @Environment(AppCatalog.self) private var catalog
    @State private var newWord = ""

    private var setting: BycatchSetting { session.bycatchSetting(net) }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                NetworkIcon(key: net, size: 15)
                Text(catalog.networkNames[net] ?? net)
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Toggle("", isOn: Binding(get: { setting.on }, set: { on in session.updateBycatch(net) { $0.on = on } }))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
            }

            if setting.on {
                HStack(spacing: 8) {
                    Toggle(isOn: Binding(
                        get: { setting.run >= 2 },
                        set: { on in session.updateBycatch(net) { $0.run = on ? (catalog.bycatchDefaults[net]?.run ?? 8) : 0 } }
                    )) {
                        Text(session.t(.bycatchRuns)).font(.system(size: 11))
                    }
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    Spacer()
                    if setting.run >= 2 {
                        Button { session.updateBycatch(net) { $0.run = max(2, $0.run - 1) } } label: {
                            Image(systemName: "minus.circle.fill").font(.system(size: 14))
                        }
                        .buttonStyle(.plain)
                        .disabled(setting.run <= 2)
                        Text("\(setting.run)")
                            .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                            .frame(minWidth: 20)
                        Button { session.updateBycatch(net) { $0.run = min(SearchRule.maxRun, $0.run + 1) } } label: {
                            Image(systemName: "plus.circle.fill").font(.system(size: 14))
                        }
                        .buttonStyle(.plain)
                        .disabled(setting.run >= SearchRule.maxRun)
                    }
                }
                .foregroundStyle(.secondary)

                Text(session.t(.bycatchWordsTitle))
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                FlowLayout(spacing: 5) {
                    ForEach(session.bycatchWordList(net), id: \.self) { word in
                        WordChip(
                            word: word,
                            isSelected: session.bycatchWordOn(net, word),
                            removable: setting.customWords.contains(word),
                            disabled: session.isRunning,
                            impossible: catalog.probability(AppCatalog.bycatchRule(word, network: net), network: net) == 0,
                            help: net == "eth" ? Leet.hex(word) : nil
                        ) {
                            session.toggleBycatchWord(net, word)
                        } onRemove: {
                            session.removeBycatchWord(net, word)
                        }
                    }
                }
                AddWordField(placeholder: session.t(.wordListAddPlaceholder), text: $newWord, disabled: session.isRunning) {
                    session.addBycatchWord(net, newWord)
                    newWord = ""
                }

                frequency
                if ["trx", "btc", "btc1"].contains(net) {
                    Text(session.t(.bycatchSlowNote))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if session.bycatchSettings[net] != nil {
                    Button(session.t(.bycatchReset)) { session.resetBycatch(net) }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
        .disabled(session.isRunning)
    }

    /// «≈ раз в N» при скорости видеокарты для этой сети.
    @ViewBuilder
    private var frequency: some View {
        let p = session.bycatchProbability(net)
        if p > 0 {
            let seconds = 1 / (p * session.gpuSpeed(for: net))
            Label(session.t(.bycatchEvery).replacingOccurrences(of: "{t}", with: Format.duration(seconds: seconds, session.language)),
                  systemImage: "clock")
                .font(.system(size: 10.5))
                .foregroundStyle(seconds < 5 ? Color.orange : Color.secondary)
        } else {
            Text(session.t(.bycatchNothing))
                .font(.system(size: 10.5))
                .foregroundStyle(.orange)
        }
    }
}
