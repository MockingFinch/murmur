import AppKit
import Carbon.HIToolbox
import Foundation
import MurmurCore

/// Owns the Quick Lookup (⌃⌘E) workflow independently from `DictationEngine`:
/// selection & context capture, in-memory LRU caching, streaming LLM queries,
/// drill-down history, quick copy, and coordinated Escape/Return hotkeys.
@MainActor
final class LookupEngine {
    static let shared = LookupEngine()

    let model = LookupModel()
    var openSettings: ((Page) -> Void)?
    /// Hooked by `LookupController` to position, show, morph, and hide the panel.
    var onPresent: ((LookupAnchor, _ focusInput: Bool) -> Void)?
    var onDismiss: (() -> Void)?
    var onFocusInput: ((Bool) -> Void)?

    private let settings = AppSettings.shared
    private var work: Task<Void, Never>?
    private var copyFlashReset: Task<Void, Never>?
    private var autoDismissTask: Task<Void, Never>?
    private var returnCopyEnableTask: Task<Void, Never>?
    private var suppressReturnCopyUntil = Date.distantPast
    private var requestID = 0
    private var lastPress = Date.distantPast
    /// When `DictationEngine` is listening, it owns global `Esc`.
    private var dictationYielded = false

    // In-memory LRU cache (never persisted to disk; cleared on quit).
    private struct CacheKey: Hashable {
        let query: String
        let direction: LookupDirection?
        let context: String?
        let model: String
        let promptHash: Int
    }
    private var cache: [CacheKey: LookupEntry] = [:]
    private var cacheOrder: [CacheKey] = []
    private let maxCacheEntries = 60

    // MARK: Entry points

    /// Triggered by ⌃⌘E anywhere on macOS.
    func pressShortcut() {
        let now = Date()
        guard now.timeIntervalSince(lastPress) > 0.2 else { return }
        lastPress = now

        Task { @MainActor [weak self] in
            await self?.handleShortcut()
        }
    }

    /// Triggered from the menu bar or Settings "Try Quick Lookup" button.
    func openScratchpad(initialText: String = "", anchor: LookupAnchor? = nil) {
        cancelAutoDismiss()
        work?.cancel()
        work = nil
        PronunciationPlayer.shared.stop()

        let resolvedAnchor = anchor ?? .point(NSEvent.mouseLocation)
        model.history.removeAll()
        model.forcedDirection = nil
        model.surroundingContext = nil
        model.sourceExpanded = false
        model.copiedID = nil
        model.scratchpadText = initialText
        model.phase = .scratchpad
        model.transitionToken += 1
        model.focusScratchpadToken += 1
        present(at: resolvedAnchor, focusInput: true)
    }

    /// Runs a sample lookup directly (e.g. from Settings preview button).
    func previewLookup(_ text: String, context: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let anchor = LookupAnchor.point(NSEvent.mouseLocation)
        model.history.removeAll()
        model.forcedDirection = nil
        model.surroundingContext = context
        model.sourceExpanded = false
        model.copiedID = nil
        startLookup(query: trimmed, context: context, forcedDirection: nil, anchor: anchor)
    }

    private func handleShortcut() async {
        // Check model readiness first, so even an empty selection gets a clear path.
        let selection = await TextBridge.readLookupSelection(includeContext: settings.lookupUseContext)

        guard let selection else {
            // No text selected: open (or toggle closed) the quick-type scratchpad near the cursor.
            if model.isVisible, !model.pinned, model.phase.isScratchpad {
                dismiss()
                return
            }
            if !settings.polishReady {
                showSetupError(query: "", anchor: .point(NSEvent.mouseLocation))
                return
            }
            openScratchpad(initialText: "", anchor: .point(NSEvent.mouseLocation))
            return
        }

        let query = Self.normalizeQuery(selection.text)
        guard !query.isEmpty else {
            openScratchpad(initialText: "", anchor: .point(selection.mouseLocation))
            return
        }

        let anchor: LookupAnchor = selection.bounds.map { .rect($0) } ?? .point(selection.mouseLocation)

        // Pressing ⌃⌘E again on the exact same already-loaded selection toggles the unpinned card closed.
        if model.isVisible, !model.pinned, model.phase.isReady,
           model.phase.query == query, model.history.isEmpty {
            dismiss()
            return
        }

        if !settings.polishReady {
            showSetupError(query: query, anchor: anchor)
            return
        }

        model.history.removeAll()
        model.forcedDirection = nil
        model.surroundingContext = selection.surroundingContext
        model.sourceExpanded = false
        model.copiedID = nil
        startLookup(query: query, context: selection.surroundingContext, forcedDirection: nil, anchor: anchor)
    }

    // MARK: Scratchpad & inline editing

    /// Switches an open lookup card into inline quick-type edit mode, keeping its anchor.
    func enterEditMode() {
        cancelAutoDismiss()
        work?.cancel()
        work = nil
        PronunciationPlayer.shared.stop()

        if let currentQuery = model.phase.query, let currentEntry = model.phase.entry {
            model.history.append(.init(
                query: currentQuery,
                entry: currentEntry,
                surroundingContext: model.surroundingContext,
                forcedDirection: model.forcedDirection
            ))
            model.scratchpadText = currentQuery
        }
        model.copiedID = nil
        model.phase = .scratchpad
        model.focusScratchpadToken += 1
        onFocusInput?(true)
        syncGlobalKeys()
    }

    func submitScratchpad() {
        let query = Self.normalizeQuery(model.scratchpadText)
        guard !query.isEmpty else { return }
        // Guard against a fast cache hit registering Return quick-copy during the same Enter press.
        suppressReturnCopyUntil = Date().addingTimeInterval(0.25)
        if !settings.polishReady {
            showSetupError(query: query, anchor: nil)
            onFocusInput?(false)
            return
        }
        model.forcedDirection = nil
        model.surroundingContext = nil
        model.sourceExpanded = false
        model.copiedID = nil
        // Transition out of `.scratchpad` BEFORE releasing key focus so `windowDidResignKey`
        // never mistakes a scratchpad submit for clicking away.
        startLookup(query: query, context: nil, forcedDirection: nil, anchor: nil)
        onFocusInput?(false)
    }

    // MARK: In-card interactions

    /// Drills down into a word form or collocation phrase right inside the card.
    func drillDown(to term: String) {
        let cleaned = Self.normalizeQuery(term)
        guard !cleaned.isEmpty, cleaned != model.phase.query else { return }
        cancelAutoDismiss()
        if let currentQuery = model.phase.query, let currentEntry = model.phase.entry {
            model.history.append(.init(
                query: currentQuery,
                entry: currentEntry,
                surroundingContext: model.surroundingContext,
                forcedDirection: model.forcedDirection
            ))
        }
        model.forcedDirection = nil
        model.surroundingContext = nil
        model.sourceExpanded = false
        model.copiedID = nil
        startLookup(query: cleaned, context: nil, forcedDirection: nil, anchor: nil)
    }

    /// Returns to the previous entry in the drill-down stack (0 ms, no API call).
    func goBack() {
        guard let prev = model.history.popLast() else { return }
        cancelAutoDismiss()
        work?.cancel()
        work = nil
        PronunciationPlayer.shared.stop()
        model.surroundingContext = prev.surroundingContext
        model.forcedDirection = prev.forcedDirection
        model.sourceExpanded = false
        model.copiedID = nil
        model.phase = .ready(query: prev.query, entry: prev.entry)
        model.transitionToken += 1
        onFocusInput?(false)
        syncGlobalKeys()
    }

    /// Flips translation direction (ZH → EN ⇄ EN → ZH) and re-queries.
    func flipDirection() {
        guard let query = model.phase.query, !query.isEmpty else { return }
        cancelAutoDismiss()
        let nextDir = model.activeDirection.flipped
        model.forcedDirection = nextDir
        model.copiedID = nil
        startLookup(query: query, context: model.surroundingContext, forcedDirection: nextDir, anchor: nil)
    }

    /// Retries a failed lookup.
    func retry() {
        guard let query = model.phase.query, !query.isEmpty else { return }
        startLookup(query: query, context: model.surroundingContext, forcedDirection: model.forcedDirection,
                    anchor: nil, bypassCache: true)
    }

    func togglePin() {
        cancelAutoDismiss()
        model.pinned.toggle()
        syncGlobalKeys()
    }

    func pinFromDrag() {
        cancelAutoDismiss()
        guard !model.pinned else { return }
        model.pinned = true
        syncGlobalKeys()
    }

    func toggleSourceExpanded() {
        cancelAutoDismiss()
        model.sourceExpanded.toggle()
    }

    // MARK: Copy actions

    /// Copies the clean primary translation/gloss. When unpinned, flashes a crisp
    /// mint confirmation and auto-dismisses so the user can paste immediately.
    func copyPrimary() {
        guard let text = model.primaryCopyText else { return }
        Clipboard.put(text)
        Cue.play(.copy)
        flashCopied("primary")

        if !model.pinned {
            cancelAutoDismiss()
            autoDismissTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 390_000_000)
                guard !Task.isCancelled, let self, !self.model.pinned else { return }
                self.dismiss()
            }
        }
    }

    /// Copies the full formatted dictionary entry (stays open).
    func copyFullEntry() {
        guard let entry = model.phase.entry else { return }
        let text = entry.formattedFullText
        guard !text.isEmpty else { return }
        cancelAutoDismiss()
        Clipboard.put(text)
        Cue.play(.copy)
        flashCopied("full")
    }

    /// Copies a specific inline definition, gloss, or phrase (stays open).
    func copyInline(_ text: String, id: String) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        cancelAutoDismiss()
        Clipboard.put(cleaned)
        Cue.play(.copy)
        flashCopied(id)
    }

    // MARK: Pronunciation

    func speak(_ text: String, accent: PronunciationPlayer.Accent, id: String) {
        cancelAutoDismiss()
        PronunciationPlayer.shared.play(text: text, accent: accent, id: id)
    }

    // MARK: Settings bridge

    func openSettingsPage(_ page: Page) {
        dismiss()
        openSettings?(page)
    }

    // MARK: Dismissal & Dictation coordination

    func dismiss() {
        cancelAutoDismiss()
        copyFlashReset?.cancel()
        copyFlashReset = nil
        returnCopyEnableTask?.cancel()
        returnCopyEnableTask = nil
        work?.cancel()
        work = nil
        PronunciationPlayer.shared.stop()
        model.isVisible = false
        model.pinned = false
        model.copiedID = nil
        model.sourceExpanded = false
        model.history.removeAll()
        onDismiss?()
        syncGlobalKeys()
    }

    /// Handles Escape pressed inside the scratchpad TextField.
    func handleScratchpadEscape() {
        if !model.history.isEmpty {
            goBack()
        } else {
            dismiss()
        }
    }

    /// Called by `AppDelegate` when `DictationEngine` enters or leaves `.listening`
    /// so `DictationEngine` always has exclusive priority over global `Esc`.
    func setDictationListening(_ listening: Bool) {
        dictationYielded = listening
        syncGlobalKeys()
    }

    // MARK: Core streaming query

    private func startLookup(
        query: String,
        context: String?,
        forcedDirection: LookupDirection?,
        anchor: LookupAnchor?,
        bypassCache: Bool = false
    ) {
        cancelAutoDismiss()
        work?.cancel()
        work = nil
        PronunciationPlayer.shared.stop()

        requestID += 1
        let id = requestID
        let modelID = settings.openRouterModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let instructions = settings.lookupPrompt
        let key = CacheKey(
            query: query,
            direction: forcedDirection,
            context: context,
            model: modelID,
            promptHash: instructions.hashValue
        )

        if !bypassCache, let cached = cache[key] {
            touchCache(key)
            model.phase = .ready(query: query, entry: cached)
            model.transitionToken += 1
            if let anchor {
                present(at: anchor, focusInput: false)
            } else {
                syncGlobalKeys()
            }
            return
        }

        let optimistic = forcedDirection ?? LookupDirection.optimisticGuess(for: query)
        model.phase = .loading(query: query, direction: optimistic, thinking: false, retry: 0)
        model.transitionToken += 1
        if let anchor {
            present(at: anchor, focusInput: false)
        } else {
            syncGlobalKeys()
        }

        let client = settings.openRouterClient(timeout: min(settings.polishTimeout, 60), attempts: 3)
        let info = settings.modelInfo

        work = Task { [weak self] in
            guard let self else { return }
            do {
                let output = try await client.lookup(
                    model: modelID,
                    info: info,
                    instructions: instructions,
                    input: query,
                    context: context,
                    forcedDirection: forcedDirection
                ) { progress in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            LookupEngine.shared.apply(progress, id: id, query: query, fallbackDirection: optimistic)
                        }
                    }
                }
                guard !Task.isCancelled, self.requestID == id else { return }
                let parsed = LookupStreamParser.parse(
                    output.text,
                    query: query,
                    fallbackDirection: optimistic,
                    isFinal: true
                )
                if let entry = parsed, entry.hasDisplayableContent {
                    self.storeCache(entry, for: key)
                    self.model.phase = .ready(query: query, entry: entry)
                    self.syncGlobalKeys()
                } else {
                    let fallback = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !fallback.isEmpty {
                        let entry = LookupEntry(mode: .sentence, direction: optimistic, translation: fallback)
                        self.storeCache(entry, for: key)
                        self.model.phase = .ready(query: query, entry: entry)
                        self.syncGlobalKeys()
                    } else {
                        Cue.play(.problem)
                        self.model.phase = .error(query: query, message: "The model returned an empty response.", settingsPage: nil)
                        self.syncGlobalKeys()
                    }
                }
            } catch {
                guard !Task.isCancelled, self.requestID == id else { return }
                let failure = error as? PolishFailure
                if failure?.kind == .cancelled { return }
                let page: Page? = (failure?.kind == .auth || failure?.kind == .credits || failure?.kind == .model) ? .polish : nil
                Cue.play(.problem)
                self.model.phase = .error(
                    query: query,
                    message: failure?.message ?? error.localizedDescription,
                    settingsPage: page
                )
                self.syncGlobalKeys()
            }
        }
    }

    private func apply(_ progress: PolishProgress, id: Int, query: String, fallbackDirection: LookupDirection) {
        guard requestID == id else { return }
        switch progress {
        case .attempt:
            break
        case .thinking:
            if case .loading(let q, let dir, false, let retry) = model.phase {
                model.phase = .loading(query: q, direction: dir, thinking: true, retry: retry)
            }
        case .retrying(let next, _):
            model.phase = .loading(query: query, direction: fallbackDirection, thinking: false, retry: next)
        case .text(let raw):
            if let partial = LookupStreamParser.parse(raw, query: query, fallbackDirection: fallbackDirection, isFinal: false),
               partial.hasDisplayableContent {
                model.phase = .streaming(query: query, entry: partial)
            }
        }
    }

    private func showSetupError(query: String, anchor: LookupAnchor?) {
        Cue.play(.problem)
        model.phase = .error(
            query: query,
            message: "Connect a model API in Polish settings to use Quick Lookup.",
            settingsPage: .polish
        )
        model.transitionToken += 1
        if let anchor {
            present(at: anchor, focusInput: false)
        } else {
            syncGlobalKeys()
        }
    }

    // MARK: Helpers

    private func present(at anchor: LookupAnchor, focusInput: Bool) {
        model.isVisible = true
        onPresent?(anchor, focusInput)
        syncGlobalKeys()
    }

    private func flashCopied(_ id: String) {
        copyFlashReset?.cancel()
        model.copiedID = id
        copyFlashReset = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            if self?.model.copiedID == id { self?.model.copiedID = nil }
        }
    }

    private func cancelAutoDismiss() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
    }

    /// Registers global Carbon hotkeys for Escape (dismiss) and Return (quick copy)
    /// strictly while the lookup popup is visible, unpinned, non-editing, and not
    /// competing with an active dictation session. Swallowing these keys prevents
    /// pressing Return from overwriting the selected text in the frontmost app.
    func syncGlobalKeys() {
        let shouldCaptureEscape = model.isVisible && !model.pinned && !model.phase.isScratchpad && !dictationYielded
        let shouldCaptureReturn = shouldCaptureEscape && model.canQuickCopy
        let remainingDelay = suppressReturnCopyUntil.timeIntervalSinceNow

        returnCopyEnableTask?.cancel()
        returnCopyEnableTask = nil

        if shouldCaptureEscape {
            if !Hotkeys.shared.isRegistered(.lookupEscape) {
                Hotkeys.shared.register(.lookupEscape, Shortcut(keyCode: UInt32(kVK_Escape), modifiers: 0)) { [weak self] in
                    self?.dismiss()
                }
            }
        } else {
            Hotkeys.shared.unregister(.lookupEscape)
        }

        if shouldCaptureReturn {
            if remainingDelay > 0 {
                Hotkeys.shared.unregister(.lookupCopy)
                returnCopyEnableTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64((remainingDelay + 0.02) * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    self?.syncGlobalKeys()
                }
            } else if !Hotkeys.shared.isRegistered(.lookupCopy) {
                Hotkeys.shared.register(.lookupCopy, Shortcut(keyCode: UInt32(kVK_Return), modifiers: 0)) { [weak self] in
                    self?.copyPrimary()
                }
            }
        } else {
            Hotkeys.shared.unregister(.lookupCopy)
        }
    }

    private func storeCache(_ entry: LookupEntry, for key: CacheKey) {
        cache[key] = entry
        touchCache(key)
        while cacheOrder.count > maxCacheEntries {
            let oldest = cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }

    private func touchCache(_ key: CacheKey) {
        if let idx = cacheOrder.firstIndex(of: key) { cacheOrder.remove(at: idx) }
        cacheOrder.append(key)
    }

    private static func normalizeQuery(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
