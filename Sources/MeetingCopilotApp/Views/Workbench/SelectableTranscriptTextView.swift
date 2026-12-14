import AppKit
import SwiftUI
import MeetingCopilotCore

/// Lightweight read-only `NSTextView` wrapper supporting arbitrary cross-paragraph drag selection
/// with accurate character-range -> `TranscriptSegment.sequence` mapping and card jump-back highlights.
public struct SelectableTranscriptTextView: NSViewRepresentable {
    public let segments: [TranscriptSegment]
    public let bookmarks: [Bookmark]
    public let sessionStartedAt: Date
    public let transcriptRevision: Int?
    public let preFilteredVisibleSegments: Bool
    public let preferPolished: Bool
    public let searchQuery: String
    public let hasLiveDraft: Bool
    public let isAutoScrollEnabled: Bool
    public let scrollJumpRequest: ScrollJumpRequest?
    public let highlightedSequenceRange: ClosedRange<Int>?
    public let selectionClearToken: Int
    public let onSelectionChanged: @MainActor (TranscriptSelection?) -> Void
    public let onUserScrolledManually: @MainActor () -> Void

    public init(
        segments: [TranscriptSegment],
        bookmarks: [Bookmark],
        sessionStartedAt: Date,
        transcriptRevision: Int? = nil,
        preFilteredVisibleSegments: Bool = false,
        preferPolished: Bool = true,
        searchQuery: String = "",
        hasLiveDraft: Bool = false,
        isAutoScrollEnabled: Bool,
        scrollJumpRequest: ScrollJumpRequest?,
        highlightedSequenceRange: ClosedRange<Int>?,
        selectionClearToken: Int = 0,
        onSelectionChanged: @escaping @MainActor (TranscriptSelection?) -> Void,
        onUserScrolledManually: @escaping @MainActor () -> Void
    ) {
        self.segments = segments
        self.bookmarks = bookmarks
        self.sessionStartedAt = sessionStartedAt
        self.transcriptRevision = transcriptRevision
        self.preFilteredVisibleSegments = preFilteredVisibleSegments
        self.preferPolished = preferPolished
        self.searchQuery = searchQuery
        self.hasLiveDraft = hasLiveDraft
        self.isAutoScrollEnabled = isAutoScrollEnabled
        self.scrollJumpRequest = scrollJumpRequest
        self.highlightedSequenceRange = highlightedSequenceRange
        self.selectionClearToken = selectionClearToken
        self.onSelectionChanged = onSelectionChanged
        self.onUserScrolledManually = onUserScrolledManually
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(
            initialClearToken: selectionClearToken,
            initialAutoScrollEnabled: isAutoScrollEnabled,
            onSelectionChanged: onSelectionChanged,
            onUserScrolledManually: onUserScrolledManually
        )
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: scrollView.contentSize.width,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.selectedTextAttributes = [
            .backgroundColor: NSColor.systemBlue.withAlphaComponent(0.38),
            .foregroundColor: NSColor.white
        ]
        textView.delegate = context.coordinator

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.scrollView = scrollView
        context.coordinator.observeScrollView(scrollView)
        return scrollView
    }

    public static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.stopObservingScrollView()
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.onSelectionChanged = onSelectionChanged
        context.coordinator.onUserScrolledManually = onUserScrolledManually

        guard let textView = context.coordinator.textView,
              let textStorage = textView.textStorage else { return }

        let startedAtEpochSec = Int(sessionStartedAt.timeIntervalSinceReferenceDate)
        let hasUnhandledJump = scrollJumpRequest != nil && scrollJumpRequest?.id != context.coordinator.lastHandledJumpId
        let shouldClearSelection = selectionClearToken != context.coordinator.lastHandledClearToken
        let autoScrollReenabled = isAutoScrollEnabled && !context.coordinator.lastAutoScrollEnabled
        context.coordinator.lastAutoScrollEnabled = isAutoScrollEnabled

        let fastKey = RenderStateKey(
            transcriptRevision: transcriptRevision,
            startedAtEpochSec: startedAtEpochSec,
            preferPolished: preferPolished,
            highlightedSequenceRange: highlightedSequenceRange,
            searchQuery: searchQuery,
            hasLiveDraft: hasLiveDraft,
            bookmarksCount: bookmarks.count,
            lastBookmarkId: bookmarks.last?.id
        )

        let canSkipViaRevision = (transcriptRevision != nil) && (fastKey == context.coordinator.lastRenderKey)

        let hasActiveSelection = !shouldClearSelection
            && (textView.selectedRange().length > 0 || context.coordinator.selectedAnchor != nil)

        if !canSkipViaRevision {
            let visible = preFilteredVisibleSegments ? segments : segments.filter(\.isVisibleInTranscript)
            let structureMetadata = Self.makeStructureMetadata(
                bookmarks: bookmarks,
                startedAtEpochSec: startedAtEpochSec,
                preferPolished: preferPolished,
                highlightedRange: highlightedSequenceRange,
                searchQuery: searchQuery,
                hasLiveDraft: hasLiveDraft
            )

            let updateKind = applyTranscriptUpdate(
                visible: visible,
                structureMetadata: structureMetadata,
                textView: textView,
                textStorage: textStorage,
                scrollView: scrollView,
                coordinator: context.coordinator,
                shouldClearSelection: shouldClearSelection,
                hasUnhandledJump: hasUnhandledJump,
                hasActiveSelection: hasActiveSelection
            )
            context.coordinator.lastRenderKey = fastKey
            context.coordinator.lastStructureMetadata = structureMetadata

            if updateKind != .noChange && isAutoScrollEnabled && !hasUnhandledJump && !hasActiveSelection {
                Self.scrollToBottomProgrammatically(textView: textView, coordinator: context.coordinator)
            } else if updateKind == .noChange && autoScrollReenabled && !hasUnhandledJump {
                Self.scrollToBottomProgrammatically(textView: textView, coordinator: context.coordinator)
            }
        } else if autoScrollReenabled && !hasUnhandledJump {
            Self.scrollToBottomProgrammatically(textView: textView, coordinator: context.coordinator)
        }

        if shouldClearSelection {
            context.coordinator.lastHandledClearToken = selectionClearToken
            context.coordinator.selectedAnchor = nil
            context.coordinator.isProgrammaticUpdate = true
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            context.coordinator.isProgrammaticUpdate = false
        }

        if let jump = scrollJumpRequest, jump.id != context.coordinator.lastHandledJumpId {
            context.coordinator.lastHandledJumpId = jump.id
            if let span = context.coordinator.spans.first(where: {
                $0.segment.sequence >= jump.sequenceStart && $0.segment.sequence <= jump.sequenceEnd
            }) ?? context.coordinator.spans.first(where: { $0.segment.chunkId == jump.chunkId }) {
                context.coordinator.isProgrammaticUpdate = true
                textView.scrollRangeToVisible(span.range)
                context.coordinator.isProgrammaticUpdate = false
            }
        }
    }

    private enum StorageUpdateKind {
        case noChange
        case incrementalAppend
        case incrementalReplace
        case fullRebuild
    }

    private func applyTranscriptUpdate(
        visible: [TranscriptSegment],
        structureMetadata: StructureMetadata,
        textView: NSTextView,
        textStorage: NSTextStorage,
        scrollView: NSScrollView,
        coordinator: Coordinator,
        shouldClearSelection: Bool,
        hasUnhandledJump: Bool,
        hasActiveSelection: Bool
    ) -> StorageUpdateKind {
        let sameStructure = (structureMetadata == coordinator.lastStructureMetadata)
        let rendered = coordinator.renderedSegmentRanges
        let typography = RenderTypography.makeDefault()

        // Fast incremental paths require matching structure metadata and a previously rendered non-placeholder document.
        if sameStructure && !coordinator.isShowingEmptyPlaceholder && !rendered.isEmpty && !visible.isEmpty {
            // Path 1: Incremental tail append (1+ new segments appended strictly after all existing content)
            if visible.count > rendered.count,
               Self.canIncrementallyAppend(
                visible: visible,
                rendered: rendered,
                spans: coordinator.spans,
                maxBookmarkOffsetSec: structureMetadata.maxBookmarkOffsetSec,
                highlightedRange: highlightedSequenceRange,
                preferPolished: preferPolished
               ) {
                let prevSelection = textView.selectedRange()
                let savedOrigin = scrollView.contentView.bounds.origin
                let baseLength = textStorage.length

                let appendBuffer = NSMutableAttributedString()
                let newlineAttr = NSAttributedString(
                    string: "\n",
                    attributes: [
                        .font: typography.bodyFont,
                        .foregroundColor: NSColor.white.withAlphaComponent(0.92),
                        .paragraphStyle: typography.paraStyle
                    ]
                )

                var newSpans: [SegmentCharSpan] = []
                var newRanges: [(chunkId: String, nsRange: NSRange, textHash: Int)] = []
                let tailCount = visible.count - rendered.count
                newSpans.reserveCapacity(tailCount)
                newRanges.reserveCapacity(tailCount)

                appendBuffer.append(newlineAttr)
                for idx in rendered.count..<visible.count {
                    let seg = visible[idx]
                    let segStart = baseLength + appendBuffer.length
                    let segAttr = Self.formatSegmentAttributedString(
                        seg,
                        startedAt: sessionStartedAt,
                        highlightedRange: highlightedSequenceRange,
                        searchQuery: searchQuery,
                        preferPolished: preferPolished,
                        typography: typography
                    )
                    appendBuffer.append(segAttr)
                    let segRange = NSRange(location: segStart, length: segAttr.length)
                    let isHighlighted = highlightedSequenceRange?.contains(seg.sequence) == true
                    let hash = Self.segmentRenderHash(seg, highlighted: isHighlighted, preferPolished: preferPolished)
                    newSpans.append(SegmentCharSpan(range: segRange, segment: seg))
                    newRanges.append((chunkId: seg.chunkId, nsRange: segRange, textHash: hash))
                    if idx < visible.count - 1 {
                        appendBuffer.append(newlineAttr)
                    }
                }

                coordinator.isProgrammaticUpdate = true
                textStorage.beginEditing()
                textStorage.append(appendBuffer)
                textStorage.endEditing()

                coordinator.spans.append(contentsOf: newSpans)
                coordinator.renderedSegmentRanges.append(contentsOf: newRanges)

                let fullLen = textStorage.length
                if shouldClearSelection {
                    coordinator.selectedAnchor = nil
                } else if prevSelection.length > 0 && NSMaxRange(prevSelection) <= fullLen {
                    textView.setSelectedRange(prevSelection)
                } else if let restoredRange = coordinator.resolvedSelectionRange(
                    in: coordinator.spans,
                    text: textStorage.string as NSString
                ) {
                    textView.setSelectedRange(restoredRange)
                }
                coordinator.isProgrammaticUpdate = false

                if (!isAutoScrollEnabled || hasActiveSelection) && !hasUnhandledJump {
                    Self.restoreScrollOriginIfMoved(savedOrigin, in: scrollView, textView: textView, coordinator: coordinator)
                }
                return .incrementalAppend
            }

            // Path 2: Same visible segment count -> zero diff or in-place incremental replace (1 or more segments)
            if visible.count == rendered.count {
                let diffResult = Self.detectSegmentChanges(
                    visible: visible,
                    rendered: rendered,
                    spans: coordinator.spans,
                    highlightedRange: highlightedSequenceRange,
                    preferPolished: preferPolished
                )
                switch diffResult {
                case .noChange:
                    return .noChange
                case .changedIndices(let changes):
                    let allRangesValid = changes.allSatisfy { NSMaxRange(rendered[$0.index].nsRange) <= textStorage.length }
                    if allRangesValid {
                        var adjustedSelection = textView.selectedRange()
                        var selectionOverlapped = false
                        let savedOrigin = scrollView.contentView.bounds.origin

                        coordinator.isProgrammaticUpdate = true
                        textStorage.beginEditing()
                        // Replace in reverse index order so earlier ranges stay valid while mutating.
                        for change in changes.reversed() {
                            let idx = change.index
                            let oldRange = coordinator.renderedSegmentRanges[idx].nsRange
                            let updatedSeg = visible[idx]
                            let replacementAttr = Self.formatSegmentAttributedString(
                                updatedSeg,
                                startedAt: sessionStartedAt,
                                highlightedRange: highlightedSequenceRange,
                                searchQuery: searchQuery,
                                preferPolished: preferPolished,
                                typography: typography
                            )
                            let newRange = NSRange(location: oldRange.location, length: replacementAttr.length)
                            let delta = replacementAttr.length - oldRange.length

                            textStorage.replaceCharacters(in: oldRange, with: replacementAttr)

                            coordinator.renderedSegmentRanges[idx] = (
                                chunkId: updatedSeg.chunkId,
                                nsRange: newRange,
                                textHash: change.newHash
                            )
                            coordinator.spans[idx] = SegmentCharSpan(range: newRange, segment: updatedSeg)
                            if delta != 0 && (idx + 1) < coordinator.renderedSegmentRanges.count {
                                for j in (idx + 1)..<coordinator.renderedSegmentRanges.count {
                                    coordinator.renderedSegmentRanges[j].nsRange.location += delta
                                    coordinator.spans[j].range.location += delta
                                }
                            }

                            if adjustedSelection.length > 0 && !selectionOverlapped {
                                if adjustedSelection.location >= NSMaxRange(oldRange) {
                                    adjustedSelection.location = max(0, adjustedSelection.location + delta)
                                } else if NSMaxRange(adjustedSelection) > oldRange.location {
                                    selectionOverlapped = true
                                }
                            }
                        }
                        textStorage.endEditing()

                        let fullLen = textStorage.length
                        let hadSelection = hasActiveSelection || coordinator.selectedAnchor != nil
                        var shouldSyncSelectionUpstream = false
                        if shouldClearSelection {
                            coordinator.selectedAnchor = nil
                        } else if adjustedSelection.length > 0 && !selectionOverlapped && NSMaxRange(adjustedSelection) <= fullLen {
                            textView.setSelectedRange(adjustedSelection)
                            coordinator.refreshSelectionAnchor(for: adjustedSelection, text: textStorage.string as NSString)
                        } else if let restoredRange = coordinator.resolvedSelectionRange(
                            in: coordinator.spans,
                            text: textStorage.string as NSString
                        ) {
                            textView.setSelectedRange(restoredRange)
                            shouldSyncSelectionUpstream = true
                        } else if hadSelection {
                            textView.setSelectedRange(NSRange(location: 0, length: 0))
                            coordinator.selectedAnchor = nil
                            shouldSyncSelectionUpstream = true
                        }
                        coordinator.isProgrammaticUpdate = false
                        if shouldSyncSelectionUpstream {
                            coordinator.syncSelectionToUpstream(textView: textView)
                        }

                        if (!isAutoScrollEnabled || hasActiveSelection) && !hasUnhandledJump {
                            Self.restoreScrollOriginIfMoved(savedOrigin, in: scrollView, textView: textView, coordinator: coordinator)
                        }
                        return .incrementalReplace
                    }
                case .requiresFullRebuild:
                    break
                }
            }
        } else if sameStructure && coordinator.isShowingEmptyPlaceholder && visible.isEmpty && bookmarks.isEmpty {
            return .noChange
        }

        // Fallback: Full rebuild (session switch, bookmarks/highlight/search/draft change, refinement, out-of-order insert)
        let previousStartedAt = coordinator.lastStructureMetadata?.startedAtEpochSec
        let savedOrigin = scrollView.contentView.bounds.origin
        let (attributed, spans, renderedRanges, isEmptyPlaceholder) = Self.buildAttributedTranscript(
            segments: visible,
            bookmarks: bookmarks,
            startedAt: sessionStartedAt,
            highlightedRange: highlightedSequenceRange,
            searchQuery: searchQuery,
            preferPolished: preferPolished,
            typography: typography
        )

        coordinator.isProgrammaticUpdate = true
        coordinator.spans = spans
        coordinator.renderedSegmentRanges = renderedRanges
        coordinator.isShowingEmptyPlaceholder = isEmptyPlaceholder

        textStorage.beginEditing()
        textStorage.setAttributedString(attributed)
        textStorage.endEditing()

        let hadSelection = hasActiveSelection || coordinator.selectedAnchor != nil
        var shouldSyncSelectionUpstream = false
        if shouldClearSelection {
            coordinator.selectedAnchor = nil
        } else if let restoredRange = coordinator.resolvedSelectionRange(
            in: spans,
            text: attributed.string as NSString
        ) {
            textView.setSelectedRange(restoredRange)
            shouldSyncSelectionUpstream = true
        } else if hadSelection {
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            coordinator.selectedAnchor = nil
            shouldSyncSelectionUpstream = true
        }
        coordinator.isProgrammaticUpdate = false
        if shouldSyncSelectionUpstream {
            coordinator.syncSelectionToUpstream(textView: textView)
        }

        if (!isAutoScrollEnabled || hasActiveSelection) && !hasUnhandledJump && previousStartedAt == structureMetadata.startedAtEpochSec {
            Self.restoreScrollOriginIfMoved(savedOrigin, in: scrollView, textView: textView, coordinator: coordinator)
        }
        return .fullRebuild
    }

    private static func scrollToBottomProgrammatically(textView: NSTextView, coordinator: Coordinator) {
        coordinator.isProgrammaticUpdate = true
        textView.scrollToEndOfDocument(nil)
        coordinator.isProgrammaticUpdate = false
    }

    private static func restoreScrollOriginIfMoved(
        _ origin: NSPoint,
        in scrollView: NSScrollView,
        textView: NSTextView,
        coordinator: Coordinator
    ) {
        let currentOrigin = scrollView.contentView.bounds.origin
        guard abs(currentOrigin.y - origin.y) > 0.5 || abs(currentOrigin.x - origin.x) > 0.5 else {
            return
        }
        if let layoutManager = textView.layoutManager, let textContainer = textView.textContainer {
            layoutManager.ensureLayout(for: textContainer)
        }
        let docHeight = scrollView.documentView?.frame.height ?? textView.frame.height
        let maxY = max(0, docHeight - scrollView.contentView.bounds.height)
        let clampedOrigin = NSPoint(x: origin.x, y: max(0, min(origin.y, maxY)))
        coordinator.isProgrammaticUpdate = true
        scrollView.contentView.scroll(to: clampedOrigin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        coordinator.isProgrammaticUpdate = false
    }

    fileprivate struct RenderStateKey: Equatable {
        let transcriptRevision: Int?
        let startedAtEpochSec: Int
        let preferPolished: Bool
        let highlightedSequenceRange: ClosedRange<Int>?
        let searchQuery: String
        let hasLiveDraft: Bool
        let bookmarksCount: Int
        let lastBookmarkId: String?
    }

    fileprivate struct StructureMetadata: Equatable {
        let startedAtEpochSec: Int
        let preferPolished: Bool
        let highlightedSequenceRange: ClosedRange<Int>?
        let searchQuery: String
        let hasLiveDraft: Bool
        let bookmarkSignature: Int
        let maxBookmarkOffsetSec: Double?
    }

    private struct RenderTypography {
        let paraStyle: NSMutableParagraphStyle
        let timeFont: NSFont
        let speakerFont: NSFont
        let bodyFont: NSFont
        let bookmarkFont: NSFont

        static func makeDefault() -> RenderTypography {
            let paraStyle = NSMutableParagraphStyle()
            paraStyle.lineSpacing = 3
            paraStyle.paragraphSpacing = 6
            return RenderTypography(
                paraStyle: paraStyle,
                timeFont: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
                speakerFont: NSFont.systemFont(ofSize: 10.5, weight: .bold),
                bodyFont: NSFont.systemFont(ofSize: 12, weight: .regular),
                bookmarkFont: NSFont.systemFont(ofSize: 11, weight: .semibold)
            )
        }
    }

    fileprivate struct SegmentCharSpan {
        var range: NSRange
        var segment: TranscriptSegment
    }

    private enum SegmentChangeDetection {
        case noChange
        case changedIndices([(index: Int, newHash: Int)])
        case requiresFullRebuild
    }

    private enum TimelineEntry {
        case segment(TranscriptSegment)
        case bookmark(Bookmark)

        var offsetSec: Double {
            switch self {
            case .segment(let s): return s.startOffsetSec
            case .bookmark(let b): return b.offsetSec
            }
        }

        var tieBreaker: Int {
            switch self {
            case .segment(let s): return s.sequence * 2
            case .bookmark: return Int.max
            }
        }
    }

    private static func makeStructureMetadata(
        bookmarks: [Bookmark],
        startedAtEpochSec: Int,
        preferPolished: Bool,
        highlightedRange: ClosedRange<Int>?,
        searchQuery: String,
        hasLiveDraft: Bool
    ) -> StructureMetadata {
        var hasher = Hasher()
        hasher.combine(bookmarks.count)
        var maxOffset: Double?
        for bm in bookmarks {
            hasher.combine(bm.id)
            hasher.combine(bm.offsetSec.bitPattern)
            hasher.combine(bm.note)
            if let existing = maxOffset {
                if bm.offsetSec > existing {
                    maxOffset = bm.offsetSec
                }
            } else {
                maxOffset = bm.offsetSec
            }
        }
        return StructureMetadata(
            startedAtEpochSec: startedAtEpochSec,
            preferPolished: preferPolished,
            highlightedSequenceRange: highlightedRange,
            searchQuery: searchQuery,
            hasLiveDraft: hasLiveDraft,
            bookmarkSignature: hasher.finalize(),
            maxBookmarkOffsetSec: maxOffset
        )
    }

    private static func segmentRenderHash(_ seg: TranscriptSegment, highlighted: Bool, preferPolished: Bool) -> Int {
        var hasher = Hasher()
        hasher.combine(seg.chunkId)
        hasher.combine(seg.sequence)
        hasher.combine(seg.speaker)
        hasher.combine(seg.speakerLabel)
        hasher.combine(seg.startOffsetSec.bitPattern)
        hasher.combine(seg.status)
        hasher.combine(seg.displayText(preferPolished: preferPolished))
        hasher.combine(preferPolished)
        hasher.combine(highlighted)
        return hasher.finalize()
    }

    private static func segmentComesBefore(_ lhs: TranscriptSegment, _ rhs: TranscriptSegment) -> Bool {
        if abs(lhs.startOffsetSec - rhs.startOffsetSec) > 0.001 {
            return lhs.startOffsetSec < rhs.startOffsetSec
        }
        if lhs.sequence != rhs.sequence {
            return lhs.sequence < rhs.sequence
        }
        return lhs.chunkId < rhs.chunkId
    }

    private static func canIncrementallyAppend(
        visible: [TranscriptSegment],
        rendered: [(chunkId: String, nsRange: NSRange, textHash: Int)],
        spans: [SegmentCharSpan],
        maxBookmarkOffsetSec: Double?,
        highlightedRange: ClosedRange<Int>?,
        preferPolished: Bool
    ) -> Bool {
        guard rendered.count == spans.count, !rendered.isEmpty, visible.count > rendered.count else {
            return false
        }
        // Verify existing rendered prefix is completely unchanged
        for idx in 0..<rendered.count {
            let seg = visible[idx]
            guard seg.chunkId == rendered[idx].chunkId else { return false }
            let isHighlighted = highlightedRange?.contains(seg.sequence) == true
            if segmentRenderHash(seg, highlighted: isHighlighted, preferPolished: preferPolished) != rendered[idx].textHash {
                return false
            }
        }
        // Verify all appended tail segments are strictly ordered after existing content and all bookmarks
        var prevSeg = spans[spans.count - 1].segment
        for idx in rendered.count..<visible.count {
            let nextSeg = visible[idx]
            guard nextSeg.chunkId != prevSeg.chunkId, !segmentComesBefore(nextSeg, prevSeg) else {
                return false
            }
            if let maxBmOffset = maxBookmarkOffsetSec, nextSeg.startOffsetSec <= maxBmOffset + 0.001 {
                return false
            }
            prevSeg = nextSeg
        }
        return true
    }

    private static func detectSegmentChanges(
        visible: [TranscriptSegment],
        rendered: [(chunkId: String, nsRange: NSRange, textHash: Int)],
        spans: [SegmentCharSpan],
        highlightedRange: ClosedRange<Int>?,
        preferPolished: Bool
    ) -> SegmentChangeDetection {
        guard visible.count == rendered.count, rendered.count == spans.count else {
            return .requiresFullRebuild
        }
        var changes: [(index: Int, newHash: Int)] = []
        for idx in 0..<visible.count {
            let seg = visible[idx]
            guard seg.chunkId == rendered[idx].chunkId else {
                return .requiresFullRebuild
            }
            let isHighlighted = highlightedRange?.contains(seg.sequence) == true
            let hash = segmentRenderHash(seg, highlighted: isHighlighted, preferPolished: preferPolished)
            if hash != rendered[idx].textHash {
                let oldSeg = spans[idx].segment
                if abs(seg.startOffsetSec - oldSeg.startOffsetSec) > 0.001 || seg.sequence != oldSeg.sequence {
                    return .requiresFullRebuild
                }
                changes.append((index: idx, newHash: hash))
            }
        }
        if changes.isEmpty {
            return .noChange
        }
        return .changedIndices(changes)
    }

    private static func formatSegmentAttributedString(
        _ seg: TranscriptSegment,
        startedAt: Date,
        highlightedRange: ClosedRange<Int>?,
        searchQuery: String,
        preferPolished: Bool,
        typography: RenderTypography
    ) -> NSAttributedString {
        let clock = MeetingCoding.formatClockTime(startedAt: startedAt, offsetSec: seg.startOffsetSec)
        let speakerColor = SpeakerVisualStyle.nsColor(track: seg.speaker, speakerLabel: seg.speakerLabel)
        let isHighlighted = highlightedRange?.contains(seg.sequence) == true
        let bgColor: NSColor? = isHighlighted ? NSColor.systemOrange.withAlphaComponent(0.24) : nil

        var timeAttrs: [NSAttributedString.Key: Any] = [
            .font: typography.timeFont,
            .foregroundColor: NSColor.white.withAlphaComponent(0.45),
            .paragraphStyle: typography.paraStyle
        ]
        var speakerAttrs: [NSAttributedString.Key: Any] = [
            .font: typography.speakerFont,
            .foregroundColor: speakerColor,
            .paragraphStyle: typography.paraStyle
        ]
        var bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: typography.bodyFont,
            .foregroundColor: NSColor.white.withAlphaComponent(0.92),
            .paragraphStyle: typography.paraStyle
        ]
        if let bgColor {
            timeAttrs[.backgroundColor] = bgColor
            speakerAttrs[.backgroundColor] = bgColor
            bodyAttrs[.backgroundColor] = bgColor
        }

        let clean = seg.displayText(preferPolished: preferPolished).trimmingCharacters(in: .whitespacesAndNewlines)
        let out = NSMutableAttributedString()
        out.append(NSAttributedString(string: "[\(clock)] ", attributes: timeAttrs))
        out.append(NSAttributedString(string: "\(seg.effectiveSpeakerDisplayName)：", attributes: speakerAttrs))
        let bodyStart = out.length
        out.append(NSAttributedString(string: clean, attributes: bodyAttrs))

        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty {
            let nsClean = clean as NSString
            let matchBg = NSColor.systemYellow.withAlphaComponent(0.36)
            var searchStart = 0
            while searchStart < nsClean.length {
                let remaining = NSRange(location: searchStart, length: nsClean.length - searchStart)
                let found = nsClean.range(of: trimmedQuery, options: [.caseInsensitive, .diacriticInsensitive], range: remaining)
                if found.location == NSNotFound || found.length == 0 {
                    break
                }
                let attrRange = NSRange(location: bodyStart + found.location, length: found.length)
                out.addAttribute(.backgroundColor, value: matchBg, range: attrRange)
                searchStart = NSMaxRange(found)
            }
        }
        return out
    }

    private static func buildAttributedTranscript(
        segments: [TranscriptSegment],
        bookmarks: [Bookmark],
        startedAt: Date,
        highlightedRange: ClosedRange<Int>?,
        searchQuery: String,
        preferPolished: Bool,
        typography: RenderTypography
    ) -> (NSAttributedString, [SegmentCharSpan], [(chunkId: String, nsRange: NSRange, textHash: Int)], Bool) {
        let result = NSMutableAttributedString()
        var spans: [SegmentCharSpan] = []
        var renderedRanges: [(chunkId: String, nsRange: NSRange, textHash: Int)] = []

        var timeline: [TimelineEntry] = segments.map { .segment($0) }
        timeline.append(contentsOf: bookmarks.map { .bookmark($0) })
        timeline.sort { lhs, rhs in
            if abs(lhs.offsetSec - rhs.offsetSec) > 0.001 {
                return lhs.offsetSec < rhs.offsetSec
            }
            return lhs.tieBreaker < rhs.tieBreaker
        }

        if timeline.isEmpty {
            let empty = NSAttributedString(
                string: "开始录制后，可在此直接跨段拖选任意文字并一键提问或直抛 Agent。",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5),
                    .foregroundColor: NSColor.white.withAlphaComponent(0.45),
                    .paragraphStyle: typography.paraStyle
                ]
            )
            return (empty, [], [], true)
        }

        spans.reserveCapacity(segments.count)
        renderedRanges.reserveCapacity(segments.count)

        let newlineAttr = NSAttributedString(
            string: "\n",
            attributes: [
                .font: typography.bodyFont,
                .foregroundColor: NSColor.white.withAlphaComponent(0.92),
                .paragraphStyle: typography.paraStyle
            ]
        )

        for (idx, item) in timeline.enumerated() {
            let startLoc = result.length
            let hasMore = (idx < timeline.count - 1)

            switch item {
            case .segment(let seg):
                let segAttr = formatSegmentAttributedString(
                    seg,
                    startedAt: startedAt,
                    highlightedRange: highlightedRange,
                    searchQuery: searchQuery,
                    preferPolished: preferPolished,
                    typography: typography
                )
                result.append(segAttr)
                let segRange = NSRange(location: startLoc, length: segAttr.length)
                let isHighlighted = highlightedRange?.contains(seg.sequence) == true
                let hash = segmentRenderHash(seg, highlighted: isHighlighted, preferPolished: preferPolished)
                spans.append(SegmentCharSpan(range: segRange, segment: seg))
                renderedRanges.append((chunkId: seg.chunkId, nsRange: segRange, textHash: hash))
                if hasMore {
                    result.append(newlineAttr)
                }

            case .bookmark(let bm):
                let clock = MeetingCoding.formatClockTime(startedAt: startedAt, offsetSec: bm.offsetSec)
                let bmAttrs: [NSAttributedString.Key: Any] = [
                    .font: typography.bookmarkFont,
                    .foregroundColor: NSColor.systemYellow,
                    .backgroundColor: NSColor.systemYellow.withAlphaComponent(0.12),
                    .paragraphStyle: typography.paraStyle
                ]
                let suffix = hasMore ? "\n" : ""
                result.append(NSAttributedString(
                    string: "🔖 [\(clock)] \(bm.note)\(suffix)",
                    attributes: bmAttrs
                ))
            }
        }

        return (result, spans, renderedRanges, false)
    }

    fileprivate struct SelectionAnchor: Equatable {
        let startChunkId: String
        let startLocalOffset: Int
        let endChunkId: String
        let endLocalOffset: Int
        let length: Int
        let selectedText: String
    }

    @MainActor
    public final class Coordinator: NSObject, NSTextViewDelegate {
        weak var textView: NSTextView?
        weak var scrollView: NSScrollView?
        fileprivate var spans: [SegmentCharSpan] = []
        var renderedSegmentRanges: [(chunkId: String, nsRange: NSRange, textHash: Int)] = []
        fileprivate var selectedAnchor: SelectionAnchor?
        fileprivate var lastRenderKey: RenderStateKey?
        fileprivate var lastStructureMetadata: StructureMetadata?
        var isShowingEmptyPlaceholder: Bool = false
        var lastHandledJumpId: UUID?
        var lastHandledClearToken: Int
        var lastAutoScrollEnabled: Bool
        var isProgrammaticUpdate: Bool = false
        var onSelectionChanged: @MainActor (TranscriptSelection?) -> Void
        var onUserScrolledManually: @MainActor () -> Void
        private var liveScrollObserver: NSObjectProtocol?
        private var boundsDidChangeObserver: NSObjectProtocol?

        init(
            initialClearToken: Int,
            initialAutoScrollEnabled: Bool,
            onSelectionChanged: @escaping @MainActor (TranscriptSelection?) -> Void,
            onUserScrolledManually: @escaping @MainActor () -> Void
        ) {
            self.lastHandledClearToken = initialClearToken
            self.lastAutoScrollEnabled = initialAutoScrollEnabled
            self.onSelectionChanged = onSelectionChanged
            self.onUserScrolledManually = onUserScrolledManually
        }

        fileprivate func resolvedSelectionRange(in newSpans: [SegmentCharSpan], text: NSString) -> NSRange? {
            let maxLength = text.length
            guard let anchor = selectedAnchor, maxLength > 0, !anchor.selectedText.isEmpty else { return nil }
            guard let startSpan = newSpans.first(where: { $0.segment.chunkId == anchor.startChunkId }) else {
                return nil
            }
            let endSpan: SegmentCharSpan
            if anchor.endChunkId == anchor.startChunkId {
                endSpan = startSpan
            } else if let foundEnd = newSpans.first(where: { $0.segment.chunkId == anchor.endChunkId }) {
                endSpan = foundEnd
            } else {
                return nil
            }

            let scopeStart = startSpan.range.location
            let scopeEnd = min(maxLength, NSMaxRange(endSpan.range))
            guard scopeEnd > scopeStart else { return nil }
            let searchScope = NSRange(location: scopeStart, length: scopeEnd - scopeStart)

            // Fast path: if the previous local offsets still yield the exact same selected text, reuse them.
            let clampedStartOffset = max(0, min(anchor.startLocalOffset, startSpan.range.length))
            let candidateStart = min(maxLength, startSpan.range.location + clampedStartOffset)
            let clampedEndOffset = max(0, min(anchor.endLocalOffset, endSpan.range.length))
            let candidateEnd = min(maxLength, endSpan.range.location + clampedEndOffset)
            if candidateEnd > candidateStart, candidateEnd <= maxLength {
                let candidateRange = NSRange(location: candidateStart, length: candidateEnd - candidateStart)
                if text.substring(with: candidateRange) == anchor.selectedText {
                    return candidateRange
                }
            }

            // Fallback: locate the exact previously selected substring within the same span scope,
            // preferring the match closest to the original local start offset.
            var bestRange: NSRange?
            var bestDistance = Int.max
            var cursor = searchScope.location
            while cursor < scopeEnd {
                let remaining = NSRange(location: cursor, length: scopeEnd - cursor)
                let match = text.range(of: anchor.selectedText, options: [], range: remaining)
                guard match.location != NSNotFound, match.length > 0 else { break }
                let matchLocalStart = match.location - startSpan.range.location
                let distance = abs(matchLocalStart - anchor.startLocalOffset)
                if distance < bestDistance {
                    bestDistance = distance
                    bestRange = match
                }
                cursor = match.location + max(1, match.length)
            }
            return bestRange
        }

        fileprivate func refreshSelectionAnchor(for range: NSRange, text: NSString) {
            guard range.length > 0, NSMaxRange(range) <= text.length else {
                selectedAnchor = nil
                return
            }
            let rawExact = text.substring(with: range)
            let intersectingSpans = spans.filter { span in
                NSIntersectionRange(span.range, range).length > 0
            }
            if let firstSpan = intersectingSpans.first, let lastSpan = intersectingSpans.last {
                let rangeStart = range.location
                let rangeEnd = NSMaxRange(range)
                let startLocalOffset = max(0, min(firstSpan.range.length, rangeStart - firstSpan.range.location))
                let endLocalOffset = max(0, min(lastSpan.range.length, rangeEnd - lastSpan.range.location))
                selectedAnchor = SelectionAnchor(
                    startChunkId: firstSpan.segment.chunkId,
                    startLocalOffset: startLocalOffset,
                    endChunkId: lastSpan.segment.chunkId,
                    endLocalOffset: endLocalOffset,
                    length: range.length,
                    selectedText: rawExact
                )
            } else {
                selectedAnchor = nil
            }
        }

        fileprivate func syncSelectionToUpstream(textView: NSTextView) {
            let range = textView.selectedRange()
            guard range.length > 0 else {
                selectedAnchor = nil
                onSelectionChanged(nil)
                return
            }

            let nsText = textView.string as NSString
            guard NSMaxRange(range) <= nsText.length else {
                selectedAnchor = nil
                onSelectionChanged(nil)
                return
            }
            let rawExact = nsText.substring(with: range)
            let rawSelected = rawExact.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawSelected.isEmpty else {
                selectedAnchor = nil
                onSelectionChanged(nil)
                return
            }

            let intersectingSpans = spans.filter { span in
                NSIntersectionRange(span.range, range).length > 0
            }
            if let firstSpan = intersectingSpans.first, let lastSpan = intersectingSpans.last {
                let rangeStart = range.location
                let rangeEnd = NSMaxRange(range)
                let startLocalOffset = max(0, min(firstSpan.range.length, rangeStart - firstSpan.range.location))
                let endLocalOffset = max(0, min(lastSpan.range.length, rangeEnd - lastSpan.range.location))
                selectedAnchor = SelectionAnchor(
                    startChunkId: firstSpan.segment.chunkId,
                    startLocalOffset: startLocalOffset,
                    endChunkId: lastSpan.segment.chunkId,
                    endLocalOffset: endLocalOffset,
                    length: range.length,
                    selectedText: rawExact
                )
            } else {
                selectedAnchor = nil
            }

            let matchingSegments = intersectingSpans.map(\.segment)
            if let selection = TranscriptSelection.from(segments: matchingSegments, selectedText: rawSelected) {
                onSelectionChanged(selection)
            } else if let nearest = spans.min(by: {
                abs($0.range.location - range.location) < abs($1.range.location - range.location)
            })?.segment {
                let selection = TranscriptSelection(
                    selectedText: rawSelected,
                    sequenceStart: nearest.sequence,
                    sequenceEnd: nearest.sequence,
                    startOffsetSec: nearest.startOffsetSec,
                    endOffsetSec: nearest.endOffsetSec,
                    speakers: [nearest.speaker]
                )
                onSelectionChanged(selection)
            }
        }

        func stopObservingScrollView() {
            if let observer = liveScrollObserver {
                NotificationCenter.default.removeObserver(observer)
                liveScrollObserver = nil
            }
            if let observer = boundsDidChangeObserver {
                NotificationCenter.default.removeObserver(observer)
                boundsDidChangeObserver = nil
            }
        }

        func observeScrollView(_ scrollView: NSScrollView) {
            stopObservingScrollView()
            scrollView.contentView.postsBoundsChangedNotifications = true
            liveScrollObserver = NotificationCenter.default.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isProgrammaticUpdate else { return }
                    if self.lastAutoScrollEnabled {
                        self.lastAutoScrollEnabled = false
                        self.onUserScrolledManually()
                    }
                }
            }
            boundsDidChangeObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleContentViewBoundsDidChange()
                }
            }
        }

        private func handleContentViewBoundsDidChange() {
            guard !isProgrammaticUpdate,
                  lastAutoScrollEnabled,
                  let scrollView,
                  let docView = scrollView.documentView else { return }
            let visibleRect = scrollView.contentView.documentVisibleRect
            let docHeight = docView.bounds.height
            guard docHeight > visibleRect.height + 12 else { return }
            let distanceFromBottom: CGFloat = docView.isFlipped
                ? max(0, docHeight - visibleRect.maxY)
                : max(0, visibleRect.minY)
            if distanceFromBottom > 24 {
                lastAutoScrollEnabled = false
                onUserScrolledManually()
            }
        }

        public func textViewDidChangeSelection(_ notification: Notification) {
            guard !isProgrammaticUpdate, let textView else { return }
            syncSelectionToUpstream(textView: textView)
        }
    }
}
