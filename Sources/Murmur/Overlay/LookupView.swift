import AppKit
import MurmurCore
import SwiftUI

/// Root container hosted inside `LookupPanel`: aligns the visible glass card to
/// the anchored edge inside a transparent shadow margin and reports measured
/// card sizes back to `LookupController`.
struct LookupHostView: View {
    let model: LookupModel
    let engine: LookupEngine
    let onCardSizeChange: (CGSize) -> Void
    let onDragDelta: (NSPoint, CGFloat, CGFloat) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let pad = LookupController.shadowPad
        let alignment: Alignment = model.anchorBelow ? .top : .bottom
        ZStack(alignment: alignment) {
            if model.isVisible {
                LookupView(
                    model: model,
                    engine: engine,
                    snapshot: false,
                    onSizeChange: onCardSizeChange,
                    onDragDelta: onDragDelta
                )
                .padding(.top, pad.top)
                .padding(.leading, pad.leading)
                .padding(.bottom, pad.bottom)
                .padding(.trailing, pad.trailing)
                .transition(
                    reduceMotion
                        ? .opacity
                        : AnyTransition(LookupTransition(anchorBelow: model.anchorBelow))
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        .animation(
            reduceMotion
                ? .easeInOut(duration: 0.14)
                : (model.isVisible
                   ? .spring(response: 0.30, dampingFraction: 0.84)
                   : .easeOut(duration: 0.16)),
            value: model.isVisible
        )
        .environment(\.colorScheme, .dark)
    }
}

/// The Quick Lookup card in Murmur's dark smoked Liquid Glass.
/// Renders identically inside `LookupPanel` and in headless offscreen snapshots.
struct LookupView: View {
    let model: LookupModel
    var engine: LookupEngine? = nil
    var snapshot = false
    var onSizeChange: ((CGSize) -> Void)? = nil
    var onDragDelta: ((NSPoint, CGFloat, CGFloat) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animatedSize = CGSize.zero

    static let compactWidth: CGFloat = 368
    static let sentenceWidth: CGFloat = 398
    static let maxBodyHeight: CGFloat = 440

    private static let teal = Color(hex: 0x3DD6C0)
    private static let sky = Color(hex: 0x6DB8FF)

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 20, style: .continuous) }

    private var cardWidth: CGFloat {
        if case .sentence = model.phase.entry?.mode { return Self.sentenceWidth }
        return Self.compactWidth
    }

    var body: some View {
        LookupCardLayout(size: snapshot ? .zero : animatedSize, anchorTop: model.anchorBelow) {
            cardContents
                .frame(width: cardWidth, alignment: .leading)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
                    guard newSize.width > 0, newSize.height > 0 else { return }
                    onSizeChange?(newSize)
                    if snapshot || animatedSize == .zero {
                        animatedSize = newSize
                    } else if newSize != animatedSize {
                        withAnimation(reduceMotion ? .easeOut(duration: 0.14) : .spring(response: 0.34, dampingFraction: 0.86)) {
                            animatedSize = newSize
                        }
                    }
                }
        }
        .background { auraLayer }
        .background(surface)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    colors: [.white.opacity(0.24), .white.opacity(0.055)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.6
            )
        )
        .modifier(SoftShadow(cornerRadius: 20, opacity: 0.34, radius: 22, y: 12))
        .environment(\.colorScheme, .dark)
    }

    // MARK: Surface & Ambient Aura

    @ViewBuilder private var surface: some View {
        if snapshot {
            shape.fill(Color(white: 0.11, opacity: 0.95))
        } else {
            shape.fill(Color.black.opacity(0.40))
                .glassEffect(.regular.tint(Color.black.opacity(0.28)), in: shape)
        }
    }

    @ViewBuilder private var auraLayer: some View {
        ZStack {
            if model.phase.isStreamingOrLoading {
                TimelineView(.animation(paused: reduceMotion || snapshot)) { ctx in
                    let t = (reduceMotion || snapshot) ? 0.0 : ctx.date.timeIntervalSinceReferenceDate
                    ZStack {
                        LookupAura(color: Self.teal, strength: 0.24 + 0.07 * sin(t * 2.1))
                            .frame(width: 280, height: 110)
                            .offset(x: CGFloat(sin(t * 0.85)) * 55, y: -24)
                        LookupAura(color: Color(hex: 0x2F7BF5), strength: 0.18 + 0.06 * cos(t * 1.6))
                            .frame(width: 240, height: 100)
                            .offset(x: CGFloat(cos(t * 0.7)) * -50, y: -18)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            } else if case .error = model.phase {
                LookupAura(color: Brand.coral, strength: 0.22)
                    .frame(width: 280, height: 100)
                    .offset(y: -26)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                // Calm, ultra-subtle settled sheen so reading stays distraction-free.
                LookupAura(color: Self.teal, strength: 0.11)
                    .frame(width: 280, height: 96)
                    .offset(x: -30, y: -32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }

            if model.copiedID == "primary" {
                LookupAura(color: Brand.mint, strength: 0.26)
                    .frame(width: 220, height: 84)
                    .offset(x: 60, y: 24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.26), value: model.phase.isStreamingOrLoading)
        .animation(.easeOut(duration: 0.2), value: model.copiedID == "primary")
    }

    // MARK: Card Contents

    private var cardContents: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar

            Group {
                switch model.phase {
                case .scratchpad:
                    ScratchpadBody(model: model, engine: engine)
                        .transition(.opacity)
                case .loading(let query, _, let thinking, let retry):
                    LoadingBody(query: query, thinking: thinking, retry: retry, snapshot: snapshot)
                        .transition(.opacity)
                case .streaming(let query, let entry), .ready(let query, let entry):
                    if entry.mode == .dictionary {
                        DictionaryBody(
                            entry: entry,
                            model: model,
                            engine: engine,
                            isStreaming: model.phase.isStreamingOrLoading
                        )
                        .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
                    } else {
                        SentenceBody(
                            query: query,
                            entry: entry,
                            model: model,
                            engine: engine,
                            isStreaming: model.phase.isStreamingOrLoading
                        )
                        .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
                    }
                case .error(_, let message, let page):
                    ErrorBody(message: message, settingsPage: page, engine: engine)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? .easeOut(duration: 0.14) : .easeOut(duration: 0.2), value: phaseKindKey)

            if let entry = model.phase.entry {
                footerBar(for: entry)
            }
        }
    }

    private var phaseKindKey: String {
        switch model.phase {
        case .scratchpad: return "scratchpad"
        case .loading: return "loading"
        case .streaming(_, let e): return "streaming-\(e.mode.rawValue)-\(model.transitionToken)"
        case .ready(_, let e): return "ready-\(e.mode.rawValue)-\(model.transitionToken)"
        case .error: return "error"
        }
    }

    // MARK: Header Bar (Slim + Drag-to-Pin)

    private var headerBar: some View {
        ZStack {
            if let onDragDelta {
                WindowDragArea(onDragDelta: onDragDelta)
            }
            HStack(spacing: 6) {
                if !model.history.isEmpty {
                    HeaderIconButton(symbol: "chevron.left", help: "Back") {
                        engine?.goBack()
                    }
                    .transition(.scale(scale: 0.7).combined(with: .opacity))
                } else if model.phase.isStreamingOrLoading {
                    Circle()
                        .fill(Self.teal)
                        .frame(width: 6, height: 6)
                        .shadow(color: Self.teal.opacity(0.85), radius: 3)
                        .padding(.leading, 4)
                        .transition(.opacity)
                }

                Spacer(minLength: 8)

                if !model.phase.isScratchpad {
                    HeaderIconButton(symbol: "magnifyingglass", help: "Type another word or sentence") {
                        engine?.enterEditMode()
                    }
                }

                HeaderIconButton(
                    symbol: model.pinned ? "pin.fill" : "pin",
                    tint: model.pinned ? Self.teal : nil,
                    rotation: model.pinned ? 0 : 40,
                    help: model.pinned ? "Unpin popup" : "Pin popup on screen"
                ) {
                    engine?.togglePin()
                }

                HeaderIconButton(symbol: "xmark", help: "Close (Esc)") {
                    engine?.dismiss()
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
        }
        .frame(height: 34)
        .overlay(alignment: .bottom) {
            Rectangle().fill(.white.opacity(0.065)).frame(height: 0.5)
        }
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.3, dampingFraction: 0.8),
                   value: model.history.isEmpty)
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.28, dampingFraction: 0.75),
                   value: model.pinned)
    }

    // MARK: Footer Bar

    private func footerBar(for entry: LookupEntry) -> some View {
        let primaryCopied = model.copiedID == "primary"
        let fullCopied = model.copiedID == "full"
        let canCopy = !(entry.primaryCopyText.isEmpty)
        let player = PronunciationPlayer.shared

        return HStack(spacing: 8) {
            if entry.mode == .sentence {
                let speakTarget = entry.translation.trimmingCharacters(in: .whitespacesAndNewlines)
                let outputLooksChinese = LookupDirection.optimisticGuess(for: speakTarget).sourceIsChinese
                let accent: PronunciationPlayer.Accent = outputLooksChinese ? .zh : .us
                let speakID = "sentence-out"
                let isSpeaking = player.activeID == speakID

                FooterGhostButton(
                    symbol: isSpeaking ? "speaker.wave.2.fill" : "speaker.wave.2",
                    label: isSpeaking ? "Playing" : "Listen",
                    active: isSpeaking,
                    activeTint: Self.teal,
                    disabled: speakTarget.isEmpty
                ) {
                    engine?.speak(speakTarget, accent: accent, id: speakID)
                }
            } else {
                FooterGhostButton(
                    symbol: fullCopied ? "checkmark" : "doc.on.clipboard",
                    label: fullCopied ? "Full copied" : "Copy full",
                    active: fullCopied,
                    activeTint: Brand.mint,
                    disabled: !canCopy
                ) {
                    engine?.copyFullEntry()
                }
            }

            Spacer(minLength: 8)

            PrimaryCopyButton(
                copied: primaryCopied,
                enabled: canCopy,
                showReturnHint: !model.pinned && model.canQuickCopy,
                help: entry.mode == .dictionary ? "Copy core translation (Return)" : "Copy translation (Return)"
            ) {
                engine?.copyPrimary()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .overlay(alignment: .top) {
            Rectangle().fill(.white.opacity(0.065)).frame(height: 0.5)
        }
    }
}

// MARK: - Scratchpad Body

private struct ScratchpadBody: View {
    @Bindable var model: LookupModel
    var engine: LookupEngine?
    @FocusState private var focused: Bool
    @State private var hoveringSubmit = false

    private var canSubmit: Bool {
        !model.scratchpadText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "translate")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Brand.translate)

            TextField("Type a word, term, or sentence…", text: $model.scratchpadText)
                .textFieldStyle(.plain)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(0.95))
                .focused($focused)
                .onSubmit { engine?.submitScratchpad() }

            Button {
                engine?.submitScratchpad()
            } label: {
                Image(systemName: "return")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(canSubmit ? .white : .white.opacity(0.32))
                    .frame(width: 26, height: 23)
                    .background(
                        RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                            .fill(
                                canSubmit
                                    ? Color(hex: 0x3DD6C0).opacity(hoveringSubmit ? 0.44 : 0.28)
                                    : .white.opacity(0.06)
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                            .strokeBorder(
                                canSubmit
                                    ? Color(hex: 0x3DD6C0).opacity(hoveringSubmit ? 0.72 : 0.45)
                                    : .white.opacity(0.1),
                                lineWidth: hoveringSubmit && canSubmit ? 0.8 : 0.5
                            )
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
            }
            .buttonStyle(LookupPressButtonStyle(scale: 0.93))
            .disabled(!canSubmit)
            .alwaysHover(enabled: canSubmit) { hoveringSubmit = $0 }
            .animation(.easeOut(duration: 0.14), value: hoveringSubmit)
            .help("Look up (Return)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .onAppear {
            DispatchQueue.main.async { focused = true }
        }
        .onChange(of: model.focusScratchpadToken) {
            DispatchQueue.main.async { focused = true }
        }
    }
}

// MARK: - Loading Body

private struct LoadingBody: View {
    let query: String
    let thinking: Bool
    let retry: Int
    let snapshot: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var statusText: String {
        if retry > 0 { return "Retrying · \(retry) of 3" }
        return thinking ? "Thinking" : "Looking up"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(query.replacingOccurrences(of: "\n", with: " "))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Image(systemName: "translate")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Brand.translate)
                        .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion && !snapshot)
                    LookupShimmerText(text: statusText, snapshot: snapshot)
                }

                // Subtle breathing skeleton lines hint at incoming content without jumping.
                SkeletonBar(widthFraction: 0.88, snapshot: snapshot)
                SkeletonBar(widthFraction: 0.56, snapshot: snapshot)
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 14)
    }
}

// MARK: - Dictionary Body

private struct DictionaryBody: View {
    let entry: LookupEntry
    let model: LookupModel
    var engine: LookupEngine?
    let isStreaming: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let teal = Color(hex: 0x3DD6C0)
    private static let sky = Color(hex: 0x6DB8FF)

    var body: some View {
        FadingScrollContainer(maxHeight: LookupView.maxBodyHeight) {
            VStack(alignment: .leading, spacing: 10) {
                // 1. Hero headword + semantic tags
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(entry.headword)
                            .font(.system(size: 21, weight: .bold))
                            .tracking(-0.3)
                            .foregroundStyle(.white.opacity(0.97))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)

                        if !entry.tags.isEmpty {
                            HStack(spacing: 4) {
                                ForEach(entry.tags, id: \.self) { tag in
                                    Text(tag)
                                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                                        .foregroundStyle(Self.teal.opacity(0.95))
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(Self.teal.opacity(0.13)))
                                        .overlay(Capsule().strokeBorder(Self.teal.opacity(0.28), lineWidth: 0.5))
                                }
                            }
                        }
                    }

                    // 2. Crisp 1-line primary equivalent (clickable to copy)
                    if !entry.brief.isEmpty {
                        CopyableRow(
                            id: "brief",
                            copied: model.copiedID == "brief",
                            insetHorizontal: 6,
                            insetVertical: 3
                        ) {
                            engine?.copyInline(entry.brief, id: "brief")
                        } content: {
                            Text(entry.brief)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(.white.opacity(0.92))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, -6)
                        .transition(.opacity.combined(with: .offset(y: 4)))
                    }
                }

                // 3. Phonetics & Youdao audio pronunciation
                if showPhoneticsRow {
                    phoneticsRow
                        .transition(.opacity.combined(with: .offset(y: 4)))
                }

                // 4. Context-aware sense callout (when surrounding text disambiguates a meaning)
                if let ctx = entry.contextSense {
                    ContextSenseCard(
                        sense: ctx,
                        copied: model.copiedID == "context"
                    ) {
                        engine?.copyInline(ctx.meaning, id: "context")
                    }
                    .transition(.opacity.combined(with: .offset(y: 4)))
                }

                // 5. Aligned POS definitions
                if !entry.definitions.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(entry.definitions.enumerated()), id: \.offset) { index, def in
                            let rowID = "def-\(index)"
                            CopyableRow(
                                id: rowID,
                                copied: model.copiedID == rowID,
                                insetHorizontal: 6,
                                insetVertical: 4
                            ) {
                                engine?.copyInline(def.meaning, id: rowID)
                            } content: {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    if !def.pos.isEmpty {
                                        Text(def.pos)
                                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                            .italic()
                                            .foregroundStyle(posColor(def.pos))
                                            .frame(width: 32, alignment: .leading)
                                    }
                                    Text(def.meaning)
                                        .font(.system(size: 13))
                                        .lineSpacing(3.2)
                                        .foregroundStyle(.white.opacity(0.88))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.horizontal, -6)
                        }
                    }
                    .transition(.opacity.combined(with: .offset(y: 4)))
                }

                // 6. Compact wrapped word-form chips (click to drill down)
                if !entry.forms.isEmpty {
                    Rectangle().fill(.white.opacity(0.08)).frame(height: 0.5)
                    FlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                        ForEach(Array(entry.forms.enumerated()), id: \.offset) { _, form in
                            FormChip(label: form.label, word: form.word) {
                                engine?.drillDown(to: form.word)
                            }
                        }
                    }
                    .transition(.opacity.combined(with: .offset(y: 4)))
                }

                // 7. High-signal collocations & phrases (click term to drill down, click gloss/icon to copy)
                if !entry.phrases.isEmpty {
                    Rectangle().fill(.white.opacity(0.08)).frame(height: 0.5)
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(entry.phrases.enumerated()), id: \.offset) { index, phrase in
                            let pid = "phrase-\(index)"
                            PhraseRow(
                                phrase: phrase,
                                copied: model.copiedID == pid,
                                onDrillDown: { engine?.drillDown(to: phrase.term) },
                                onCopy: { engine?.copyInline(phrase.gloss, id: pid) }
                            )
                        }
                    }
                    .transition(.opacity.combined(with: .offset(y: 4)))
                }

                if isStreaming {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini).tint(Self.teal)
                        Text("Streaming…")
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 13)
        }
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .easeOut(duration: 0.18), value: entry)
    }

    private var showPhoneticsRow: Bool {
        entry.phoneticUS != nil || entry.phoneticUK != nil || entry.pinyin != nil || !entry.headword.isEmpty
    }

    private var phoneticsRow: some View {
        let player = PronunciationPlayer.shared
        let isChineseHeadword = entry.pinyin != nil
            || (entry.phoneticUS == nil && entry.phoneticUK == nil && entry.direction.sourceIsChinese)
        return FlowLayout(horizontalSpacing: 7, verticalSpacing: 6) {
            if isChineseHeadword {
                let id = "audio-zh"
                PhoneticPill(
                    badge: entry.pinyin == nil ? "中文" : nil,
                    phonetic: entry.pinyin ?? "Pronounce",
                    playing: player.activeID == id,
                    loading: player.loadingID == id
                ) {
                    engine?.speak(entry.headword, accent: .zh, id: id)
                }
            } else {
                let usID = "audio-us"
                let ukID = "audio-uk"
                PhoneticPill(
                    badge: "US",
                    phonetic: entry.phoneticUS,
                    playing: player.activeID == usID,
                    loading: player.loadingID == usID
                ) {
                    engine?.speak(entry.headword, accent: .us, id: usID)
                }
                if entry.phoneticUK != nil || entry.phoneticUS != nil {
                    let ukLabel = (entry.phoneticUK != nil && entry.phoneticUK != entry.phoneticUS)
                        ? entry.phoneticUK
                        : nil
                    PhoneticPill(
                        badge: "UK",
                        phonetic: ukLabel,
                        playing: player.activeID == ukID,
                        loading: player.loadingID == ukID
                    ) {
                        engine?.speak(entry.headword, accent: .uk, id: ukID)
                    }
                }
            }
        }
    }

    private func posColor(_ pos: String) -> Color {
        let p = pos.lowercased()
        if p.hasPrefix("v") { return Self.teal }
        if p.hasPrefix("n") { return Self.sky }
        if p.hasPrefix("adj") || p.hasPrefix("adv") { return Color(hex: 0xB79AFF) }
        return .white.opacity(0.62)
    }
}

// MARK: - Sentence Body

private struct SentenceBody: View {
    let query: String
    let entry: LookupEntry
    let model: LookupModel
    var engine: LookupEngine?
    let isStreaming: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveringSource = false

    private var canExpandSource: Bool {
        query.count > 42 || query.contains("\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Subtle collapsible source strip (1 line by default so translation is hero).
            let stripContent = HStack(alignment: .top, spacing: 6) {
                Text(model.sourceExpanded ? query : query.replacingOccurrences(of: "\n", with: " "))
                    .font(.system(size: 12))
                    .lineSpacing(2.5)
                    .foregroundStyle(.white.opacity(hoveringSource && canExpandSource ? 0.74 : 0.48))
                    .lineLimit(model.sourceExpanded ? 8 : 1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if canExpandSource {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(hoveringSource ? 0.85 : 0.38))
                        .rotationEffect(.degrees(model.sourceExpanded ? 180 : 0))
                        .padding(.top, 3)
                }
            }
            .padding(.horizontal, 15)
            .padding(.top, 11)
            .padding(.bottom, 8)
            .background(.white.opacity(hoveringSource && canExpandSource ? 0.045 : 0))
            .contentShape(Rectangle())

            if canExpandSource {
                Button {
                    withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.3, dampingFraction: 0.85)) {
                        engine?.toggleSourceExpanded()
                    }
                } label: {
                    stripContent
                }
                .buttonStyle(LookupPressButtonStyle(scale: 0.995))
                .alwaysHover { hoveringSource = $0 }
                .animation(.easeOut(duration: 0.14), value: hoveringSource)
                .help(model.sourceExpanded ? "Collapse original text" : "Expand original text")
            } else {
                stripContent
            }

            Rectangle().fill(.white.opacity(0.06)).frame(height: 0.5)
                .padding(.horizontal, 15)

            FadingScrollContainer(maxHeight: LookupView.maxBodyHeight) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(entry.translation)
                        .font(.system(size: 14.5, weight: .regular))
                        .lineSpacing(5)
                        .foregroundStyle(.white.opacity(0.95))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)

                    if isStreaming {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini).tint(Color(hex: 0x3DD6C0))
                            Text("Translating…")
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                    }
                }
                .padding(.horizontal, 15)
                .padding(.vertical, 12)
            }
        }
    }
}

// MARK: - Error Body

private struct ErrorBody: View {
    let message: String
    let settingsPage: Page?
    var engine: LookupEngine?
    @State private var hoveringAction = false

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Brand.coral)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Couldn't complete lookup")
                        .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.95))
                    Text(message)
                        .font(.system(size: 12))
                        .lineSpacing(2.5)
                        .foregroundStyle(.white.opacity(0.68))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 8) {
                if let page = settingsPage {
                    Button {
                        engine?.openSettingsPage(page)
                    } label: {
                        Text("Open \(page.title) Settings")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5.5)
                            .background(Capsule().fill(Brand.translate))
                            .overlay(Capsule().fill(.white.opacity(hoveringAction ? 0.14 : 0)))
                            .overlay(Capsule().strokeBorder(.white.opacity(hoveringAction ? 0.35 : 0.12), lineWidth: 0.6))
                    }
                    .buttonStyle(LookupPressButtonStyle())
                    .alwaysHover { hoveringAction = $0 }
                    .animation(.easeOut(duration: 0.14), value: hoveringAction)
                } else {
                    Button {
                        engine?.retry()
                    } label: {
                        Text("Try Again")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5.5)
                            .background(Capsule().fill(.white.opacity(hoveringAction ? 0.22 : 0.13)))
                            .overlay(Capsule().strokeBorder(.white.opacity(hoveringAction ? 0.34 : 0.18), lineWidth: 0.6))
                    }
                    .buttonStyle(LookupPressButtonStyle())
                    .alwaysHover { hoveringAction = $0 }
                    .animation(.easeOut(duration: 0.14), value: hoveringAction)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 14)
    }
}

// MARK: - Reusable Micro-Components

private struct PrimaryCopyButton: View {
    let copied: Bool
    let enabled: Bool
    let showReturnHint: Bool
    let help: String
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                Text(copied ? "Copied" : "Copy")
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                if !copied && showReturnHint {
                    Text("↩")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(hovering ? 0.72 : 0.45))
                        .padding(.leading, 1)
                }
            }
            .foregroundStyle(
                copied
                    ? Brand.mint
                    : .white.opacity(!enabled ? 0.35 : (hovering ? 1.0 : 0.90))
            )
            .padding(.horizontal, 10.5)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(
                    copied
                        ? Brand.mint.opacity(hovering ? 0.24 : 0.18)
                        : .white.opacity(!enabled ? 0.05 : (hovering ? 0.21 : 0.11))
                )
            )
            .overlay(
                Capsule().strokeBorder(
                    copied
                        ? Brand.mint.opacity(hovering ? 0.50 : 0.38)
                        : .white.opacity(!enabled ? 0.08 : (hovering ? 0.34 : 0.14)),
                    lineWidth: hovering && enabled ? 0.7 : 0.5
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(LookupPressButtonStyle())
        .disabled(!enabled)
        .alwaysHover(enabled: enabled) { hovering = $0 }
        .animation(.easeOut(duration: 0.14), value: hovering)
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.28, dampingFraction: 0.8), value: copied)
        .help(help)
    }
}

private struct HeaderIconButton: View {
    let symbol: String
    var tint: Color? = nil
    var rotation: Double = 0
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint ?? .white.opacity(hovering ? 0.96 : 0.50))
                .rotationEffect(.degrees(rotation))
                .frame(width: 24, height: 24)
                .background(
                    Circle().fill(
                        tint != nil
                            ? (tint!.opacity(hovering ? 0.26 : 0.15))
                            : .white.opacity(hovering ? 0.16 : 0)
                    )
                )
                .overlay(
                    Circle().strokeBorder(
                        tint != nil
                            ? tint!.opacity(hovering ? 0.45 : 0.22)
                            : .white.opacity(hovering ? 0.22 : 0),
                        lineWidth: 0.5
                    )
                )
                .contentShape(Circle())
        }
        .buttonStyle(LookupPressButtonStyle(scale: 0.92))
        .alwaysHover { hovering = $0 }
        .animation(.easeOut(duration: 0.14), value: hovering)
        .help(help)
    }
}

private struct FooterGhostButton: View {
    let symbol: String
    let label: String
    let active: Bool
    let activeTint: Color
    var disabled = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4.5) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .symbolEffect(.variableColor.iterative, isActive: active && symbol.contains("speaker"))
                    .contentTransition(.symbolEffect(.replace))
                Text(label)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
            }
            .foregroundStyle(
                active
                    ? activeTint
                    : .white.opacity(disabled ? 0.25 : (hovering ? 0.95 : 0.62))
            )
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4.5)
            .background(
                Capsule().fill(
                    active
                        ? activeTint.opacity(hovering ? 0.22 : 0.14)
                        : .white.opacity(hovering && !disabled ? 0.13 : 0)
                )
            )
            .overlay(
                Capsule().strokeBorder(
                    active
                        ? activeTint.opacity(hovering ? 0.42 : 0.25)
                        : .white.opacity(hovering && !disabled ? 0.20 : 0),
                    lineWidth: 0.5
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(LookupPressButtonStyle())
        .disabled(disabled)
        .alwaysHover(enabled: !disabled) { hovering = $0 }
        .animation(.easeOut(duration: 0.14), value: hovering)
        .animation(.easeOut(duration: 0.16), value: active)
    }
}

private struct PhoneticPill: View {
    let badge: String?
    let phonetic: String?
    let playing: Bool
    let loading: Bool
    let action: () -> Void
    @State private var hovering = false

    private static let teal = Color(hex: 0x3DD6C0)

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let badge {
                    Text(badge)
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(playing ? Self.teal : .white.opacity(hovering ? 0.72 : 0.5))
                }
                if let phonetic {
                    Text(phonetic)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(.white.opacity(playing || hovering ? 0.96 : 0.78))
                }
                if loading {
                    ProgressView().controlSize(.mini).tint(Self.teal)
                } else {
                    Image(systemName: playing ? "speaker.wave.2.fill" : "speaker.wave.2")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(playing ? Self.teal : .white.opacity(hovering ? 0.95 : 0.55))
                        .symbolEffect(.variableColor.iterative, isActive: playing)
                }
            }
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(
                    playing
                        ? Self.teal.opacity(hovering ? 0.22 : 0.15)
                        : .white.opacity(hovering ? 0.14 : 0.065)
                )
            )
            .overlay(
                Capsule().strokeBorder(
                    playing ? Self.teal.opacity(0.42) : .white.opacity(hovering ? 0.26 : 0.09),
                    lineWidth: hovering || playing ? 0.6 : 0.5
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(LookupPressButtonStyle())
        .alwaysHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .animation(.easeOut(duration: 0.18), value: playing)
        .help("Play Youdao pronunciation")
    }
}

private struct ContextSenseCard: View {
    let sense: LookupEntry.ContextSense
    let copied: Bool
    let action: () -> Void
    @State private var hovering = false

    private static let teal = Color(hex: 0x3DD6C0)

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(copied ? Brand.mint : Self.teal)
                        .frame(width: 5.5, height: 5.5)
                        .shadow(color: (copied ? Brand.mint : Self.teal).opacity(0.8), radius: 3)
                    Text(copied ? "COPIED" : "IN THIS CONTEXT")
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .tracking(0.6)
                        .foregroundStyle(copied ? Brand.mint : Self.teal)
                    Spacer(minLength: 4)
                    if hovering || copied {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(copied ? Brand.mint : Self.teal.opacity(0.9))
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                Text(sense.meaning)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.96))
                    .fixedSize(horizontal: false, vertical: true)
                if let note = sense.note, !note.isEmpty {
                    Text(note)
                        .font(.system(size: 11.5))
                        .lineSpacing(2.5)
                        .foregroundStyle(.white.opacity(0.70))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill((copied ? Brand.mint : Self.teal).opacity(hovering ? 0.17 : 0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder((copied ? Brand.mint : Self.teal).opacity(hovering ? 0.42 : 0.24), lineWidth: 0.6)
            )
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(LookupPressButtonStyle(scale: 0.985))
        .alwaysHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .animation(.easeOut(duration: 0.16), value: copied)
        .help("Click to copy contextual meaning")
    }
}

private struct CopyableRow<Content: View>: View {
    let id: String
    let copied: Bool
    var insetHorizontal: CGFloat = 6
    var insetVertical: CGFloat = 4
    let action: () -> Void
    @ViewBuilder var content: Content
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                content
                Spacer(minLength: 4)
                if hovering || copied {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(copied ? Brand.mint : .white.opacity(0.62))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .padding(.horizontal, insetHorizontal)
            .padding(.vertical, insetVertical)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(copied ? Brand.mint.opacity(0.12) : .white.opacity(hovering ? 0.095 : 0))
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(LookupPressButtonStyle(scale: 0.99))
        .alwaysHover { hovering = $0 }
        .animation(.easeOut(duration: 0.14), value: hovering)
        .animation(.easeOut(duration: 0.16), value: copied)
        .help("Click to copy")
    }
}

private struct FormChip: View {
    let label: String
    let word: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4.5) {
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(hovering ? 0.68 : 0.48))
                Text(word)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color(hex: hovering ? 0x8ECBFF : 0x6DB8FF))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(.white.opacity(hovering ? 0.14 : 0.055))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(.white.opacity(hovering ? 0.28 : 0.08), lineWidth: hovering ? 0.6 : 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(LookupPressButtonStyle())
        .alwaysHover { hovering = $0 }
        .animation(.easeOut(duration: 0.13), value: hovering)
        .help("Look up “\(word)”")
    }
}

private struct PhraseRow: View {
    let phrase: LookupEntry.Phrase
    let copied: Bool
    let onDrillDown: () -> Void
    let onCopy: () -> Void
    @State private var hoveringRow = false
    @State private var hoveringTerm = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button(action: onDrillDown) {
                Text(phrase.term)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color(hex: hoveringTerm ? 0x9AD2FF : 0x6DB8FF))
                    .underline(hoveringTerm, color: Color(hex: 0x9AD2FF).opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
            }
            .buttonStyle(LookupPressButtonStyle(scale: 0.98))
            .alwaysHover { hoveringTerm = $0 }
            .help("Look up “\(phrase.term)”")

            Button(action: onCopy) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(phrase.gloss)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(hoveringRow ? 0.90 : 0.76))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 2)
                    if hoveringRow || copied {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(copied ? Brand.mint : .white.opacity(0.62))
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(LookupPressButtonStyle(scale: 0.99))
            .alwaysHover { hoveringRow = $0 }
            .help("Copy “\(phrase.gloss)”")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3.5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(copied ? Brand.mint.opacity(0.12) : .white.opacity(hoveringRow || hoveringTerm ? 0.08 : 0))
        )
        .padding(.horizontal, -6)
        .animation(.easeOut(duration: 0.14), value: hoveringRow || hoveringTerm)
        .animation(.easeOut(duration: 0.16), value: copied)
    }
}

// MARK: - Scroll Container, Layouts, Effects & Drag Handle

/// Wraps content in a scroll view only past `maxHeight`, adding gentle edge fades
/// when the content overflows so the card always hugs shorter entries cleanly.
private struct FadingScrollContainer<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder var content: Content
    @State private var contentHeight: CGFloat = 0

    private var overflowing: Bool { contentHeight > maxHeight + 1 }

    var body: some View {
        ScrollView(.vertical, showsIndicators: overflowing) {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                    if abs(h - contentHeight) > 0.5 { contentHeight = h }
                }
        }
        .frame(height: contentHeight > 0 ? min(contentHeight, maxHeight) : nil)
        .scrollBounceBehavior(.basedOnSize)
        .mask {
            if overflowing {
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.25), location: 0),
                        .init(color: .black, location: 0.045),
                        .init(color: .black, location: 0.94),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                Rectangle().fill(.black)
            }
        }
    }
}

/// Edge-anchored animated card container matching `HUDView`'s `CapsuleLayout`:
/// smoothly interpolates width and height while welding the top (or bottom) edge.
private struct LookupCardLayout: Layout {
    var size: CGSize
    var anchorTop: Bool

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(size.width, size.height) }
        set { size = CGSize(width: newValue.first, height: newValue.second) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let first = subviews.first else { return .zero }
        return size == .zero ? first.sizeThatFits(.unspecified) : size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let point = CGPoint(x: bounds.midX, y: anchorTop ? bounds.minY : bounds.maxY)
        let anchor: UnitPoint = anchorTop ? .top : .bottom
        for subview in subviews {
            subview.place(at: point, anchor: anchor, proposal: .unspecified)
        }
    }
}

/// Wrapping horizontal chip layout for compact word forms and phonetic pills.
private struct FlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for sub in subviews {
            let s = sub.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > maxW {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            usedWidth = max(usedWidth, x + s.width)
            rowHeight = max(rowHeight, s.height)
            x += s.width + horizontalSpacing
        }
        return CGSize(width: min(maxW, usedWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for sub in subviews {
            let s = sub.sizeThatFits(.unspecified)
            if x > bounds.minX && x + s.width > bounds.maxX + 0.5 {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            sub.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(s))
            rowHeight = max(rowHeight, s.height)
            x += s.width + horizontalSpacing
        }
    }
}

private struct LookupTransition: Transition {
    var anchorBelow: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        let scale: CGFloat = phase.isIdentity ? 1 : (phase == .willAppear ? 0.92 : 0.95)
        let offsetY: CGFloat = phase == .willAppear ? (anchorBelow ? -8 : 8) : 0
        let blur: CGFloat = phase.isIdentity ? 0 : (phase == .willAppear ? 8 : 6)
        content
            .scaleEffect(scale, anchor: anchorBelow ? .top : .bottom)
            .offset(y: offsetY)
            .blur(radius: blur)
            .opacity(phase.isIdentity ? 1 : 0)
    }
}

private struct LookupAura: View {
    let color: Color
    let strength: Double

    var body: some View {
        EllipticalGradient(stops: [
            .init(color: color.opacity(strength), location: 0),
            .init(color: color.opacity(strength * 0.45), location: 0.42),
            .init(color: color.opacity(0), location: 1),
        ])
    }
}

private struct LookupShimmerText: View {
    let text: String
    let snapshot: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let label = Text(text).font(.system(size: 12.5, weight: .semibold, design: .rounded))
        if reduceMotion || snapshot {
            label.foregroundStyle(.white.opacity(0.75)).fixedSize()
        } else {
            label
                .foregroundStyle(.white.opacity(0.48))
                .overlay {
                    TimelineView(.animation) { ctx in
                        let t = ctx.date.timeIntervalSinceReferenceDate
                        let phase = (t.truncatingRemainder(dividingBy: 1.6)) / 1.6
                        GeometryReader { geo in
                            LinearGradient(colors: [.clear, .white, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: geo.size.width * 0.55)
                                .offset(x: -geo.size.width * 0.55 + phase * geo.size.width * 1.9)
                        }
                    }
                    .mask(label)
                }
                .fixedSize()
        }
    }
}

private struct SkeletonBar: View {
    let widthFraction: CGFloat
    let snapshot: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            if reduceMotion || snapshot {
                Capsule()
                    .fill(.white.opacity(0.085))
                    .frame(width: geo.size.width * widthFraction, height: 8)
            } else {
                TimelineView(.animation) { ctx in
                    let t = ctx.date.timeIntervalSinceReferenceDate
                    let pulse = 0.065 + 0.045 * (0.5 + 0.5 * sin(t * 2.6 + Double(widthFraction * 4)))
                    Capsule()
                        .fill(.white.opacity(pulse))
                        .frame(width: geo.size.width * widthFraction, height: 8)
                }
            }
        }
        .frame(height: 8)
    }
}

/// AppKit screen-space drag surface for silky, zero-jitter window dragging that
/// automatically pins the lookup popup as soon as the user moves it.
private struct WindowDragArea: NSViewRepresentable {
    let onDragDelta: (NSPoint, CGFloat, CGFloat) -> Void

    func makeNSView(context: Context) -> DragNSView {
        let view = DragNSView()
        view.onDragDelta = onDragDelta
        return view
    }

    func updateNSView(_ nsView: DragNSView, context: Context) {
        nsView.onDragDelta = onDragDelta
    }

    final class DragNSView: NSView {
        var onDragDelta: ((NSPoint, CGFloat, CGFloat) -> Void)?
        private var startMouse: NSPoint = .zero
        private var startOrigin: NSPoint = .zero

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            startMouse = NSEvent.mouseLocation
            startOrigin = window.frame.origin
        }

        override func mouseDragged(with event: NSEvent) {
            let now = NSEvent.mouseLocation
            onDragDelta?(startOrigin, now.x - startMouse.x, now.y - startMouse.y)
        }
    }
}

// MARK: - Non-Activating Hover Tracking & Press Feedback

/// Reference-counted cursor manager so moving smoothly between adjacent hover
/// controls never flickers, and dismissing the panel never strands a pointing hand.
@MainActor
final class HoverCursorManager {
    static let shared = HoverCursorManager()
    private var activeCount = 0

    func enter() {
        activeCount += 1
        if activeCount == 1 {
            NSCursor.pointingHand.set()
        }
    }

    func exit() {
        guard activeCount > 0 else { return }
        activeCount -= 1
        if activeCount == 0 {
            NSCursor.arrow.set()
        }
    }

    func resetAll() {
        guard activeCount > 0 else { return }
        activeCount = 0
        NSCursor.arrow.set()
    }
}

private struct LookupPressButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.96

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.8), value: configuration.isPressed)
    }
}

private extension View {
    /// Reliable hover tracking backed by AppKit `.activeAlways` tracking areas so
    /// controls inside the non-activating `LookupPanel` highlight and show a
    /// pointing hand even while another application is active in front.
    func alwaysHover(enabled: Bool = true, pointingCursor: Bool = true, perform onChange: @escaping (Bool) -> Void) -> some View {
        background(AlwaysHoverTrackView(enabled: enabled, pointingCursor: pointingCursor, onChange: onChange))
    }
}

private struct AlwaysHoverTrackView: NSViewRepresentable {
    let enabled: Bool
    let pointingCursor: Bool
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingNSView {
        let view = TrackingNSView()
        view.configure(enabled: enabled, pointingCursor: pointingCursor, onChange: onChange)
        return view
    }

    func updateNSView(_ nsView: TrackingNSView, context: Context) {
        nsView.configure(enabled: enabled, pointingCursor: pointingCursor, onChange: onChange)
    }

    final class TrackingNSView: NSView {
        private var enabled = true
        private var pointingCursor = true
        private var onChange: ((Bool) -> Void)?
        private var trackingArea: NSTrackingArea?
        private var isInside = false
        private var holdingCursor = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func configure(enabled: Bool, pointingCursor: Bool, onChange: @escaping (Bool) -> Void) {
            self.enabled = enabled
            self.pointingCursor = pointingCursor
            self.onChange = onChange
            if !enabled && isInside {
                setInside(false)
            }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
            syncInitialPointerState()
        }

        override func mouseEntered(with event: NSEvent) {
            guard enabled else { return }
            setInside(true)
        }

        override func mouseExited(with event: NSEvent) {
            setInside(false)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                setInside(false)
            }
        }

        private func syncInitialPointerState() {
            guard enabled, let window, window.isVisible else {
                if isInside { setInside(false) }
                return
            }
            let pt = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            let nowInside = !visibleRect.isEmpty && visibleRect.contains(pt)
            if nowInside != isInside {
                setInside(nowInside)
            }
        }

        private func setInside(_ inside: Bool) {
            guard inside != isInside else { return }
            isInside = inside
            if inside && pointingCursor {
                if !holdingCursor {
                    holdingCursor = true
                    HoverCursorManager.shared.enter()
                }
            } else if holdingCursor {
                holdingCursor = false
                HoverCursorManager.shared.exit()
            }
            let callback = onChange
            DispatchQueue.main.async {
                callback?(inside)
            }
        }
    }
}
