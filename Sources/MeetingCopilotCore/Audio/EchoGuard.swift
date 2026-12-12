import Foundation
import CoreAudio

public enum AudioOutputRouteKind: String, Sendable, Equatable {
    case builtInSpeaker = "built_in_speaker"
    case headphonesOrExternal = "headphones_or_external"
    case unknown = "unknown"
}

public struct EchoGuard: Sendable {
    public let toleranceSec: Double
    public let similarityThreshold: Double

    public init(toleranceSec: Double = 2.5, similarityThreshold: Double = 0.72) {
        self.toleranceSec = toleranceSec
        self.similarityThreshold = similarityThreshold
    }

    // MARK: - Hardware Output Inspection

    public static func detectDefaultOutputRoute() -> AudioOutputRouteKind {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            return .unknown
        }

        var transportType: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let transportStatus = AudioObjectGetPropertyData(
            deviceID,
            &transportAddr,
            0,
            nil,
            &transportSize,
            &transportType
        )
        guard transportStatus == noErr else {
            return .unknown
        }

        if transportType == kAudioDeviceTransportTypeBuiltIn {
            // Distinguish MacBook internal speakers ('ispk') from 3.5mm wired headphones ('hdpn').
            var dataSource: UInt32 = 0
            var dsSize = UInt32(MemoryLayout<UInt32>.size)
            var dsAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectGetPropertyData(deviceID, &dsAddr, 0, nil, &dsSize, &dataSource) == noErr {
                let headphonesFourCC: UInt32 = 0x6864706E // 'hdpn'
                if dataSource == headphonesFourCC {
                    return .headphonesOrExternal
                }
            }
            return .builtInSpeaker
        }

        return .headphonesOrExternal
    }

    public static func defaultOutputDeviceName() -> String {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != kAudioObjectUnknown else {
            return "未知输出设备"
        }

        var name: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafeMutablePointer(to: &name) { ptr in
            AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, ptr)
        }
        if status == noErr, let cfName = name?.takeRetainedValue() {
            return cfName as String
        }
        return "默认音频设备"
    }

    public static func shouldApplyEchoSuppression(
        mode: EchoGuardMode,
        route: AudioOutputRouteKind = detectDefaultOutputRoute()
    ) -> Bool {
        switch mode {
        case .off: return false
        case .on: return true
        case .auto: return route == .builtInSpeaker
        }
    }

    // MARK: - Text Normalization & Bigram Dice Similarity (CJK + English)

    public static func normalize(_ text: String) -> String {
        let folded = text
            .folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(folded.unicodeScalars.count)
        for scalar in folded.unicodeScalars {
            if CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar) {
                scalars.append(scalar)
            }
        }
        return String(String.UnicodeScalarView(scalars))
    }

    public static func bigramDiceSimilarity(_ a: String, _ b: String) -> Double {
        let normA = normalize(a)
        let normB = normalize(b)
        guard !normA.isEmpty, !normB.isEmpty else { return 0.0 }
        if normA == normB { return 1.0 }

        let charsA = Array(normA)
        let charsB = Array(normB)
        if charsA.count < 2 || charsB.count < 2 {
            return normA == normB ? 1.0 : 0.0
        }

        var bagA: [String: Int] = [:]
        bagA.reserveCapacity(charsA.count - 1)
        for i in 0..<(charsA.count - 1) {
            let bigram = String([charsA[i], charsA[i + 1]])
            bagA[bigram, default: 0] += 1
        }

        var bagB: [String: Int] = [:]
        bagB.reserveCapacity(charsB.count - 1)
        for i in 0..<(charsB.count - 1) {
            let bigram = String([charsB[i], charsB[i + 1]])
            bagB[bigram, default: 0] += 1
        }

        var intersection = 0
        for (gram, countA) in bagA {
            if let countB = bagB[gram] {
                intersection += min(countA, countB)
            }
        }

        let totalBigrams = (charsA.count - 1) + (charsB.count - 1)
        return (2.0 * Double(intersection)) / Double(totalBigrams)
    }

    public func timeWindowsOverlap(
        startA: Double,
        endA: Double,
        startB: Double,
        endB: Double
    ) -> Bool {
        (startA - toleranceSec) <= endB && (endA + toleranceSec) >= startB
    }

    /// Returns true if a `me` (microphone) segment is likely speaker bleed from overlapping `remote` (system audio) segments.
    public func shouldSuppressMeSegment(
        _ candidate: TranscriptSegment,
        against remoteSegments: [TranscriptSegment]
    ) -> Bool {
        isEchoOfRemote(candidate: candidate, remoteSegments: remoteSegments)
    }

    /// Returns true if a `me` (microphone) segment is likely speaker bleed from overlapping `remote` (system audio) segments.
    public func isEchoOfRemote(
        candidate: TranscriptSegment,
        remoteSegments: [TranscriptSegment]
    ) -> Bool {
        guard candidate.speaker == .me else { return false }
        let normMe = Self.normalize(candidate.text)
        guard normMe.count >= 2 else { return false }

        let overlappingRemotes = remoteSegments.filter { remote in
            remote.speaker == .remote
                && remote.status == .done
                && !remote.text.isEmpty
                && timeWindowsOverlap(
                    startA: candidate.startOffsetSec,
                    endA: candidate.endOffsetSec,
                    startB: remote.startOffsetSec,
                    endB: remote.endOffsetSec
                )
        }

        guard !overlappingRemotes.isEmpty else { return false }

        for remote in overlappingRemotes {
            if matchesEchoText(normMe: normMe, remoteRaw: remote.text) {
                return true
            }
        }

        // Also test combined overlapping remote utterances in case mic chunk bridged two consecutive remote chunks.
        if overlappingRemotes.count > 1 {
            let combinedRemote = overlappingRemotes
                .sorted { $0.startOffsetSec < $1.startOffsetSec }
                .map(\.text)
                .joined(separator: " ")
            if matchesEchoText(normMe: normMe, remoteRaw: combinedRemote) {
                return true
            }
        }

        return false
    }

    private func matchesEchoText(normMe: String, remoteRaw: String) -> Bool {
        let normRemote = Self.normalize(remoteRaw)
        guard !normRemote.isEmpty else { return false }

        let dice = Self.bigramDiceSimilarity(normMe, normRemote)
        if dice >= similarityThreshold {
            return true
        }

        // Partial bleed containment: mic often captures a shorter slice of louder remote audio.
        if normMe.count >= 6 && normRemote.contains(normMe) {
            return true
        }

        return false
    }
}
