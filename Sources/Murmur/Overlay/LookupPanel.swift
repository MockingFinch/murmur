import AppKit
import MurmurCore
import SwiftUI

/// Where the Quick Lookup popup should anchor on screen (AppKit bottom-left coordinates).
enum LookupAnchor {
    /// Exact screen rect of the highlighted text (from Accessibility).
    case rect(NSRect)
    /// Fallback mouse pointer location when Accessibility bounds aren't exposed.
    case point(NSPoint)
}

/// Lifecycle events emitted by the header bar drag surface in screen coordinates.
enum LookupDragEvent {
    case began
    case changed(dx: CGFloat, dy: CGFloat)
    case ended
}

/// Interactive floating panel for Quick Lookup (⌃⌘E).
/// Non-activating by default so the frontmost app never loses focus or its text
/// selection; temporarily allows key focus only while typing in scratchpad mode.
final class LookupPanel: NSPanel {
    var allowsKeyFocus = false

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 180),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }

    /// `LookupController` already clamps the visible glass card inside `screen.visibleFrame`;
    /// allow the invisible transparent shadow padding to extend past the menu bar/Dock edge
    /// without AppKit silently nudging the panel on show.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Manages `LookupPanel` placement, edge-locked growth, drag-to-pin, and
/// outside-click dismissal.
@MainActor
final class LookupController: NSObject, NSWindowDelegate {
    private let panel = LookupPanel()
    private let engine: LookupEngine
    private let model: LookupModel

    private var globalMouseMonitor: Any?
    private var localMonitor: Any?
    private var hideTask: Task<Void, Never>?
    private var shrinkTask: Task<Void, Never>?
    /// Guards against programmatic `resignKey()` calls (such as submitting from
    /// scratchpad into a lookup) accidentally triggering outside-click dismissal.
    private var suppressingResignDismiss = false

    /// Generous transparent pad around the visible glass card so `SoftShadow`
    /// never clips against the window edge.
    static let shadowPad = EdgeInsets(top: 22, leading: 26, bottom: 34, trailing: 26)
    private static let anchorGap: CGFloat = 10
    private static let screenMargin: CGFloat = 14
    private static let dragMargin: CGFloat = 4

    /// Anchor geometry maintained across streaming height changes so the edge
    /// touching the selected text never jumps.
    private var anchorLeftX: CGFloat = 0
    private var anchorEdgeY: CGFloat = 0 // card top Y if anchorBelow; card bottom Y if !anchorBelow
    private var anchorScreenFrame: NSRect = .zero
    private var currentCardSize = CGSize(width: LookupView.compactWidth, height: 84)
    private var userDragged = false
    private var isDragging = false
    private var dragStartCardTopLeft: CGPoint = .zero
    /// True while opening a previously hidden panel until SwiftUI reports its
    /// first live measured card size for the new session (applied immediately, never deferred).
    private var awaitingInitialMeasure = false
    private var isPreMeasuring = false

    init(engine: LookupEngine) {
        self.engine = engine
        self.model = engine.model
        super.init()

        panel.delegate = self

        let root = LookupHostView(
            model: model,
            engine: engine,
            onCardSizeChange: { [weak self] size in self?.handleCardSizeChange(size) },
            onDrag: { [weak self] event in self?.handleDrag(event) }
        )
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        host.frame = panel.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 420, height: 180)
        panel.contentView = host

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        engine.onPresent = { [weak self] anchor, focusInput in
            self?.present(at: anchor, focusInput: focusInput)
        }
        engine.onDismiss = { [weak self] in
            self?.dismiss()
        }
        engine.onFocusInput = { [weak self] focus in
            self?.setKeyFocus(focus)
        }
    }

    // MARK: Presentation

    private func present(at anchor: LookupAnchor, focusInput: Bool) {
        hideTask?.cancel()
        hideTask = nil
        shrinkTask?.cancel()
        shrinkTask = nil

        let wasVisible = panel.isVisible
        let keepCustomPosition = wasVisible && model.pinned && userDragged

        if !keepCustomPosition {
            userDragged = false
            if !wasVisible {
                // Never carry a stale card size from an earlier session (e.g. a tall
                // dictionary card) into a fresh open, or the 380 ms trim would jump.
                currentCardSize = expectedInitialSize()
                // Pre-measure SwiftUI's exact size before ordering the panel front so
                // it lands on frame 0 with zero post-appearance shift.
                if let host = panel.contentView {
                    isPreMeasuring = true
                    host.layoutSubtreeIfNeeded()
                    let fit = host.fittingSize
                    isPreMeasuring = false
                    let pad = Self.shadowPad
                    let measuredW = fit.width - pad.leading - pad.trailing
                    let measuredH = fit.height - pad.top - pad.bottom
                    if measuredW > 100, measuredH > 40 {
                        currentCardSize = CGSize(width: ceil(measuredW), height: ceil(measuredH))
                    }
                }
            }
            computeAnchor(from: anchor, cardWidth: currentCardSize.width)
            let targetFrame = frameFor(cardSize: currentCardSize)
            if wasVisible {
                awaitingInitialMeasure = false
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.22
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().setFrame(targetFrame, display: true)
                }
            } else {
                awaitingInitialMeasure = true
                panel.setFrame(targetFrame, display: false)
            }
        }

        setKeyFocus(focusInput)
        if !focusInput {
            panel.orderFrontRegardless()
        }
        installMonitors()
    }

    private func dismiss() {
        removeMonitors()
        model.hover.reset()
        awaitingInitialMeasure = false
        isDragging = false
        shrinkTask?.cancel()
        shrinkTask = nil
        suppressingResignDismiss = true
        panel.allowsKeyFocus = false
        if panel.isKeyWindow { panel.resignKey() }
        suppressingResignDismiss = false

        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled, let self, !self.model.isVisible else { return }
            self.panel.orderOut(nil)
            self.userDragged = false
        }
    }

    private func setKeyFocus(_ focus: Bool) {
        panel.allowsKeyFocus = focus
        if focus {
            panel.makeKeyAndOrderFront(nil)
        } else if panel.isKeyWindow {
            suppressingResignDismiss = true
            panel.resignKey()
            suppressingResignDismiss = false
        }
    }

    // MARK: Anchor & Edge-Locked Growth

    private func expectedInitialSize() -> CGSize {
        switch model.phase {
        case .scratchpad:
            return CGSize(width: LookupView.compactWidth, height: 82)
        case .loading:
            return CGSize(width: LookupView.compactWidth, height: 126)
        case .streaming(_, let e), .ready(_, let e):
            return CGSize(
                width: e.mode == .sentence ? LookupView.sentenceWidth : LookupView.compactWidth,
                height: e.mode == .sentence ? 170 : 260
            )
        case .error:
            return CGSize(width: LookupView.compactWidth, height: 140)
        }
    }

    private func computeAnchor(from anchor: LookupAnchor, cardWidth: CGFloat) {
        let targetRect: NSRect
        let idealLeft: CGFloat
        let gapBelow: CGFloat
        let gapAbove: CGFloat

        switch anchor {
        case .rect(let r):
            targetRect = r
            // Align the card's left edge with the start of the selected text.
            idealLeft = r.minX
            gapBelow = Self.anchorGap
            gapAbove = Self.anchorGap
        case .point(let p):
            targetRect = NSRect(x: p.x, y: p.y, width: 1, height: 1)
            // Place the card's top-left corner to the bottom-right of the pointer,
            // like a native macOS context menu.
            idealLeft = p.x + 8
            gapBelow = 10
            gapAbove = 12
        }

        let center = NSPoint(x: targetRect.midX, y: targetRect.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(center) }
            ?? NSScreen.screens.first { !$0.frame.intersection(targetRect).isEmpty }
            ?? TextBridge.focusedWindowScreen()
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visible = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900))
            .insetBy(dx: Self.screenMargin, dy: Self.screenMargin)
        anchorScreenFrame = visible

        let spaceBelow = targetRect.minY - visible.minY
        let spaceAbove = visible.maxY - targetRect.maxY
        let openBelow = spaceBelow >= 280 || spaceBelow >= spaceAbove
        model.anchorBelow = openBelow

        anchorLeftX = max(visible.minX, min(idealLeft, visible.maxX - cardWidth))

        if openBelow {
            anchorEdgeY = min(visible.maxY, max(visible.minY + 120, targetRect.minY - gapBelow))
        } else {
            anchorEdgeY = max(visible.minY, min(visible.maxY - 120, targetRect.maxY + gapAbove))
        }
    }

    private func frameFor(cardSize: CGSize) -> NSRect {
        let pad = Self.shadowPad
        let panelW = cardSize.width + pad.leading + pad.trailing
        let panelH = cardSize.height + pad.top + pad.bottom

        let cardOrigin = LookupPlacement.clampAnchoredCardOrigin(
            cardLeft: anchorLeftX,
            anchorEdgeY: anchorEdgeY,
            anchorBelow: model.anchorBelow,
            cardSize: cardSize,
            visibleBounds: anchorScreenFrame
        )
        let panelX = cardOrigin.x - pad.leading
        let panelY = cardOrigin.y - pad.bottom
        return NSRect(x: round(panelX), y: round(panelY), width: ceil(panelW), height: ceil(panelH))
    }

    /// Updates `panel.frame` while preserving the anchor edge so SwiftUI can spring
    /// the glass card smoothly without clipping: expands immediately when growing,
    /// and trims cleanly after the spring settles when shrinking.
    private func handleCardSizeChange(_ size: CGSize) {
        guard size.width > 40, size.height > 30 else { return }
        let old = currentCardSize
        currentCardSize = size
        guard !isPreMeasuring, model.isVisible else { return }

        let target = frameFor(cardSize: size)

        if awaitingInitialMeasure {
            awaitingInitialMeasure = false
            shrinkTask?.cancel()
            shrinkTask = nil
            if abs(panel.frame.width - target.width) > 0.5 || abs(panel.frame.height - target.height) > 0.5
                || abs(panel.frame.minX - target.minX) > 0.5 || abs(panel.frame.minY - target.minY) > 0.5 {
                panel.setFrame(target, display: true)
            }
            return
        }

        let growing = size.width > old.width + 0.5 || size.height > old.height + 0.5

        if growing {
            shrinkTask?.cancel()
            shrinkTask = nil
            // Weld the top-left (when below) or bottom-left (when above) corner while
            // expanding so SwiftUI's spring never clips and later trimming moves 0 px.
            let anchored: NSRect
            if model.anchorBelow {
                let topY = target.maxY
                let h = max(panel.frame.height, target.height)
                anchored = NSRect(x: target.minX, y: topY - h, width: max(panel.frame.width, target.width), height: h)
            } else {
                anchored = NSRect(x: target.minX, y: target.minY, width: max(panel.frame.width, target.width), height: max(panel.frame.height, target.height))
            }
            panel.setFrame(anchored, display: true)
            if !isDragging {
                scheduleTrim(to: target)
            }
        } else if !isDragging {
            scheduleTrim(to: target)
        }
    }

    private func scheduleTrim(to target: NSRect) {
        shrinkTask?.cancel()
        shrinkTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 380_000_000)
            guard !Task.isCancelled, let self, self.model.isVisible else { return }
            let exact = self.frameFor(cardSize: self.currentCardSize)
            if abs(self.panel.frame.width - exact.width) > 1 || abs(self.panel.frame.height - exact.height) > 1
                || abs(self.panel.frame.minX - exact.minX) > 1 || abs(self.panel.frame.minY - exact.minY) > 1 {
                self.panel.setFrame(exact, display: true)
            }
        }
    }

    // MARK: Drag-to-Pin & Screen Bounds

    private var allScreenBounds: [ScreenBounds] {
        NSScreen.screens.map { ScreenBounds(frame: $0.frame, visibleFrame: $0.visibleFrame) }
    }

    private var visibleCardOriginInScreen: CGPoint {
        let pad = Self.shadowPad
        let cardX = panel.frame.minX + pad.leading
        let cardY: CGFloat = model.anchorBelow
            ? (panel.frame.maxY - pad.top - currentCardSize.height)
            : (panel.frame.minY + pad.bottom)
        return CGPoint(x: cardX, y: cardY)
    }

    private func insetScreenBounds(_ visibleFrame: CGRect, margin: CGFloat) -> CGRect {
        guard visibleFrame.width > 0, visibleFrame.height > 0 else { return .zero }
        let dx = visibleFrame.width > margin * 2 ? margin : 0
        let dy = visibleFrame.height > margin * 2 ? margin : 0
        return visibleFrame.insetBy(dx: dx, dy: dy)
    }

    private func handleDrag(_ event: LookupDragEvent) {
        switch event {
        case .began:
            let cardOrigin = visibleCardOriginInScreen
            dragStartCardTopLeft = CGPoint(x: cardOrigin.x, y: cardOrigin.y + currentCardSize.height)
            isDragging = false

        case .changed(let dx, let dy):
            if !isDragging {
                guard hypot(dx, dy) > 3 else { return }
                isDragging = true
                userDragged = true
                shrinkTask?.cancel()
                shrinkTask = nil
                model.hover.updatePointer(nil)
                engine.pinFromDrag()
            }

            let proposedCardOrigin = CGPoint(
                x: dragStartCardTopLeft.x + dx,
                y: dragStartCardTopLeft.y + dy - currentCardSize.height
            )
            let clamped = LookupPlacement.clampCardOrigin(
                proposedOrigin: proposedCardOrigin,
                cardSize: currentCardSize,
                pointer: NSEvent.mouseLocation,
                screens: allScreenBounds,
                margin: Self.dragMargin,
                headerHeight: LookupView.headerHeight
            )

            let pad = Self.shadowPad
            let cardOffsetY: CGFloat = model.anchorBelow
                ? (panel.frame.height - pad.top - currentCardSize.height)
                : pad.bottom
            let panelOrigin = NSPoint(
                x: round(clamped.origin.x - pad.leading),
                y: round(clamped.origin.y - cardOffsetY)
            )
            panel.setFrameOrigin(panelOrigin)

            anchorLeftX = clamped.origin.x
            anchorEdgeY = model.anchorBelow
                ? (clamped.origin.y + currentCardSize.height)
                : clamped.origin.y
            let inset = insetScreenBounds(clamped.screenVisibleFrame, margin: Self.dragMargin)
            if inset.width > 0, inset.height > 0 {
                anchorScreenFrame = inset
            }

        case .ended:
            let wasDragging = isDragging
            isDragging = false
            if wasDragging, model.isVisible {
                let exact = frameFor(cardSize: currentCardSize)
                if abs(panel.frame.width - exact.width) > 1 || abs(panel.frame.height - exact.height) > 1 {
                    scheduleTrim(to: exact)
                }
            }
        }
    }

    @objc private func handleScreenParametersChanged() {
        guard model.isVisible, panel.isVisible, !isDragging else { return }
        let margin = userDragged ? Self.dragMargin : Self.screenMargin
        let clamped = LookupPlacement.clampCardOrigin(
            proposedOrigin: visibleCardOriginInScreen,
            cardSize: currentCardSize,
            pointer: nil,
            screens: allScreenBounds,
            margin: margin,
            headerHeight: LookupView.headerHeight
        )
        anchorLeftX = clamped.origin.x
        anchorEdgeY = model.anchorBelow
            ? (clamped.origin.y + currentCardSize.height)
            : clamped.origin.y
        let inset = insetScreenBounds(clamped.screenVisibleFrame, margin: margin)
        if inset.width > 0, inset.height > 0 {
            anchorScreenFrame = inset
        }
        panel.setFrame(frameFor(cardSize: currentCardSize), display: true)
    }

    // MARK: Dismissal Monitors

    /// Visible glass card rectangle inside `panel`'s local coordinate space.
    private var visibleCardRectInPanel: NSRect {
        let pad = Self.shadowPad
        let w = currentCardSize.width
        let h = currentCardSize.height
        let x = pad.leading
        let y: CGFloat = model.anchorBelow
            ? (panel.frame.height - pad.top - h)
            : pad.bottom
        return NSRect(x: x, y: y, width: w, height: h).insetBy(dx: -2, dy: -2)
    }

    /// True while a Chinese/Japanese/Korean IME has uncommitted marked text in the scratchpad.
    private var isComposingIME: Bool {
        guard model.phase.isScratchpad, let textView = panel.firstResponder as? NSTextView else { return false }
        return textView.hasMarkedText()
    }

    private func installMonitors() {
        removeMonitors()
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .mouseMoved, .scrollWheel]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.model.isVisible else { return }
                if event.type == .mouseMoved || event.type == .scrollWheel {
                    self.updateHoverFromScreenMouse()
                    return
                }
                guard !self.model.pinned, !self.isComposingIME else { return }
                let loc = NSEvent.mouseLocation
                if !self.panel.frame.contains(loc) {
                    self.engine.dismiss()
                }
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .mouseMoved, .scrollWheel]) { [weak self] event in
            guard let self, self.model.isVisible else { return event }
            if event.type == .mouseMoved || event.type == .scrollWheel {
                self.updateHoverFromScreenMouse()
                return event
            }
            if event.type == .keyDown {
                guard self.panel.isKeyWindow else { return event }
                if event.keyCode == 0x35 && !self.isComposingIME { // Esc inside scratchpad
                    self.engine.handleScratchpadEscape()
                    return nil
                }
                return event
            }
            // Local mouse click: dismiss unpinned popup if clicking another Murmur
            // window (e.g. Settings) or clicking in the transparent shadow margin.
            guard !self.model.pinned, !self.isComposingIME else { return event }
            if event.window !== self.panel {
                self.engine.dismiss()
                return event
            }
            if !self.visibleCardRectInPanel.contains(event.locationInWindow) {
                self.engine.dismiss()
                return nil
            }
            return event
        }
        updateHoverFromScreenMouse()
    }

    /// Converts the current screen mouse position into `LookupView`'s top-left
    /// card coordinate space and updates the single active hover target.
    private func updateHoverFromScreenMouse() {
        guard model.isVisible, panel.isVisible else {
            model.hover.updatePointer(nil)
            return
        }
        let mouse = NSEvent.mouseLocation
        let pad = Self.shadowPad
        let w = currentCardSize.width
        let h = currentCardSize.height
        let cardLeftX = panel.frame.minX + pad.leading
        let cardBottomY = panel.frame.minY + (model.anchorBelow ? (panel.frame.height - pad.top - h) : pad.bottom)
        let cardTopY = cardBottomY + h

        let localX = mouse.x - cardLeftX
        let localY = cardTopY - mouse.y
        if localX >= 0, localX <= w, localY >= 0, localY <= h {
            model.hover.updatePointer(CGPoint(x: localX, y: localY))
        } else {
            model.hover.updatePointer(nil)
        }
    }

    private func removeMonitors() {
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        globalMouseMonitor = nil
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        localMonitor = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !suppressingResignDismiss,
              model.isVisible,
              model.phase.isScratchpad,
              !model.pinned,
              !isComposingIME else { return }
        engine.dismiss()
    }
}
