import Foundation
import CoreGraphics
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers
import Vision

// MARK: - Screen Context Snapshot & Errors

public struct ScreenContextSnapshot: Sendable, Equatable {
    public let capturedAt: Date
    public let sourceAppName: String
    public let windowTitle: String
    public let ocrText: String
    public let ocrTruncated: Bool
    public let pngData: Data?
    public let pixelWidth: Int
    public let pixelHeight: Int

    public var hasOCRText: Bool {
        !ocrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var hasImageData: Bool {
        pngData.map { !$0.isEmpty } ?? false
    }

    public init(
        capturedAt: Date = Date(),
        sourceAppName: String,
        windowTitle: String,
        ocrText: String,
        ocrTruncated: Bool,
        pngData: Data? = nil,
        pixelWidth: Int,
        pixelHeight: Int
    ) {
        self.capturedAt = capturedAt
        self.sourceAppName = sourceAppName
        self.windowTitle = windowTitle
        self.ocrText = ocrText
        self.ocrTruncated = ocrTruncated
        self.pngData = pngData
        self.pixelWidth = max(0, pixelWidth)
        self.pixelHeight = max(0, pixelHeight)
    }
}

public enum ScreenContextCaptureError: Error, LocalizedError, Sendable, Equatable {
    case permissionDenied
    case noDisplayAvailable
    case captureFailed(String)
    case emptyScreenContent

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未获得屏幕录制权限，无法读取当前共享画面。请在「系统设置 → 隐私与安全性 → 录屏与系统录音」中授权 Meeting Copilot。"
        case .noDisplayAvailable:
            return "未检测到可捕获的活动显示器。"
        case .captureFailed(let reason):
            return "屏幕上下文捕获失败：\(reason)"
        case .emptyScreenContent:
            return "当前屏幕未识别到可读文字内容。"
        }
    }
}

public protocol ScreenContextCapturing: Sendable {
    func captureActiveScreenContext(
        includeImageData: Bool,
        excludingBundleID: String
    ) async throws -> ScreenContextSnapshot
}

public extension ScreenContextCapturing {
    func captureActiveScreenContext(
        includeImageData: Bool = false,
        excludingBundleID: String = NativeScreenContextCaptureService.defaultExcludedBundleID
    ) async throws -> ScreenContextSnapshot {
        try await captureActiveScreenContext(
            includeImageData: includeImageData,
            excludingBundleID: excludingBundleID
        )
    }
}

// MARK: - Native ScreenCaptureKit + Apple Vision OCR Implementation

public struct NativeScreenContextCaptureService: ScreenContextCapturing {
    public static let defaultExcludedBundleID: String = "com.meetingcopilot.app"
    public static let defaultMaxOCRChars: Int = 2_500
    public static let defaultMaxImageDimension: Int = 1_280
    public static let defaultCaptureMaxDimension: Int = 2_560

    private static let ignoredSystemBundleIDs: Set<String> = [
        "com.apple.dock",
        "com.apple.WindowManager",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.systemuiserver",
        "com.apple.Spotlight"
    ]

    public init() {}

    public func captureActiveScreenContext(
        includeImageData: Bool = false,
        excludingBundleID: String = NativeScreenContextCaptureService.defaultExcludedBundleID
    ) async throws -> ScreenContextSnapshot {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            if Self.isPermissionError(error) {
                throw ScreenContextCaptureError.permissionDenied
            }
            throw ScreenContextCaptureError.captureFailed(error.localizedDescription)
        }

        guard !content.displays.isEmpty else {
            throw ScreenContextCaptureError.noDisplayAvailable
        }

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let normalizedExcludedBundle = excludingBundleID.trimmingCharacters(in: .whitespacesAndNewlines)

        let frontWindow = Self.resolveFrontmostWindow(
            windows: content.windows,
            excludingPID: currentPID,
            excludingBundleID: normalizedExcludedBundle
        )
        let cursorLocation = CGEvent(source: nil)?.location
        guard let targetDisplay = Self.resolveActiveDisplay(
            displays: content.displays,
            frontWindow: frontWindow,
            cursorLocation: cursorLocation
        ) else {
            throw ScreenContextCaptureError.noDisplayAvailable
        }

        let excludedApps = content.applications.filter { app in
            app.processID == currentPID ||
                (!normalizedExcludedBundle.isEmpty &&
                    app.bundleIdentifier.caseInsensitiveCompare(normalizedExcludedBundle) == .orderedSame)
        }
        let filter = SCContentFilter(
            display: targetDisplay,
            excludingApplications: excludedApps,
            exceptingWindows: []
        )

        let (captureWidth, captureHeight) = Self.scaledDimensions(
            width: max(1, targetDisplay.width * 2),
            height: max(1, targetDisplay.height * 2),
            maxDimension: Self.defaultCaptureMaxDimension
        )

        let config = SCStreamConfiguration()
        config.width = captureWidth
        config.height = captureHeight
        config.showsCursor = false
        config.scalesToFit = true

        let cgImage: CGImage
        do {
            cgImage = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
        } catch {
            if Self.isPermissionError(error) {
                throw ScreenContextCaptureError.permissionDenied
            }
            throw ScreenContextCaptureError.captureFailed(error.localizedDescription)
        }

        // Run Apple Vision OCR and optional downscaled PNG encoding against the exact same captured CGImage frame.
        let ocrLines = try await Task.detached(priority: .userInitiated) {
            try Self.recognizeTextLines(in: cgImage)
        }.value

        let normalizedOCR = Self.normalizeOCRText(ocrLines, maxChars: Self.defaultMaxOCRChars)

        let pngData: Data?
        if includeImageData {
            pngData = await Task.detached(priority: .userInitiated) {
                Self.encodeDownscaledPNG(from: cgImage, maxDimension: Self.defaultMaxImageDimension)
            }.value
        } else {
            pngData = nil
        }

        if normalizedOCR.text.isEmpty && pngData == nil {
            throw ScreenContextCaptureError.emptyScreenContent
        }

        let sourceAppName = frontWindow?.owningApplication?.applicationName
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "当前屏幕"
        let windowTitle = frontWindow?.title?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        return ScreenContextSnapshot(
            capturedAt: Date(),
            sourceAppName: sourceAppName.isEmpty ? "当前屏幕" : sourceAppName,
            windowTitle: windowTitle,
            ocrText: normalizedOCR.text,
            ocrTruncated: normalizedOCR.truncated,
            pngData: pngData,
            pixelWidth: cgImage.width,
            pixelHeight: cgImage.height
        )
    }

    // MARK: - Pure Testable OCR Normalization

    /// Cleans, deduplicates, and caps recognized OCR lines to a compact budget (`maxChars`, default 2,500).
    public static func normalizeOCRText(
        _ lines: [String],
        maxChars: Int = 2_500
    ) -> (text: String, truncated: Bool) {
        let effectiveMax = max(1, maxChars)
        var seenKeys: Set<String> = []
        var keptLines: [String] = []

        for rawLine in lines {
            let collapsed = rawLine
                .replacingOccurrences(of: "\t", with: " ")
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !collapsed.isEmpty else { continue }
            guard containsAlphanumericOrCJK(collapsed) else { continue }

            let dedupKey = collapsed.lowercased()
            if seenKeys.insert(dedupKey).inserted {
                keptLines.append(collapsed)
            }
        }

        let joined = keptLines.joined(separator: "\n")
        guard !joined.isEmpty else {
            return ("", false)
        }
        if joined.count <= effectiveMax {
            return (joined, false)
        }
        if effectiveMax == 1 {
            return (String(joined.prefix(1)), true)
        }
        let truncatedText = String(joined.prefix(effectiveMax - 1)) + "…"
        return (truncatedText, true)
    }

    // MARK: - Vision OCR & Image Encoding Helpers

    private static func recognizeTextLines(in cgImage: CGImage) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = true

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])

        let observations = request.results ?? []
        guard !observations.isEmpty else { return [] }

        // Sort top-to-bottom (Vision origin is bottom-left, so higher midY = higher on screen),
        // then left-to-right within the same horizontal band.
        let ordered = observations.sorted { lhs, rhs in
            let yDiff = lhs.boundingBox.midY - rhs.boundingBox.midY
            if abs(yDiff) > 0.012 {
                return lhs.boundingBox.midY > rhs.boundingBox.midY
            }
            return lhs.boundingBox.minX < rhs.boundingBox.minX
        }

        return ordered.compactMap { observation in
            observation.topCandidates(1).first?.string
        }
    }

    private static func encodeDownscaledPNG(from image: CGImage, maxDimension: Int) -> Data? {
        let sourceWidth = image.width
        let sourceHeight = image.height
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }

        let targetImage: CGImage
        let limit = max(64, maxDimension)
        if max(sourceWidth, sourceHeight) > limit {
            let (targetWidth, targetHeight) = scaledDimensions(
                width: sourceWidth,
                height: sourceHeight,
                maxDimension: limit
            )
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            guard let context = CGContext(
                data: nil,
                width: targetWidth,
                height: targetHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else {
                return nil
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
            guard let resized = context.makeImage() else { return nil }
            targetImage = resized
        } else {
            targetImage = image
        }

        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, targetImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutableData as Data
    }

    private static func resolveFrontmostWindow(
        windows: [SCWindow],
        excludingPID: pid_t,
        excludingBundleID: String
    ) -> SCWindow? {
        windows.first { window in
            guard window.isOnScreen, window.windowLayer == 0 else { return false }
            guard window.frame.width >= 100, window.frame.height >= 80 else { return false }
            guard let app = window.owningApplication else { return false }
            if app.processID == excludingPID { return false }
            if !excludingBundleID.isEmpty,
               app.bundleIdentifier.caseInsensitiveCompare(excludingBundleID) == .orderedSame {
                return false
            }
            if ignoredSystemBundleIDs.contains(app.bundleIdentifier) {
                return false
            }
            return true
        }
    }

    private static func resolveActiveDisplay(
        displays: [SCDisplay],
        frontWindow: SCWindow?,
        cursorLocation: CGPoint?
    ) -> SCDisplay? {
        if let frontWindow {
            let center = CGPoint(x: frontWindow.frame.midX, y: frontWindow.frame.midY)
            if let match = displays.first(where: { $0.frame.contains(center) }) {
                return match
            }
            if let overlapping = displays.max(by: { lhs, rhs in
                let lhsArea = lhs.frame.intersection(frontWindow.frame).area
                let rhsArea = rhs.frame.intersection(frontWindow.frame).area
                return lhsArea < rhsArea
            }), overlapping.frame.intersection(frontWindow.frame).area > 0 {
                return overlapping
            }
        }
        if let cursorLocation,
           let match = displays.first(where: { $0.frame.contains(cursorLocation) }) {
            return match
        }
        return displays.first
    }

    private static func scaledDimensions(
        width: Int,
        height: Int,
        maxDimension: Int
    ) -> (width: Int, height: Int) {
        let safeWidth = max(1, width)
        let safeHeight = max(1, height)
        let longest = max(safeWidth, safeHeight)
        guard longest > maxDimension else {
            return (safeWidth, safeHeight)
        }
        let scale = Double(maxDimension) / Double(longest)
        return (
            max(1, Int((Double(safeWidth) * scale).rounded())),
            max(1, Int((Double(safeHeight) * scale).rounded()))
        )
    }

    private static func containsAlphanumericOrCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            CharacterSet.alphanumerics.contains(scalar) ||
                (0x4E00...0x9FFF).contains(scalar.value) ||
                (0x3400...0x4DBF).contains(scalar.value)
        }
    }

    private static func isPermissionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain,
           nsError.code == SCStreamError.Code.userDeclined.rawValue {
            return true
        }
        return !CGPreflightScreenCaptureAccess()
    }
}

private extension CGRect {
    var area: CGFloat {
        guard !isNull, !isEmpty else { return 0 }
        return width * height
    }
}
