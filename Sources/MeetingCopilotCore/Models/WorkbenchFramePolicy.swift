import CoreGraphics
import Foundation

/// Pure geometry policy for restoring, clamping, and auto-recentering the expanded Workbench / Floating HUD
/// across display switches, resolution changes, and explicit one-click top-centering.
public enum WorkbenchFramePolicy {
    public static let screenChangeTolerance: CGFloat = 24.0
    public static let minVisibleCoverageRatio: CGFloat = 0.75
    public static let screenChangeCenterDeviationRatio: CGFloat = 0.18

    public static func clampedSize(
        _ candidate: CGSize,
        in visibleFrame: CGRect,
        minSize: CGSize
    ) -> CGSize {
        let maxW = max(minSize.width, visibleFrame.width - 16.0)
        let maxH = max(minSize.height, visibleFrame.height - 16.0)
        let width = max(minSize.width, min(candidate.width, maxW))
        let height = max(minSize.height, min(candidate.height, maxH))
        return CGSize(width: width, height: height)
    }

    public static func topCenterFrame(
        for size: CGSize,
        in visibleFrame: CGRect,
        minSize: CGSize
    ) -> CGRect {
        let fitted = clampedSize(size, in: visibleFrame, minSize: minSize)
        let originX = visibleFrame.midX - fitted.width / 2.0
        let originY = max(visibleFrame.minY + 8.0, visibleFrame.maxY - fitted.height - 8.0)
        return CGRect(origin: CGPoint(x: originX, y: originY), size: fitted)
    }

    public static func clampedFrame(
        _ candidate: CGRect,
        in visibleFrame: CGRect,
        minSize: CGSize
    ) -> CGRect {
        let fitted = clampedSize(candidate.size, in: visibleFrame, minSize: minSize)
        let minOriginX = visibleFrame.minX + 8.0
        let maxOriginX = max(minOriginX, visibleFrame.maxX - fitted.width - 8.0)
        let minOriginY = visibleFrame.minY + 8.0
        let maxOriginY = max(minOriginY, visibleFrame.maxY - fitted.height - 6.0)

        let originX = max(minOriginX, min(candidate.origin.x, maxOriginX))
        let originY = max(minOriginY, min(candidate.origin.y, maxOriginY))
        return CGRect(x: originX, y: originY, width: fitted.width, height: fitted.height)
    }

    public static func screensDifferMaterially(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) > screenChangeTolerance
            || abs(lhs.origin.y - rhs.origin.y) > screenChangeTolerance
            || abs(lhs.size.width - rhs.size.width) > screenChangeTolerance
            || abs(lhs.size.height - rhs.size.height) > screenChangeTolerance
    }

    public static func isSubstantiallyOffScreen(_ rect: CGRect, in visibleFrame: CGRect) -> Bool {
        guard rect.width > 0, rect.height > 0 else { return true }
        let intersection = rect.intersection(visibleFrame)
        guard !intersection.isNull, !intersection.isEmpty else { return true }
        let widthRatio = intersection.width / rect.width
        let heightRatio = intersection.height / rect.height
        return widthRatio < minVisibleCoverageRatio || heightRatio < minVisibleCoverageRatio
    }

    /// Resolves the restored expanded Workbench frame on `targetVisibleFrame`:
    /// - If no valid saved frame exists: top-center with `defaultSize`.
    /// - If the display or resolution changed materially (`savedScreenVisibleFrame != targetVisibleFrame`):
    ///   auto-recenter at top-center while preserving the user's preferred window size (clamped to fit).
    /// - If the saved frame lies substantially outside `targetVisibleFrame` (e.g. legacy frame from a
    ///   disconnected display or pushed off-edge): auto-recenter at top-center.
    /// - Otherwise preserve the user's chosen position gently clamped within `targetVisibleFrame`.
    public static func resolveRestoredFrame(
        savedFrame: CGRect?,
        savedScreenVisibleFrame: CGRect?,
        targetVisibleFrame: CGRect,
        defaultSize: CGSize,
        minSize: CGSize
    ) -> CGRect {
        guard let saved = savedFrame,
              saved.width >= minSize.width - 1.0,
              saved.height >= minSize.height - 1.0 else {
            return topCenterFrame(for: defaultSize, in: targetVisibleFrame, minSize: minSize)
        }

        if let savedScreen = savedScreenVisibleFrame,
           screensDifferMaterially(savedScreen, targetVisibleFrame) {
            return topCenterFrame(for: saved.size, in: targetVisibleFrame, minSize: minSize)
        }

        if isSubstantiallyOffScreen(saved, in: targetVisibleFrame) {
            return topCenterFrame(for: saved.size, in: targetVisibleFrame, minSize: minSize)
        }

        return clampedFrame(saved, in: targetVisibleFrame, minSize: minSize)
    }

    /// Resolves the updated frame after a live macOS display/resolution change (`didChangeScreenParametersNotification`).
    /// Auto-recenters at top-center when screen geometry changed and the window is now clipped or skewed off-center.
    public static func resolveScreenChangeFrame(
        currentFrame: CGRect,
        previousScreenVisibleFrame: CGRect?,
        targetVisibleFrame: CGRect,
        minSize: CGSize
    ) -> CGRect {
        let screenChanged = previousScreenVisibleFrame.map { screensDifferMaterially($0, targetVisibleFrame) } ?? false
        if isSubstantiallyOffScreen(currentFrame, in: targetVisibleFrame) {
            return topCenterFrame(for: currentFrame.size, in: targetVisibleFrame, minSize: minSize)
        }
        if screenChanged {
            let horizontalDeviation = abs(currentFrame.midX - targetVisibleFrame.midX)
            let isSkewedOffCenter = horizontalDeviation > targetVisibleFrame.width * screenChangeCenterDeviationRatio
            let exceedsBounds = currentFrame.width > targetVisibleFrame.width - 16.0
                || currentFrame.height > targetVisibleFrame.height - 16.0
            if isSkewedOffCenter || exceedsBounds {
                return topCenterFrame(for: currentFrame.size, in: targetVisibleFrame, minSize: minSize)
            }
        }
        return clampedFrame(currentFrame, in: targetVisibleFrame, minSize: minSize)
    }
}
