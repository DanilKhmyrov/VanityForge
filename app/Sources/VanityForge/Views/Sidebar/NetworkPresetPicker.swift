import Foundation
import SwiftUI

struct NetworkPresetPicker: View {
    @Environment(SessionViewModel.self) private var session
    @Environment(AppCatalog.self) private var catalog

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                header
                SearchModeSwitcher()
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 12)

            // Середина прокручивается: раскрытый список условий, свои слова или
            // форма контракта больше не выталкивают кнопку старта за край окна.
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if session.searchMode == .wallets {
                        section(session.t(.sectionNetworks)) {
                            VStack(spacing: 8) {
                                ForEach(catalog.networkOrder, id: \.self) { key in
                                    NetworkChip(
                                        key: key,
                                        name: catalog.networkNames[key] ?? key,
                                        isSelected: session.selectedNetworks.contains(key),
                                        disabled: session.isRunning
                                    ) {
                                        session.toggleNetwork(key)
                                    }
                                }
                            }
                        }

                        section(session.t(.sectionCondition)) {
                            ConditionDropdown()
                        }

                        section(session.t(.sectionSettings)) {
                            settingsCard {
                                SplitKeyControl()
                                cardDivider
                                GPUToggle(hint: session.t(.useGPUHintWallets), cpuFallback: !session.willUseGPU && !session.fakeMode)
                                cardDivider
                                BycatchToggle()
                                cardDivider
                                workerControl
                                cardDivider
                                demoToggle
                            }
                        }
                    } else if session.searchMode == .avatar {
                        AvatarForm()
                        section(session.t(.sectionSettings)) {
                            settingsCard {
                                GPUToggle(hint: session.t(.avatarGPUOnly))
                                cardDivider
                                BycatchToggle()
                            }
                        }
                    } else {
                        Create2Form()
                        section(session.t(.sectionSettings)) {
                            settingsCard { workerControl }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }
            .scrollIndicators(.never)
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.025),
                        .init(color: .black, location: 0.97),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            )
            .disabled(session.hasPendingCheckpoint)

            VStack(spacing: 12) {
                LanguageSwitcher()
                StartStopButton()
                if session.phase == .paused && session.searchMode == .wallets && !session.fakeMode {
                    checkpointNote(session.language == .ru
                        ? "JSON хранит условия и счётчики, без приватных ключей. Продолжение начнётся с новых случайных кандидатов."
                        : "JSON stores settings and counters, never private keys. Resume starts with fresh random candidates.")
                } else if session.hasPendingCheckpoint {
                    HStack(alignment: .top, spacing: 6) {
                        checkpointNote(session.language == .ru
                            ? "Контрольная точка загружена. Условия заблокированы до продолжения поиска."
                            : "Checkpoint loaded. Settings are locked until this search resumes.")
                        Button {
                            session.discardImportedCheckpoint()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(session.language == .ru ? "Отменить импорт" : "Discard imported checkpoint")
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 20)
            .overlay(alignment: .top) {
                Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1)
            }
        }
        .frame(width: 306)
        .background(sidebarBackground)
        .overlay(alignment: .trailing) {
            LinearGradient(
                colors: [Color.white.opacity(0.09), .clear],
                startPoint: .leading, endPoint: .trailing
            )
            .frame(width: 1)
        }
    }

    private func checkpointNote(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 9))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
    }

    private var cardDivider: some View {
        Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1)
    }

    private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.035))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
                )
        )
    }

    private var sidebarBackground: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            LinearGradient(
                colors: [Color.white.opacity(0.05), .clear, Color.black.opacity(0.08)],
                startPoint: .top, endPoint: .bottom
            )
        }
        .shadow(color: .black.opacity(0.4), radius: 24, x: 8, y: 0)
    }

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.55, green: 0.32, blue: 0.98), Color(red: 0.16, green: 0.78, blue: 0.72)],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 32, height: 32)
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.35), lineWidth: 1)
                    )
                    .shadow(color: Color(red: 0.55, green: 0.32, blue: 0.98).opacity(0.5), radius: 10, y: 4)
                Image(systemName: "bolt.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("VanityForge")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                HStack(spacing: 6) {
                    Text(session.t(.appSubtitle))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Text("v\(SessionViewModel.appVersion)")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var workerControl: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(session.t(.workersTitle)).font(.system(size: 12, weight: .medium))
                Text(session.t(.workersSubtitle)).font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            Spacer()
            HStack(spacing: 8) {
                Button {
                    session.workerCount = max(1, session.workerCount - 1)
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 15))
                }
                .buttonStyle(.plain)
                .disabled(session.isRunning || session.workerCount <= 1)

                Text("\(session.workerCount)")
                    .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                    .frame(minWidth: 20)

                Button {
                    session.workerCount = min(session.maxWorkerCount, session.workerCount + 1)
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 15))
                }
                .buttonStyle(.plain)
                .disabled(session.isRunning || session.workerCount >= session.maxWorkerCount)
            }
            .foregroundStyle(.secondary)
        }
    }

    private var demoToggle: some View {
        Toggle(isOn: Binding(
            get: { session.fakeMode },
            set: { session.fakeMode = $0 }
        )) {
            VStack(alignment: .leading, spacing: 1) {
                Text(session.t(.demoModeTitle)).font(.system(size: 12, weight: .medium))
                Text(session.t(.demoModeSubtitle)).font(.system(size: 10)).foregroundStyle(.tertiary)
            }
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
        .disabled(session.isRunning)
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
                .tracking(0.6)
            content()
        }
    }
}

private struct NetworkChip: View {
    let key: String
    let name: String
    let isSelected: Bool
    let disabled: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                NetworkIcon(key: key, size: 22)
                    .shadow(color: NetworkVisual.accent(for: key).opacity(isSelected ? 0.6 : 0), radius: 6)
                Text(name)
                    .font(.system(size: 13, weight: .medium))
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(NetworkVisual.accent(for: key))
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background {
                if isSelected {
                    elevatedRow(accent: NetworkVisual.accent(for: key))
                } else {
                    plainRow
                }
            }
        }
        .buttonStyle(.plain)
        .opacity(disabled ? 0.5 : 1)
        .disabled(disabled)
        .scaleEffect(hovering && !disabled ? 1.02 : 1)
        .rotation3DEffect(.degrees(hovering && !disabled ? -1.5 : 0), axis: (x: 1, y: 0, z: 0), anchor: .center, perspective: 0.4)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: isSelected)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: hovering)
    }

    private func elevatedRow(accent: Color) -> some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(accent.opacity(0.16))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(accent.opacity(0.55), lineWidth: 1)
            )
            .shadow(color: accent.opacity(0.35), radius: 8, y: 3)
    }

    private var plainRow: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.white.opacity(0.04))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
            )
    }
}

/// Выпадающее меню условий поиска: свёрнуто показывает только выбранное
/// условие (список пресетов + описания редкости/времени иначе съедал бы
/// слишком много вертикального места в сайдбаре), разворачивается по клику.
private struct ConditionDropdown: View {
    @Environment(SessionViewModel.self) private var session
    @Environment(AppCatalog.self) private var catalog
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selectedLabel)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        if let rarity = session.targetRarity {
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
            }
            .buttonStyle(.plain)
            .disabled(session.isRunning)

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    SpeedSourceControl()

                    Divider().overlay(Color.white.opacity(0.08))

                    VStack(spacing: 3) {
                        ForEach(session.availablePresets) { option in
                            ConditionRow(
                                description: option.description,
                                rarity: session.presetRarity(option),
                                isSelected: session.selectedPreset == option.key
                            ) {
                                session.selectedPreset = option.key
                                withAnimation(.easeOut(duration: 0.16)) { expanded = false }
                            }
                        }
                        ConditionRow(
                            description: session.t(.customPatternPlaceholderShort),
                            rarity: nil,
                            isSelected: session.isCustomPreset
                        ) {
                            session.selectedPreset = SessionViewModel.customPresetKey
                            withAnimation(.easeOut(duration: 0.16)) { expanded = false }
                        }
                    }
                }
                .padding(10)
                .elevatedGlass(cornerRadius: 12, intensity: 0.6)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if session.isCustomPreset {
                CustomPatternInput()
                    .transition(.opacity.combined(with: .move(edge: .top)))
            } else if session.selectedPreset == "word" {
                WordListInput()
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeOut(duration: 0.18), value: session.isCustomPreset)
        .animation(.easeOut(duration: 0.18), value: session.selectedPreset == "word")
    }

    private var selectedLabel: String {
        if session.isCustomPreset {
            let text = session.customPatternText.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? session.t(.customPatternPlaceholderShort) : "\(session.t(.customPatternSelected)): \"\(text)\""
        }
        return session.availablePresets.first(where: { $0.key == session.selectedPreset })?.description ?? session.t(.selectCondition)
    }
}

private struct ConditionRow: View {
    let description: String
    let rarity: UInt64?
    let isSelected: Bool
    let action: () -> Void

    @Environment(SessionViewModel.self) private var session
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 13))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.white.opacity(0.3))
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(description)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if let rarity {
                        HStack(spacing: 6) {
                            Text("1 : \(Format.compact(rarity, session.language))")
                                .font(.system(size: 10, design: .monospaced))
                            if let eta = session.etaSeconds(forRarity: rarity) {
                                Text("·")
                                Label(Format.duration(seconds: eta, session.language), systemImage: "clock")
                                    .font(.system(size: 10))
                                    .labelStyle(.titleAndIcon)
                            }
                        }
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(hovering ? Color.white.opacity(0.08) : (isSelected ? Color.accentColor.opacity(0.12) : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.1), value: hovering)
    }
}

private struct SpeedSourceControl: View {
    @Environment(SessionViewModel.self) private var session

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "speedometer")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                Text(session.t(.speedEstimateTitle))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }

            HStack(spacing: 6) {
                HStack(spacing: 2) {
                    Button {
                        session.speedEstimateAuto = true
                    } label: {
                        Text(session.t(.speedAuto))
                            .font(.system(size: 10.5, weight: .medium))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Capsule().fill(session.speedEstimateAuto ? Color.white.opacity(0.14) : Color.clear))
                            .foregroundStyle(session.speedEstimateAuto ? .primary : .secondary)
                    }
                    .buttonStyle(.plain)

                    Button {
                        session.speedEstimateAuto = false
                    } label: {
                        Text(session.t(.speedManual))
                            .font(.system(size: 10.5, weight: .medium))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Capsule().fill(!session.speedEstimateAuto ? Color.white.opacity(0.14) : Color.clear))
                            .foregroundStyle(!session.speedEstimateAuto ? .primary : .secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(2)
                .background(Capsule().fill(Color.white.opacity(0.03)))

                if session.speedEstimateAuto {
                    Text(session.lastMeasuredSpeed.map { "\(Format.compact($0, session.language)) \(session.t(.unitAddrPerSec))" } ?? session.t(.noData))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                } else {
                    TextField(session.t(.unitAddrPerSec), text: Binding(
                        get: { session.manualSpeedText },
                        set: { session.manualSpeedText = $0 }
                    ))
                    .textFieldStyle(.plain)
                    .font(.system(size: 10.5, design: .monospaced))
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .frame(width: 80)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.06)))
                }
            }
        }
    }
}

private struct CustomPatternInput: View {
    @Environment(SessionViewModel.self) private var session
    @Environment(AppCatalog.self) private var catalog

    private var rarity: UInt64? {
        catalog.customPatternRarity(
            pattern: session.customPatternText.trimmingCharacters(in: .whitespacesAndNewlines),
            mode: session.customPatternMode,
            networks: session.selectedNetworks,
            caseSensitive: session.customPatternCaseSensitive
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    ForEach(CustomPatternMode.allCases) { mode in
                        Button {
                            session.customPatternMode = mode
                        } label: {
                            Text(mode.label(session.language))
                                .font(.system(size: 10, weight: .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .padding(.horizontal, 7).padding(.vertical, 5)
                                .frame(maxWidth: .infinity)
                                .background(
                                    Capsule().fill(session.customPatternMode == mode ? Color.white.opacity(0.12) : Color.clear)
                                )
                                .foregroundStyle(session.customPatternMode == mode ? .primary : .secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(Capsule().fill(Color.white.opacity(0.04)))
                .disabled(session.isRunning)

                AlphabetHintButton(networks: session.selectedNetworks)
            }

            TextField(placeholder, text: Binding(
                get: { session.customPatternText },
                set: { session.customPatternText = $0 }
            ))
            .textFieldStyle(.plain)
            .font(.system(size: 12.5, design: .monospaced))
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.05)))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
            )
            .disabled(session.isRunning)

            Toggle(isOn: Binding(
                get: { session.customPatternCaseSensitive },
                set: { session.customPatternCaseSensitive = $0 }
            )) {
                Text(session.t(.caseSensitiveToggle))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .disabled(session.isRunning)

            if let issue = session.customPatternIssue {
                Label(issue, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let rarity {
                let dangerous = Format.rarityIsDangerous(rarity)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Image(systemName: dangerous ? "exclamationmark.triangle.fill" : "sparkles")
                            .font(.system(size: 9.5))
                        Text(dangerous
                             ? "\(session.t(.dangerousPatternPrefix))1 : \(Format.compact(rarity, session.language))"
                             : "\(session.t(.rarityApprox))1 : \(Format.compact(rarity, session.language))")
                            .font(.system(size: 10.5))
                    }
                    if let eta = session.etaSeconds(forRarity: rarity) {
                        Text("\(session.t(.etaLabel))\(Format.duration(seconds: eta, session.language))")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.tertiary)
                    }
                }
                .foregroundStyle(dangerous ? Color.orange : Color.secondary)
                .transition(.opacity)
                .animation(.easeOut(duration: 0.15), value: rarity)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 2)
    }

    private var placeholder: String {
        switch session.customPatternMode {
        case .prefix: return session.t(.placeholderPrefix)
        case .suffix: return session.t(.placeholderSuffix)
        case .contains: return session.t(.placeholderContains)
        }
    }
}

private struct WordListInput: View {
    @Environment(SessionViewModel.self) private var session
    @Environment(AppCatalog.self) private var catalog
    @State private var newWordText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            wordSection(title: session.t(.wordListDefaults), words: catalog.defaultWords, removable: false)

            if !session.customWords.isEmpty {
                wordSection(title: session.t(.wordListCustom), words: session.customWords, removable: true)
            }

            HStack(spacing: 6) {
                TextField(session.t(.wordListAddPlaceholder), text: $newWordText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5, design: .monospaced))
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.05)))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
                    .onSubmit(addWord)
                    .disabled(session.isRunning)
                Button(action: addWord) {
                    Image(systemName: "plus.circle.fill").font(.system(size: 15))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(session.isRunning || newWordText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if session.selectedWords.isEmpty {
                Text(session.t(.wordListNoneSelected))
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 2)
    }

    @ViewBuilder
    private func wordSection(title: String, words: [String], removable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title.uppercased())
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.tertiary)
                .tracking(0.4)
            FlowLayout(spacing: 6) {
                ForEach(words, id: \.self) { word in
                    WordChip(
                        word: word,
                        isSelected: session.selectedWords.contains(word),
                        removable: removable,
                        disabled: session.isRunning
                    ) {
                        session.toggleWord(word)
                    } onRemove: {
                        session.removeCustomWord(word)
                    }
                }
            }
        }
    }

    private func addWord() {
        session.addCustomWord(newWordText)
        newWordText = ""
    }
}

private struct WordChip: View {
    let word: String
    let isSelected: Bool
    let removable: Bool
    let disabled: Bool
    let onToggle: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text(word)
                .font(.system(size: 10.5, design: .monospaced))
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
        .background(Capsule().fill(isSelected ? Color.accentColor.opacity(0.22) : Color.white.opacity(0.05)))
        .overlay(Capsule().strokeBorder(isSelected ? Color.accentColor.opacity(0.5) : Color.white.opacity(0.1), lineWidth: 1))
        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
        .opacity(disabled ? 0.5 : 1)
        .contentShape(Capsule())
        .onTapGesture { if !disabled { onToggle() } }
    }
}

private struct AlphabetHintButton: View {
    let networks: Set<String>
    @Environment(SessionViewModel.self) private var session
    @Environment(AppCatalog.self) private var catalog
    @State private var showing = false

    var body: some View {
        Button {
            showing = true
        } label: {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 13))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tertiary)
        .help(session.t(.alphabetHintHelp))
        .popover(isPresented: $showing, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 12) {
                Text(session.t(.allowedChars))
                    .font(.system(size: 12, weight: .semibold))

                let relevant = catalog.networkOrder.filter { networks.contains($0) }
                ForEach(relevant.isEmpty ? catalog.networkOrder : relevant, id: \.self) { net in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            NetworkIcon(key: net, size: 14)
                            Text(catalog.networkNames[net] ?? net)
                                .font(.system(size: 12, weight: .medium))
                        }
                        if let info = NetworkAlphabet.info[net] {
                            Text(info.chars)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                            if let note = info.note(session.language) {
                                Text(note)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
            }
            .padding(14)
            .frame(width: 250, alignment: .leading)
        }
    }
}

private struct SplitKeyControl: View {
    @Environment(SessionViewModel.self) private var session

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { session.splitKeyEnabled }, set: { session.splitKeyEnabled = $0 })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(session.t(.splitKeyTitle)).font(.system(size: 12, weight: .medium))
                    Text(session.t(.splitKeySubtitle)).font(.system(size: 10)).foregroundStyle(.tertiary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.mini)

            if session.splitKeyEnabled {
                TextField(session.t(.splitKeyPlaceholder), text: Binding(
                    get: { session.splitKeyPublic },
                    set: { session.splitKeyPublic = $0; session.saveCreate2Settings() }
                ))
                .textFieldStyle(.plain)
                .font(.system(size: 11, design: .monospaced))
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.05)))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(session.splitKeyPublic.isEmpty || session.splitKeyValid
                                      ? Color.white.opacity(0.1) : Color.orange.opacity(0.7), lineWidth: 1)
                )
                .help(session.t(.splitKeyHint))

                Text(session.t(.splitKeyHint))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)

                if !session.splitKeyNetworksOK {
                    Label(session.t(.splitKeyNetworksOnly), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                } else if !session.splitKeyPublic.isEmpty && !session.splitKeyValid {
                    Label(session.t(.splitKeyInvalid), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }
            }
        }
        .disabled(session.isRunning)
        .animation(.easeOut(duration: 0.18), value: session.splitKeyEnabled)
    }
}

private struct SearchModeSwitcher: View {
    @Environment(SessionViewModel.self) private var session
    @Namespace private var pill

    var body: some View {
        HStack(spacing: 2) {
            ForEach(SearchMode.allCases) { mode in
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) { session.searchMode = mode }
                } label: {
                    Label(mode.label(session.language), systemImage: mode.icon)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity)
                        .background {
                            if session.searchMode == mode {
                                Capsule().fill(Color.white.opacity(0.13))
                                    .matchedGeometryEffect(id: "mode-pill", in: pill)
                            }
                        }
                        .foregroundStyle(session.searchMode == mode ? .primary : .secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.white.opacity(0.04)).overlay(Capsule().strokeBorder(Color.white.opacity(0.07), lineWidth: 1)))
        .disabled(session.isRunning || session.hasPendingCheckpoint)
    }
}

private struct LanguageSwitcher: View {
    @Environment(SessionViewModel.self) private var session

    var body: some View {
        HStack(spacing: 2) {
            ForEach(AppLanguage.allCases) { lang in
                Button {
                    session.language = lang
                } label: {
                    Text(lang.rawValue.uppercased())
                        .font(.system(size: 10.5, weight: .semibold))
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .frame(maxWidth: .infinity)
                        .background(Capsule().fill(session.language == lang ? Color.white.opacity(0.14) : Color.clear))
                        .foregroundStyle(session.language == lang ? .primary : .secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.white.opacity(0.03)))
    }
}

private struct StartStopButton: View {
    @Environment(SessionViewModel.self) private var session
    @State private var showingImporter = false
    @State private var showingExporter = false
    @State private var exportDocument: SearchCheckpointDocument?
    @State private var checkpointError: String?

    var body: some View {
        // Пульс активен только пока движки действительно считают адреса.
        Group {
            if session.phase == .running {
                TimelineView(.animation) { timeline in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    button(pulse: sin(t * 2.8) * 0.5 + 0.5)
                }
            } else {
                button(pulse: 0)
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            do {
                let urls = try result.get()
                guard let url = urls.first else { return }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let checkpoint = try SearchCheckpoint.decode(Data(contentsOf: url))
                try session.importSearchCheckpoint(checkpoint)
            } catch {
                if (error as NSError).code != NSUserCancelledError {
                    checkpointError = error.localizedDescription
                }
            }
        }
        .fileExporter(isPresented: $showingExporter, document: exportDocument, contentType: .json,
                      defaultFilename: "VanityForge-Checkpoint") { result in
            if case .failure(let error) = result, (error as NSError).code != NSUserCancelledError {
                checkpointError = error.localizedDescription
            }
            exportDocument = nil
        }
        .alert(session.language == .ru ? "Контрольная точка" : "Search checkpoint",
               isPresented: Binding(get: { checkpointError != nil }, set: { if !$0 { checkpointError = nil } })) {
            Button(session.language == .ru ? "ОК" : "OK", role: .cancel) { checkpointError = nil }
        } message: {
            Text(checkpointError ?? "")
        }
    }

    private func button(pulse: Double) -> some View {
        HStack(spacing: 8) {
            Button {
                switch session.phase {
                case .idle: session.start()
                case .running: session.pause()
                case .paused: session.resume()
                case .pausing, .resuming, .stopping: break
                }
            } label: {
                HStack(spacing: 8) {
                    if session.phase == .pausing || session.phase == .resuming || session.phase == .stopping {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Image(systemName: primaryIcon)
                    }
                    Text(primaryLabel)
                        .font(.system(size: 14, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .foregroundStyle(.white)
                .background(Capsule().fill(accentGradient))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.35 + pulse * 0.25), lineWidth: 1))
                .shadow(color: buttonShadowColor.opacity(0.45 + pulse * 0.3), radius: 14 + pulse * 8, y: 6)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(primaryDisabled)

            if session.phase == .idle {
                Button { showingImporter = true } label: {
                    Image(systemName: "square.and.arrow.down")
                        .frame(width: 42, height: 46)
                        .foregroundStyle(.white)
                        .background(Capsule().fill(Color.white.opacity(0.10)))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help(session.language == .ru ? "Импортировать JSON" : "Import checkpoint JSON")
                .accessibilityLabel(session.language == .ru ? "Импортировать JSON" : "Import checkpoint JSON")
            }

            if session.phase == .paused && session.searchMode == .wallets && !session.fakeMode {
                Button {
                    do {
                        exportDocument = SearchCheckpointDocument(checkpoint: try session.makeSearchCheckpoint())
                        showingExporter = true
                    } catch {
                        checkpointError = error.localizedDescription
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .frame(width: 42, height: 46)
                        .foregroundStyle(.white)
                        .background(Capsule().fill(Color.white.opacity(0.10)))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help(session.language == .ru ? "Экспортировать поиск в JSON" : "Export search checkpoint as JSON")
                .accessibilityLabel(session.language == .ru ? "Экспортировать поиск в JSON" : "Export search checkpoint as JSON")
            }

            if session.isRunning {
                Button { session.stop() } label: {
                    Group {
                        if session.phase == .stopping {
                            ProgressView().controlSize(.small).tint(.white)
                        } else {
                            Image(systemName: "stop.fill")
                        }
                    }
                    .frame(width: 46, height: 46)
                    .foregroundStyle(.white)
                    .background(Capsule().fill(Color.red.opacity(0.82)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(session.phase == .stopping)
                .help(session.t(.stopSearch))
                .accessibilityLabel(session.t(.stopSearch))
            }
        }
    }

    private var primaryLabel: String {
        switch session.phase {
        case .idle: return session.t(.startSearch)
        case .running: return session.t(.pauseSearch)
        case .pausing: return session.t(.pausing)
        case .paused: return session.t(.resumeSearch)
        case .resuming: return session.t(.resuming)
        case .stopping: return session.t(.stopping)
        }
    }

    private var primaryIcon: String {
        switch session.phase {
        case .idle: return "bolt.fill"
        case .running: return "pause.fill"
        case .paused: return "play.fill"
        case .pausing, .resuming, .stopping: return "bolt.fill"
        }
    }

    private var primaryDisabled: Bool {
        switch session.phase {
        case .idle: return !session.canStart
        case .pausing, .resuming, .stopping: return true
        case .running, .paused: return false
        }
    }

    private var buttonShadowColor: Color {
        session.accentKey.map(NetworkVisual.accent(for:)) ?? .accentColor
    }

    private var accentGradient: LinearGradient {
        if let key = session.accentKey {
            return NetworkVisual.gradient(for: key)
        }
        return LinearGradient(colors: [.gray, .gray.opacity(0.6)], startPoint: .leading, endPoint: .trailing)
    }
}
