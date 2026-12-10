import CoreGraphics
import Foundation

/// Geometry of a macOS display in AppKit screen coordinates (bottom-left origin,
/// Y increasing upward): `frame` is the full physical display and `visibleFrame`
/// excludes the menu bar and Dock.
public struct ScreenBounds: Equatable, Sendable {
    public let frame: CGRect
    public let visibleFrame: CGRect

    public init(frame: CGRect, visibleFrame: CGRect) {
        self.frame = frame
        self.visibleFrame = visibleFrame
    }
}

/// Result of clamping a dragged or re-positioned Quick Lookup card to active displays.
public struct ClampedCardPlacement: Equatable, Sendable {
    /// Clamped bottom-left origin of the visible glass card in screen coordinates.
    public let origin: CGPoint
    /// The `visibleFrame` of the active screen governing this placement.
    public let screenVisibleFrame: CGRect

    public init(origin: CGPoint, screenVisibleFrame: CGRect) {
        self.origin = origin
        self.screenVisibleFrame = screenVisibleFrame
    }
}

/// Pure screen-boundary clamping for the Quick Lookup floating card.
///
/// Operates exclusively on the visible glass card rect (excluding transparent
/// shadow padding) so the card stops cleanly at the menu bar, Dock, and outer
/// display edges without letting the top drag header become unreachable, while
/// still allowing smooth multi-monitor dragging across adjacent displays.
public enum LookupPlacement {
    /// Clamps a card's bottom-left origin during manual dragging or display changes.
    public static func clampCardOrigin(
        proposedOrigin: CGPoint,
        cardSize: CGSize,
        pointer: CGPoint?,
        screens: [ScreenBounds],
        margin: CGFloat = 4,
        headerHeight: CGFloat = 34
    ) -> ClampedCardPlacement {
        guard !screens.isEmpty else {
            return ClampedCardPlacement(origin: proposedOrigin, screenVisibleFrame: .zero)
        }

        let activeIndex = activeScreenIndex(
            proposedOrigin: proposedOrigin,
            cardSize: cardSize,
            pointer: pointer,
            screens: screens
        )
        let activeScreen = screens[activeIndex]
        let activeVis = insetVisible(for: activeScreen, margin: margin)

        // 1. Vertical clamp: the card's top edge never crosses above the active
        // screen's menu bar (`activeVis.maxY`). On single-screen and side-by-side
        // setups, the entire card also stays above the Dock/bottom edge. On
        // vertically stacked monitors, the body may straddle onto the lower monitor
        // while keeping the full header bar cleanly above the seam.
        let maxBottom = activeVis.maxY - cardSize.height
        let minBottom: CGFloat

        if pointer != nil, let connectedLowerMinY = lowestConnectedScreenMinY(
            below: activeIndex,
            screens: screens,
            margin: margin
        ) {
            let headerFloorBottom = activeScreen.visibleFrame.minY + headerHeight - cardSize.height
            minBottom = max(connectedLowerMinY, headerFloorBottom)
        } else {
            minBottom = activeVis.minY
        }

        let clampedY: CGFloat
        if maxBottom >= minBottom {
            clampedY = min(max(proposedOrigin.y, minBottom), maxBottom)
        } else {
            // Card taller than the available vertical band: pin the header right
            // below the menu bar so it remains grabbable.
            clampedY = maxBottom
        }

        // 2. Horizontal clamp: stay strictly within `activeVis` on outer edges,
        // and expand smoothly across horizontally adjacent displays whose visible
        // band accommodates the header bar at `clampedTop` (preventing overhangs
        // into dead space above shorter displays or behind a taller Dock).
        let clampedTop = clampedY + cardSize.height
        var bandMinX = activeVis.minX
        var bandMaxX = activeVis.maxX

        if pointer != nil, screens.count > 1 {
            var visited = Set<Int>([activeIndex])
            var leftFrameEdge = activeScreen.frame.minX
            while let idx = adjacentScreenIndex(
                touchingLeftOf: leftFrameEdge,
                atHeaderTop: clampedTop,
                headerHeight: headerHeight,
                screens: screens,
                excluding: visited
            ) {
                visited.insert(idx)
                leftFrameEdge = screens[idx].frame.minX
                bandMinX = min(bandMinX, insetVisible(for: screens[idx], margin: margin).minX)
            }

            var rightFrameEdge = activeScreen.frame.maxX
            while let idx = adjacentScreenIndex(
                touchingRightOf: rightFrameEdge,
                atHeaderTop: clampedTop,
                headerHeight: headerHeight,
                screens: screens,
                excluding: visited
            ) {
                visited.insert(idx)
                rightFrameEdge = screens[idx].frame.maxX
                bandMaxX = max(bandMaxX, insetVisible(for: screens[idx], margin: margin).maxX)
            }
        }

        let maxLeft = bandMaxX - cardSize.width
        let clampedX: CGFloat
        if maxLeft >= bandMinX {
            clampedX = min(max(proposedOrigin.x, bandMinX), maxLeft)
        } else {
            clampedX = bandMinX
        }

        return ClampedCardPlacement(
            origin: CGPoint(x: clampedX, y: clampedY),
            screenVisibleFrame: activeScreen.visibleFrame
        )
    }

    /// Clamps an anchored card origin (used when sizing/streaming/trimming) inside
    /// `visibleBounds` on both axes, preserving top-edge reachability if the card
    /// ever exceeds the available vertical height.
    public static func clampAnchoredCardOrigin(
        cardLeft: CGFloat,
        anchorEdgeY: CGFloat,
        anchorBelow: Bool,
        cardSize: CGSize,
        visibleBounds: CGRect
    ) -> CGPoint {
        let clampedX: CGFloat
        if visibleBounds.width > 0 {
            let maxLeft = visibleBounds.maxX - cardSize.width
            if maxLeft >= visibleBounds.minX {
                clampedX = min(max(cardLeft, visibleBounds.minX), maxLeft)
            } else {
                clampedX = visibleBounds.minX
            }
        } else {
            clampedX = cardLeft
        }

        let rawBottom = anchorBelow ? (anchorEdgeY - cardSize.height) : anchorEdgeY
        let clampedY: CGFloat
        if visibleBounds.height > 0 {
            let maxBottom = visibleBounds.maxY - cardSize.height
            if maxBottom >= visibleBounds.minY {
                clampedY = min(max(rawBottom, visibleBounds.minY), maxBottom)
            } else {
                clampedY = maxBottom
            }
        } else {
            clampedY = rawBottom
        }

        return CGPoint(x: clampedX, y: clampedY)
    }

    // MARK: Helpers

    private static func insetVisible(for screen: ScreenBounds, margin: CGFloat) -> CGRect {
        let dx = screen.visibleFrame.width > margin * 2 ? margin : 0
        let dy = screen.visibleFrame.height > margin * 2 ? margin : 0
        return screen.visibleFrame.insetBy(dx: dx, dy: dy)
    }

    private static func activeScreenIndex(
        proposedOrigin: CGPoint,
        cardSize: CGSize,
        pointer: CGPoint?,
        screens: [ScreenBounds]
    ) -> Int {
        if let pointer {
            if let exact = screens.firstIndex(where: { $0.frame.contains(pointer) }) {
                return exact
            }
            return nearestScreenIndex(to: pointer, in: screens)
        }

        let cardRect = CGRect(origin: proposedOrigin, size: cardSize)
        var bestIndex: Int?
        var bestArea: CGFloat = 0
        for (i, screen) in screens.enumerated() {
            let inter = cardRect.intersection(screen.frame)
            if !inter.isNull {
                let area = inter.width * inter.height
                if area > bestArea {
                    bestArea = area
                    bestIndex = i
                }
            }
        }
        if let bestIndex { return bestIndex }
        return nearestScreenIndex(
            to: CGPoint(x: cardRect.midX, y: cardRect.midY),
            in: screens
        )
    }

    private static func nearestScreenIndex(to point: CGPoint, in screens: [ScreenBounds]) -> Int {
        var bestIndex = 0
        var bestDistSq = CGFloat.greatestFiniteMagnitude
        for (i, screen) in screens.enumerated() {
            let cx = min(max(point.x, screen.frame.minX), screen.frame.maxX)
            let cy = min(max(point.y, screen.frame.minY), screen.frame.maxY)
            let dx = point.x - cx
            let dy = point.y - cy
            let distSq = dx * dx + dy * dy
            if distSq < bestDistSq {
                bestDistSq = distSq
                bestIndex = i
            }
        }
        return bestIndex
    }

    private static func lowestConnectedScreenMinY(
        below startIndex: Int,
        screens: [ScreenBounds],
        margin: CGFloat
    ) -> CGFloat? {
        var visited = Set<Int>([startIndex])
        var frontier = [startIndex]
        var lowest: CGFloat?

        while let currentIdx = frontier.popLast() {
            let current = screens[currentIdx]
            for (i, candidate) in screens.enumerated() where !visited.contains(i) {
                let touchesBottom = abs(candidate.frame.maxY - current.frame.minY) <= 2
                let overlapsX = candidate.frame.maxX > current.frame.minX && candidate.frame.minX < current.frame.maxX
                if touchesBottom && overlapsX {
                    visited.insert(i)
                    frontier.append(i)
                    let visMinY = insetVisible(for: candidate, margin: margin).minY
                    lowest = lowest.map { min($0, visMinY) } ?? visMinY
                }
            }
        }
        return lowest
    }

    private static func supportsHeader(
        screen: ScreenBounds,
        atTop cardTop: CGFloat,
        headerHeight: CGFloat
    ) -> Bool {
        screen.visibleFrame.minY + headerHeight <= cardTop + 1 && cardTop <= screen.visibleFrame.maxY + 1
    }

    private static func adjacentScreenIndex(
        touchingLeftOf edgeX: CGFloat,
        atHeaderTop cardTop: CGFloat,
        headerHeight: CGFloat,
        screens: [ScreenBounds],
        excluding visited: Set<Int>
    ) -> Int? {
        screens.indices.first { i in
            guard !visited.contains(i) else { return false }
            let s = screens[i]
            return abs(s.frame.maxX - edgeX) <= 2 && supportsHeader(screen: s, atTop: cardTop, headerHeight: headerHeight)
        }
    }

    private static func adjacentScreenIndex(
        touchingRightOf edgeX: CGFloat,
        atHeaderTop cardTop: CGFloat,
        headerHeight: CGFloat,
        screens: [ScreenBounds],
        excluding visited: Set<Int>
    ) -> Int? {
        screens.indices.first { i in
            guard !visited.contains(i) else { return false }
            let s = screens[i]
            return abs(s.frame.minX - edgeX) <= 2 && supportsHeader(screen: s, atTop: cardTop, headerHeight: headerHeight)
        }
    }
}
