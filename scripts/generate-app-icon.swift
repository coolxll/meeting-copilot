#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Pure-Swift procedural CoreGraphics generator for Meeting Copilot's macOS AppIcon.icns.
// Follows Apple macOS Big Sur / Sequoia icon geometry (824x824 continuous squircle on 1024x1024 canvas).

enum IconGeneratorError: Error, CustomStringConvertible {
    case contextCreationFailed(Int)
    case imageRenderFailed(Int)
    case destinationCreationFailed(URL)
    case pngWriteFailed(URL)
    case iconutilFailed(Int32, String)

    var description: String {
        switch self {
        case .contextCreationFailed(let size):
            return "Failed to create \(size)x\(size) CGContext"
        case .imageRenderFailed(let size):
            return "Failed to render \(size)x\(size) CGImage"
        case .destinationCreationFailed(let url):
            return "Failed to create PNG destination at \(url.path)"
        case .pngWriteFailed(let url):
            return "Failed to finalize PNG at \(url.path)"
        case .iconutilFailed(let code, let stderr):
            return "iconutil failed with exit code \(code): \(stderr)"
        }
    }
}

let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: srgbSpace, components: [r / 255.0, g / 255.0, b / 255.0, a])!
}

/// Builds a C∞-smooth continuous squircle (superellipse, exponent 4.9 -> ~185px corner inset at 824x824).
/// Octant parameterization guarantees uniform sub-pixel point spacing around both flat edges and corners.
func makeSquirclePath(center: CGPoint, size: CGFloat, exponent: CGFloat = 4.9, stepsPerOctant: Int = 128) -> CGPath {
    let half = size / 2.0
    let invN = 1.0 / Double(exponent)
    let n = Double(exponent)
    let uMax = pow(0.5, invN)

    func f(_ u: Double) -> Double {
        pow(max(0.0, 1.0 - pow(u, n)), invN)
    }

    var points: [CGPoint] = []
    points.reserveCapacity(stepsPerOctant * 8 + 1)

    func appendNormalized(_ nx: Double, _ ny: Double) {
        let pt = CGPoint(
            x: center.x + CGFloat(nx) * half,
            y: center.y + CGFloat(ny) * half
        )
        points.append(pt)
    }

    // 8 counter-clockwise octants starting at (+1, 0)
    for i in 0..<stepsPerOctant {
        let u = uMax * Double(i) / Double(stepsPerOctant)
        appendNormalized(f(u), u)
    }
    for i in 0..<stepsPerOctant {
        let u = uMax * Double(stepsPerOctant - i) / Double(stepsPerOctant)
        appendNormalized(u, f(u))
    }
    for i in 0..<stepsPerOctant {
        let u = uMax * Double(i) / Double(stepsPerOctant)
        appendNormalized(-u, f(u))
    }
    for i in 0..<stepsPerOctant {
        let u = uMax * Double(stepsPerOctant - i) / Double(stepsPerOctant)
        appendNormalized(-f(u), u)
    }
    for i in 0..<stepsPerOctant {
        let u = uMax * Double(i) / Double(stepsPerOctant)
        appendNormalized(-f(u), -u)
    }
    for i in 0..<stepsPerOctant {
        let u = uMax * Double(stepsPerOctant - i) / Double(stepsPerOctant)
        appendNormalized(-u, -f(u))
    }
    for i in 0..<stepsPerOctant {
        let u = uMax * Double(i) / Double(stepsPerOctant)
        appendNormalized(u, -f(u))
    }
    for i in 0..<stepsPerOctant {
        let u = uMax * Double(stepsPerOctant - i) / Double(stepsPerOctant)
        appendNormalized(f(u), -u)
    }

    let path = CGMutablePath()
    if let first = points.first {
        path.move(to: first)
        for pt in points.dropFirst() {
            path.addLine(to: pt)
        }
        path.closeSubpath()
    }
    return path
}

func makeCapsulePath(centerX: CGFloat, centerY: CGFloat, width: CGFloat, height: CGFloat) -> CGPath {
    let rect = CGRect(
        x: centerX - width / 2.0,
        y: centerY - height / 2.0,
        width: width,
        height: height
    )
    let cornerRadius = min(width, height) / 2.0
    return CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
}

func makeSparkStarPath(center: CGPoint, radius: CGFloat, concavity: CGFloat = 0.22) -> CGPath {
    let path = CGMutablePath()
    let cx = center.x
    let cy = center.y
    let r = radius
    let c = radius * concavity

    let top = CGPoint(x: cx, y: cy + r)
    let right = CGPoint(x: cx + r, y: cy)
    let bottom = CGPoint(x: cx, y: cy - r)
    let left = CGPoint(x: cx - r, y: cy)

    path.move(to: top)
    path.addCurve(
        to: right,
        control1: CGPoint(x: cx, y: cy + c),
        control2: CGPoint(x: cx + c, y: cy)
    )
    path.addCurve(
        to: bottom,
        control1: CGPoint(x: cx + c, y: cy),
        control2: CGPoint(x: cx, y: cy - c)
    )
    path.addCurve(
        to: left,
        control1: CGPoint(x: cx, y: cy - c),
        control2: CGPoint(x: cx - c, y: cy)
    )
    path.addCurve(
        to: top,
        control1: CGPoint(x: cx - c, y: cy),
        control2: CGPoint(x: cx, y: cy + c)
    )
    path.closeSubpath()
    return path
}

func createBitmapContext(size: Int) throws -> CGContext {
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: srgbSpace,
        bitmapInfo: bitmapInfo
    ) else {
        throw IconGeneratorError.contextCreationFailed(size)
    }
    ctx.setShouldAntialias(true)
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high
    return ctx
}

func renderMasterIcon1024() throws -> CGImage {
    let size = 1024
    let ctx = try createBitmapContext(size: size)
    let canvasRect = CGRect(x: 0, y: 0, width: size, height: size)
    ctx.clear(canvasRect)

    let center = CGPoint(x: 512, y: 512)
    let squircleSize: CGFloat = 824
    let squirclePath = makeSquirclePath(center: center, size: squircleSize)
    let squircleMin: CGFloat = (CGFloat(size) - squircleSize) / 2.0 // 100
    let squircleMax: CGFloat = squircleMin + squircleSize            // 924

    // 1. Subtle outer drop shadow behind the 824x824 squircle
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -14),
        blur: 28,
        color: rgba(0, 0, 0, 0.32)
    )
    ctx.addPath(squirclePath)
    ctx.setFillColor(rgba(14, 19, 38, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Clipped glassmorphic background & internal emblems
    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.clip()

    // Base diagonal gradient: #0E1326 -> #1B1F4B -> #3B1E6E
    if let bgGradient = CGGradient(
        colorsSpace: srgbSpace,
        colors: [
            rgba(14, 19, 38, 1.0),
            rgba(27, 31, 75, 1.0),
            rgba(59, 30, 110, 1.0)
        ] as CFArray,
        locations: [0.0, 0.52, 1.0]
    ) {
        ctx.drawLinearGradient(
            bgGradient,
            start: CGPoint(x: squircleMin, y: squircleMax),
            end: CGPoint(x: squircleMax, y: squircleMin),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    // Ambient glass depth glow behind waveform (cool cyan-indigo bloom)
    if let cyanBloom = CGGradient(
        colorsSpace: srgbSpace,
        colors: [
            rgba(56, 189, 248, 0.17),
            rgba(56, 189, 248, 0.05),
            rgba(56, 189, 248, 0.0)
        ] as CFArray,
        locations: [0.0, 0.5, 1.0]
    ) {
        let bloomCenter = CGPoint(x: 465, y: 470)
        ctx.drawRadialGradient(
            cyanBloom,
            startCenter: bloomCenter,
            startRadius: 0,
            endCenter: bloomCenter,
            endRadius: 430,
            options: []
        )
    }

    // Ambient glass bloom in upper-right behind AI spark
    if let violetBloom = CGGradient(
        colorsSpace: srgbSpace,
        colors: [
            rgba(167, 139, 250, 0.22),
            rgba(139, 92, 246, 0.07),
            rgba(139, 92, 246, 0.0)
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    ) {
        let bloomCenter = CGPoint(x: 720, y: 725)
        ctx.drawRadialGradient(
            violetBloom,
            startCenter: bloomCenter,
            startRadius: 0,
            endCenter: bloomCenter,
            endRadius: 340,
            options: []
        )
    }

    // Subtle top glass sheen for native macOS tactile depth
    if let sheenGradient = CGGradient(
        colorsSpace: srgbSpace,
        colors: [
            rgba(255, 255, 255, 0.085),
            rgba(255, 255, 255, 0.015),
            rgba(255, 255, 255, 0.0)
        ] as CFArray,
        locations: [0.0, 0.45, 1.0]
    ) {
        ctx.drawLinearGradient(
            sheenGradient,
            start: CGPoint(x: 512, y: squircleMax),
            end: CGPoint(x: 512, y: 520),
            options: []
        )
    }

    // 3. Stylized 5-bar symmetrical live audio waveform (cyan #38BDF8 -> mint #34D399)
    let waveCenterX: CGFloat = 478
    let waveCenterY: CGFloat = 474
    let barWidth: CGFloat = 66
    let barPitch: CGFloat = 104
    let barHeights: [CGFloat] = [176, 316, 444, 316, 176]

    let waveformPath = CGMutablePath()
    for (idx, height) in barHeights.enumerated() {
        let offset = CGFloat(idx - 2) * barPitch
        let bar = makeCapsulePath(
            centerX: waveCenterX + offset,
            centerY: waveCenterY,
            width: barWidth,
            height: height
        )
        waveformPath.addPath(bar)
    }

    // Luminous soft outer cyan glow behind bars
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -4),
        blur: 36,
        color: rgba(56, 189, 248, 0.46)
    )
    ctx.addPath(waveformPath)
    ctx.setFillColor(rgba(56, 189, 248, 0.85))
    ctx.fillPath()
    ctx.restoreGState()

    // Crisp cyan -> mint diagonal fill clipped to waveform bars
    ctx.saveGState()
    ctx.addPath(waveformPath)
    ctx.clip()

    if let waveGradient = CGGradient(
        colorsSpace: srgbSpace,
        colors: [
            rgba(56, 189, 248, 1.0),  // #38BDF8 sky cyan
            rgba(34, 211, 238, 1.0),  // #22D3EE electric aqua
            rgba(52, 211, 153, 1.0)   // #34D399 mint
        ] as CFArray,
        locations: [0.0, 0.48, 1.0]
    ) {
        ctx.drawLinearGradient(
            waveGradient,
            start: CGPoint(x: waveCenterX - 240, y: waveCenterY + 230),
            end: CGPoint(x: waveCenterX + 240, y: waveCenterY - 230),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    // Subtle specular top gloss on waveform bars
    if let barHighlight = CGGradient(
        colorsSpace: srgbSpace,
        colors: [
            rgba(255, 255, 255, 0.30),
            rgba(255, 255, 255, 0.0)
        ] as CFArray,
        locations: [0.0, 1.0]
    ) {
        ctx.drawLinearGradient(
            barHighlight,
            start: CGPoint(x: waveCenterX, y: waveCenterY + 225),
            end: CGPoint(x: waveCenterX, y: waveCenterY + 40),
            options: []
        )
    }
    ctx.restoreGState()

    // 4. Crisp luminous 4-point AI spark star at upper-right
    let sparkCenter = CGPoint(x: 702, y: 704)
    let sparkRadius: CGFloat = 98
    let sparkPath = makeSparkStarPath(center: sparkCenter, radius: sparkRadius, concavity: 0.22)

    // Soft warm golden radial halo behind star
    if let sparkHalo = CGGradient(
        colorsSpace: srgbSpace,
        colors: [
            rgba(253, 230, 138, 0.36),
            rgba(253, 230, 138, 0.11),
            rgba(253, 230, 138, 0.0)
        ] as CFArray,
        locations: [0.0, 0.45, 1.0]
    ) {
        ctx.drawRadialGradient(
            sparkHalo,
            startCenter: sparkCenter,
            startRadius: 0,
            endCenter: sparkCenter,
            endRadius: 158,
            options: []
        )
    }

    // Star body with soft warm outer glow
    ctx.saveGState()
    ctx.setShadow(
        offset: .zero,
        blur: 24,
        color: rgba(253, 230, 138, 0.78)
    )
    ctx.addPath(sparkPath)
    ctx.setFillColor(rgba(255, 247, 214, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Luminous warm white-gold gradient fill inside star (#FFFDF5 -> #FFF7D6 -> #FDE68A)
    ctx.saveGState()
    ctx.addPath(sparkPath)
    ctx.clip()
    if let starGradient = CGGradient(
        colorsSpace: srgbSpace,
        colors: [
            rgba(255, 253, 245, 1.0),
            rgba(255, 247, 214, 1.0), // #FFF7D6
            rgba(253, 230, 138, 1.0)  // #FDE68A
        ] as CFArray,
        locations: [0.0, 0.48, 1.0]
    ) {
        ctx.drawRadialGradient(
            starGradient,
            startCenter: CGPoint(x: sparkCenter.x - 10, y: sparkCenter.y + 12),
            startRadius: 0,
            endCenter: sparkCenter,
            endRadius: sparkRadius * 1.05,
            options: [.drawsAfterEndLocation]
        )
    }
    ctx.restoreGState()

    // 5. Subtle top-edge specular inner rim highlight (white ~18% weighted toward top)
    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.setLineWidth(6.0) // Clipped to squircle -> crisp 3px inner rim
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    if let rimGradient = CGGradient(
        colorsSpace: srgbSpace,
        colors: [
            rgba(255, 255, 255, 0.24),
            rgba(255, 255, 255, 0.16),
            rgba(255, 255, 255, 0.06),
            rgba(255, 255, 255, 0.04)
        ] as CFArray,
        locations: [0.0, 0.24, 0.62, 1.0]
    ) {
        ctx.drawLinearGradient(
            rimGradient,
            start: CGPoint(x: 512, y: squircleMax),
            end: CGPoint(x: 512, y: squircleMin),
            options: []
        )
    }
    ctx.restoreGState()

    ctx.restoreGState() // End squircle clip

    guard let image = ctx.makeImage() else {
        throw IconGeneratorError.imageRenderFailed(size)
    }
    return image
}

/// Progressive 2x downsampling via CoreGraphics high-quality interpolation for razor-sharp small icons (16x16 / 32x32).
func downsampleImage(_ source: CGImage, to targetSize: Int) throws -> CGImage {
    if source.width == targetSize && source.height == targetSize {
        return source
    }
    var current = source
    while current.width / 2 >= targetSize && current.width > targetSize {
        let nextSize = current.width / 2
        let stepCtx = try createBitmapContext(size: nextSize)
        stepCtx.draw(current, in: CGRect(x: 0, y: 0, width: nextSize, height: nextSize))
        guard let next = stepCtx.makeImage() else {
            throw IconGeneratorError.imageRenderFailed(nextSize)
        }
        current = next
    }
    if current.width == targetSize {
        return current
    }
    let finalCtx = try createBitmapContext(size: targetSize)
    finalCtx.draw(current, in: CGRect(x: 0, y: 0, width: targetSize, height: targetSize))
    guard let finalImage = finalCtx.makeImage() else {
        throw IconGeneratorError.imageRenderFailed(targetSize)
    }
    return finalImage
}

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let dest = CGImageDestinationCreateWithURL(
        url as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        throw IconGeneratorError.destinationCreationFailed(url)
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw IconGeneratorError.pngWriteFailed(url)
    }
}

func main() throws {
    let scriptURL = URL(fileURLWithPath: #filePath).standardizedFileURL
    let rootURL = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
    let outputURL: URL
    if CommandLine.arguments.count >= 2 {
        outputURL = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    } else {
        outputURL = rootURL.appendingPathComponent("Resources/AppIcon.icns")
    }

    let fm = FileManager.default
    try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    let tempParent = fm.temporaryDirectory
        .appendingPathComponent("MeetingCopilotIcon-\(UUID().uuidString)", isDirectory: true)
    let iconsetURL = tempParent.appendingPathComponent("AppIcon.iconset", isDirectory: true)
    try fm.createDirectory(at: iconsetURL, withIntermediateDirectories: true)
    defer {
        try? fm.removeItem(at: tempParent)
    }

    let master = try renderMasterIcon1024()
    var cache: [Int: CGImage] = [1024: master]

    let specs: [(filename: String, pixels: Int)] = [
        ("icon_16x16.png", 16),
        ("icon_16x16@2x.png", 32),
        ("icon_32x32.png", 32),
        ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128),
        ("icon_128x128@2x.png", 256),
        ("icon_256x256.png", 256),
        ("icon_256x256@2x.png", 512),
        ("icon_512x512.png", 512),
        ("icon_512x512@2x.png", 1024)
    ]

    for spec in specs {
        let img: CGImage
        if let cached = cache[spec.pixels] {
            img = cached
        } else {
            img = try downsampleImage(master, to: spec.pixels)
            cache[spec.pixels] = img
        }
        try writePNG(img, to: iconsetURL.appendingPathComponent(spec.filename))
    }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    proc.arguments = ["-c", "icns", iconsetURL.path, "-o", outputURL.path]
    let errPipe = Pipe()
    proc.standardError = errPipe
    try proc.run()
    proc.waitUntilExit()

    if proc.terminationStatus != 0 {
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let errText = String(data: errData, encoding: .utf8) ?? ""
        throw IconGeneratorError.iconutilFailed(proc.terminationStatus, errText.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    print("✅ Generated \(outputURL.path)")
}

do {
    try main()
} catch {
    FileHandle.standardError.write(Data("❌ \(error)\n".utf8))
    exit(1)
}
