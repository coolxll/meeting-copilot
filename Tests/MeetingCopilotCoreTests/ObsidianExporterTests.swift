import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("ObsidianExporter")
struct ObsidianExporterTests {
    @Test("Renders frontmatter + collapsed callout and atomically replaces existing file")
    func rendersAndAtomicallyExports() throws {
        let vaultDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-obsidian-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vaultDir) }

        let started = Date(timeIntervalSince1970: 1_765_464_600)
        let meta = SessionMetadata(
            sessionId: "20261211-225000_architecture-review",
            title: "Architecture Review",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "doubao",
            startedAt: started,
            endedAt: started.addingTimeInterval(1800),
            status: .ended
        )

        let segments = [
            TranscriptSegment(
                chunkId: "00001_remote",
                sequence: 1,
                speaker: .remote,
                startOffsetSec: 12,
                endOffsetSec: 20,
                audioFile: "chunks/00001_remote.m4a",
                status: .done,
                text: "我们需要评估双写一致性。"
            ),
            TranscriptSegment(
                chunkId: "00002_me",
                sequence: 2,
                speaker: .me,
                startOffsetSec: 13,
                endOffsetSec: 20,
                audioFile: "chunks/00002_me.m4a",
                status: .done,
                text: "我们需要评估双写一致性",
                echoSuppressed: true
            )
        ]

        let bookmarks = [
            Bookmark(id: "bm_01", offsetSec: 18, note: "双写一致性边界")
        ]

        let session = LoadedSession(
            metadata: meta,
            segments: segments,
            bookmarks: bookmarks,
            directoryURL: vaultDir
        )

        let exporter = ObsidianExporter()
        let out1 = try exporter.export(session: session, summary: "- 决定采用 Outbox 模式保障最终一致性。", toDirectory: vaultDir)
        let content1 = try String(contentsOf: out1, encoding: .utf8)

        #expect(content1.contains("type: meeting"))
        #expect(content1.contains("session_id: \"20261211-225000_architecture-review\""))
        #expect(content1.contains("duration_min: 30"))
        #expect(content1.contains("> [!quote]- 完整逐字稿（点击展开）"))
        #expect(content1.contains("双写一致性边界"))
        #expect(content1.contains("Outbox 模式"))
        // Echo-suppressed "我" segment must not appear in the exported transcript callout
        #expect(!content1.contains("我**：我们需要评估双写一致性"))

        // Default re-export preserves existing note and writes a non-clobbering sibling (-2.md)
        let out2 = try exporter.export(session: session, summary: "- 再次导出版本。", toDirectory: vaultDir)
        #expect(out1 != out2)
        #expect(out2.lastPathComponent == "20261211-225000_architecture-review-2.md")
        let preservedOriginal = try String(contentsOf: out1, encoding: .utf8)
        #expect(preservedOriginal.contains("Outbox 模式"))
        let content2 = try String(contentsOf: out2, encoding: .utf8)
        #expect(content2.contains("再次导出版本"))

        // Explicit overwriteExisting: true atomically replaces target without leaving .tmp files
        let out3 = try exporter.export(session: session, summary: "- 更新后的终稿纪要。", toDirectory: vaultDir, overwriteExisting: true)
        #expect(out1 == out3)
        let content3 = try String(contentsOf: out3, encoding: .utf8)
        #expect(content3.contains("更新后的终稿纪要"))
        #expect(!content3.contains("Outbox 模式"))

        let entries = try FileManager.default.contentsOfDirectory(atPath: vaultDir.path)
        #expect(entries.filter { $0.hasSuffix(".tmp") }.isEmpty)
    }

    @Test("Preserves Chinese Unicode slugs, avoids same-day overwrites via HHmm, escapes YAML, and rejects traversal filenames")
    func unicodeSlugSameDayCollisionYAMLEscapingAndFilenameValidation() throws {
        let vaultDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-obsidian-r2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vaultDir) }

        let morning = Date(timeIntervalSince1970: 1_765_418_400) // same day
        let afternoon = morning.addingTimeInterval(4 * 3600 + 30 * 60)

        let titleWithSpecialYAML = "架构评审：\"支付\\链路\"\n第二行\t核心"
        let meta1 = SessionMetadata(
            sessionId: "20261211-100000_架构评审",
            title: titleWithSpecialYAML,
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: morning,
            endedAt: morning.addingTimeInterval(600),
            status: .ended
        )
        let meta2 = SessionMetadata(
            sessionId: "20261211-143000_架构评审",
            title: titleWithSpecialYAML,
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: afternoon,
            endedAt: afternoon.addingTimeInterval(600),
            status: .ended
        )

        let session1 = LoadedSession(metadata: meta1, segments: [], bookmarks: [], directoryURL: vaultDir)
        let session2 = LoadedSession(metadata: meta2, segments: [], bookmarks: [], directoryURL: vaultDir)
        let exporter = ObsidianExporter()

        let url1 = try exporter.export(session: session1, summary: "上午讨论", toDirectory: vaultDir)
        let url2 = try exporter.export(session: session2, summary: "下午讨论", toDirectory: vaultDir)

        #expect(url1 != url2)
        #expect(url1.lastPathComponent.contains("架构评审"))
        #expect(url2.lastPathComponent.contains("架构评审"))

        let content1 = try String(contentsOf: url1, encoding: .utf8)
        let content2 = try String(contentsOf: url2, encoding: .utf8)
        #expect(content1.contains("上午讨论"))
        #expect(content2.contains("下午讨论"))
        // Verify YAML frontmatter properly escapes backslash, quotes, newline, and tab
        #expect(content1.contains(#"title: "架构评审：\"支付\\链路\"\n第二行\t核心""#))

        // Verify strict filename traversal / control character rejection
        let badFilenames = ["../escape.md", "sub/dir.md", "sub\\dir.md", "..", ".", "", "   ", "evil\nname.md"]
        for bad in badFilenames {
            do {
                _ = try exporter.export(session: session1, toDirectory: vaultDir, filename: bad)
                Issue.record("Expected ObsidianExporterError.invalidFilename for \(bad.debugDescription)")
            } catch let error as ObsidianExporterError {
                #expect(error == .invalidFilename(bad))
            }
        }
    }
}
