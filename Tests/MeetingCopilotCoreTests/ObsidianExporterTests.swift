import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("ObsidianExporter")
struct ObsidianExporterTests {
    @Test("Exports into weekly archive folder with companion transcript .md, clean frontmatter, and atomic replace")
    func rendersAndAtomicallyExports() throws {
        let vaultDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-obsidian-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vaultDir) }

        let started = Date(timeIntervalSince1970: 1_765_464_600) // 2025-12-11
        let expectedWeekDir = ObsidianExporter.weeklyArchiveDirectory(for: started, under: vaultDir)
        let compactDate = MeetingCoding.formatDateOnly(started).replacingOccurrences(of: "-", with: "")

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
        let out1 = try exporter.export(
            session: session,
            summary: "# 会议纪要\n\n## 核心结论\n\n- 决定采用 Outbox 模式保障最终一致性。",
            toDirectory: vaultDir
        )
        #expect(out1.deletingLastPathComponent().standardizedFileURL == expectedWeekDir.standardizedFileURL)
        #expect(out1.lastPathComponent == "\(compactDate)_Architecture Review_会议纪要.md")

        let content1 = try String(contentsOf: out1, encoding: .utf8)
        #expect(content1.contains("type: meeting"))
        #expect(content1.contains("week: "))
        #expect(content1.contains("duration_min: 30"))
        #expect(!content1.contains("session_id:"))
        #expect(content1.contains("# Architecture Review"))
        // Leading redundant `# 会议纪要` from summary should be stripped
        #expect(!content1.contains("\n# 会议纪要\n"))
        #expect(content1.contains("## 核心结论"))
        #expect(content1.contains("Outbox 模式"))
        #expect(content1.contains("双写一致性边界"))
        #expect(content1.contains("- 原始转写：[原始转写](\(compactDate)_Architecture%20Review_原始转写.md)"))
        // Main summary note must not inline transcript callout when companion transcript exists
        #expect(!content1.contains("> [!quote]-"))

        let transcriptURL = expectedWeekDir.appendingPathComponent("\(compactDate)_Architecture Review_原始转写.md")
        #expect(FileManager.default.fileExists(atPath: transcriptURL.path))
        let transcriptContent = try String(contentsOf: transcriptURL, encoding: .utf8)
        #expect(transcriptContent.contains("我们需要评估双写一致性。"))
        #expect(transcriptContent.contains("- 关联纪要：[会议纪要](\(compactDate)_Architecture%20Review_会议纪要.md)"))
        // Echo-suppressed "我" segment must not appear in exported transcript
        #expect(!transcriptContent.contains("我**：我们需要评估双写一致性"))

        // Default re-export preserves existing note and writes non-clobbering siblings (-2.md)
        let out2 = try exporter.export(session: session, summary: "- 再次导出版本。", toDirectory: vaultDir)
        #expect(out1 != out2)
        #expect(out2.lastPathComponent == "\(compactDate)_Architecture Review_会议纪要-2.md")
        let preservedOriginal = try String(contentsOf: out1, encoding: .utf8)
        #expect(preservedOriginal.contains("Outbox 模式"))
        let content2 = try String(contentsOf: out2, encoding: .utf8)
        #expect(content2.contains("再次导出版本"))
        #expect(content2.contains("\(compactDate)_Architecture%20Review_原始转写-2.md"))

        // Explicit overwriteExisting: true atomically replaces target without leaving .tmp files
        let out3 = try exporter.export(session: session, summary: "- 更新后的终稿纪要。", toDirectory: vaultDir, overwriteExisting: true)
        #expect(out1 == out3)
        let content3 = try String(contentsOf: out3, encoding: .utf8)
        #expect(content3.contains("更新后的终稿纪要"))
        #expect(!content3.contains("Outbox 模式"))

        let entries = try FileManager.default.contentsOfDirectory(atPath: expectedWeekDir.path)
        #expect(entries.filter { $0.hasSuffix(".tmp") }.isEmpty)
    }

    @Test("Omits empty bookmark/chapter sections, avoids duplicate year/week nesting, escapes YAML, and rejects traversal filenames")
    func weeklyNestingYAMLEscapingAndFilenameValidation() throws {
        let vaultDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-obsidian-r2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vaultDir) }

        let morning = Date(timeIntervalSince1970: 1_765_418_400)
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
        #expect(url1.lastPathComponent.hasSuffix("_会议纪要.md"))
        #expect(url2.lastPathComponent.hasSuffix("_会议纪要-2.md"))

        let content1 = try String(contentsOf: url1, encoding: .utf8)
        let content2 = try String(contentsOf: url2, encoding: .utf8)
        #expect(content1.contains("上午讨论"))
        #expect(content2.contains("下午讨论"))
        #expect(!content1.contains("## 关键微书签"))
        #expect(!content1.contains("## 章节速览"))
        #expect(!content1.contains("原始转写"))
        // Verify YAML frontmatter properly escapes backslash, quotes, newline, and tab
        #expect(content1.contains(#"title: "架构评审：\"支付\\链路\"\n第二行\t核心""#))

        // Avoid duplicating year or week folder when targetDirectory already points to them
        let weekInfo = ObsidianExporter.isoWeekInfo(for: morning)
        let yearDir = vaultDir.appendingPathComponent(String(weekInfo.year), isDirectory: true)
        let weekDir = yearDir.appendingPathComponent(weekInfo.folderName, isDirectory: true)
        #expect(ObsidianExporter.weeklyArchiveDirectory(for: morning, under: yearDir).standardizedFileURL == weekDir.standardizedFileURL)
        #expect(ObsidianExporter.weeklyArchiveDirectory(for: morning, under: weekDir).standardizedFileURL == weekDir.standardizedFileURL)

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
