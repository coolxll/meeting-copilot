import Foundation

public struct LoadedContextFile: Sendable, Equatable {
    public let path: String
    public let displayName: String
    public let charCount: Int
    public let wasTruncated: Bool

    public init(path: String, displayName: String, charCount: Int, wasTruncated: Bool) {
        self.path = path
        self.displayName = displayName
        self.charCount = charCount
        self.wasTruncated = wasTruncated
    }
}

public struct SkippedContextFile: Sendable, Equatable {
    public let path: String
    public let reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }
}

public struct LoadedContextPack: Sendable, Equatable {
    public let formattedBlock: String
    public let loadedFiles: [LoadedContextFile]
    public let skippedFiles: [SkippedContextFile]
    public let totalChars: Int
    public let wasTotalTruncated: Bool

    public init(
        formattedBlock: String,
        loadedFiles: [LoadedContextFile],
        skippedFiles: [SkippedContextFile],
        totalChars: Int,
        wasTotalTruncated: Bool
    ) {
        self.formattedBlock = formattedBlock
        self.loadedFiles = loadedFiles
        self.skippedFiles = skippedFiles
        self.totalChars = totalChars
        self.wasTotalTruncated = wasTotalTruncated
    }

    public var isEmpty: Bool {
        formattedBlock.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Pure-text pre-meeting context file loader (zero Screen Recording / Accessibility permissions touched).
public struct ContextPackLoader: Sendable {
    public static let defaultMaxCharsPerFile = 8_000
    public static let defaultMaxTotalChars = 24_000
    public static let defaultMaxFileSizeBytes = 2 * 1024 * 1024 // 2 MB

    public let maxCharsPerFile: Int
    public let maxTotalChars: Int
    public let maxFileSizeBytes: Int

    public init(
        maxCharsPerFile: Int = ContextPackLoader.defaultMaxCharsPerFile,
        maxTotalChars: Int = ContextPackLoader.defaultMaxTotalChars,
        maxFileSizeBytes: Int = ContextPackLoader.defaultMaxFileSizeBytes
    ) {
        self.maxCharsPerFile = max(256, maxCharsPerFile)
        self.maxTotalChars = max(self.maxCharsPerFile, maxTotalChars)
        self.maxFileSizeBytes = max(1024, maxFileSizeBytes)
    }

    /// Loads local UTF-8 text/markdown/code files and formats a `【会前挂载资料】` block within safe budgets.
    public func load(
        filePaths: [String],
        preMeetingText: String? = nil,
        boundDirs: [String] = []
    ) -> LoadedContextPack {
        let fm = FileManager.default
        var sections: [String] = []
        var loadedFiles: [LoadedContextFile] = []
        var skippedFiles: [SkippedContextFile] = []
        var usedChars = 0
        var totalTruncated = false

        let cleanDirs = SessionMetadata.normalizePathList(boundDirs)
        if cleanDirs.count == 1 {
            let dirLine = "- 绑定本地目录（主目录）：\(cleanDirs[0])"
            sections.append(dirLine)
            usedChars += dirLine.count
        } else if cleanDirs.count > 1 {
            var dirLines = ["- 绑定本地目录（首个为主目录）："]
            for (idx, dir) in cleanDirs.enumerated() {
                dirLines.append("  \(idx + 1). \(dir)")
            }
            let block = dirLines.joined(separator: "\n")
            sections.append(block)
            usedChars += block.count
        }

        let cleanNote = preMeetingText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanNote.isEmpty {
            let remaining = max(0, maxTotalChars - usedChars)
            if remaining > 0 {
                if cleanNote.count > remaining {
                    let snippet = String(cleanNote.prefix(remaining))
                    sections.append("### 会前补充说明\n\(snippet)\n…（已达总计 \(maxTotalChars) 字预算上限，其余内容已省略）")
                    usedChars = maxTotalChars
                    totalTruncated = true
                } else {
                    sections.append("### 会前补充说明\n\(cleanNote)")
                    usedChars += cleanNote.count
                }
            } else {
                totalTruncated = true
            }
        }

        var seenExpandedPaths: Set<String> = []
        for rawPath in filePaths {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let expanded = (trimmed as NSString).expandingTildeInPath
            guard seenExpandedPaths.insert(expanded).inserted else { continue }

            let url = URL(fileURLWithPath: expanded)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
                skippedFiles.append(SkippedContextFile(path: rawPath, reason: "文件不存在"))
                continue
            }
            guard !isDir.boolValue else {
                skippedFiles.append(SkippedContextFile(path: rawPath, reason: "目录不支持直接挂载，请选择具体文本文件"))
                continue
            }

            let resolvedURL = url.resolvingSymlinksInPath()
            let isRegularFile = (try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            guard isRegularFile else {
                skippedFiles.append(SkippedContextFile(path: rawPath, reason: "非普通文件（仅支持本地普通文本文件）"))
                continue
            }

            let attrs = try? fm.attributesOfItem(atPath: resolvedURL.path)
            let fileSize = (attrs?[.size] as? NSNumber)?.intValue ?? 0
            if fileSize > maxFileSizeBytes {
                skippedFiles.append(SkippedContextFile(
                    path: rawPath,
                    reason: "文件体积超过 \(maxFileSizeBytes / (1024 * 1024))MB 安全上限"
                ))
                continue
            }

            let data: Data
            do {
                data = try Data(contentsOf: resolvedURL, options: [.mappedIfSafe])
            } catch {
                skippedFiles.append(SkippedContextFile(path: rawPath, reason: "读取失败：\(error.localizedDescription)"))
                continue
            }

            if Self.looksBinary(data) {
                skippedFiles.append(SkippedContextFile(path: rawPath, reason: "检测到二进制文件（仅支持纯文本/Markdown/源码）"))
                continue
            }

            guard let rawText = String(data: data, encoding: .utf8) else {
                skippedFiles.append(SkippedContextFile(path: rawPath, reason: "非 UTF-8 文本编码"))
                continue
            }

            let normalized = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else {
                skippedFiles.append(SkippedContextFile(path: rawPath, reason: "文件内容为空"))
                continue
            }

            let remainingTotal = maxTotalChars - usedChars
            if remainingTotal <= 0 {
                totalTruncated = true
                skippedFiles.append(SkippedContextFile(path: rawPath, reason: "已达总计 \(maxTotalChars) 字预算上限"))
                continue
            }

            let allowedChars = min(maxCharsPerFile, remainingTotal)
            let perFileTruncated = normalized.count > maxCharsPerFile
            let budgetTruncated = normalized.count > remainingTotal
            let wasTruncated = perFileTruncated || budgetTruncated

            let content: String
            if wasTruncated {
                let slice = String(normalized.prefix(allowedChars))
                if budgetTruncated && remainingTotal < maxCharsPerFile {
                    totalTruncated = true
                    content = "\(slice)\n…（已达总计 \(maxTotalChars) 字预算上限，其余内容已省略）"
                } else {
                    content = "\(slice)\n…（已按单文件 \(maxCharsPerFile) 字上限截断）"
                }
            } else {
                content = normalized
            }

            let displayName = url.lastPathComponent
            sections.append("### 文件：\(displayName)\n\(content)")
            let actualChars = min(normalized.count, allowedChars)
            usedChars += actualChars
            loadedFiles.append(LoadedContextFile(
                path: expanded,
                displayName: displayName,
                charCount: actualChars,
                wasTruncated: wasTruncated
            ))
        }

        if sections.isEmpty {
            return LoadedContextPack(
                formattedBlock: "",
                loadedFiles: loadedFiles,
                skippedFiles: skippedFiles,
                totalChars: 0,
                wasTotalTruncated: totalTruncated
            )
        }

        var block = "【会前挂载资料】\n" + sections.joined(separator: "\n\n")
        if totalTruncated && !block.contains("预算上限") {
            block += "\n\n…（已达总计 \(maxTotalChars) 字预算上限，其余文件已省略）"
        }

        return LoadedContextPack(
            formattedBlock: block,
            loadedFiles: loadedFiles,
            skippedFiles: skippedFiles,
            totalChars: usedChars,
            wasTotalTruncated: totalTruncated
        )
    }

    /// Trims and safely caps a domain glossary / ASR homophone correction table for dedicated prompt injection.
    public static func normalizedGlossary(_ raw: String?, maxChars: Int = 2_000) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let limit = max(1, maxChars)
        if trimmed.count > limit {
            return "\(trimmed.prefix(limit))\n…（词表已按 \(limit) 字上限截断）"
        }
        return trimmed
    }

    private static func looksBinary(_ data: Data) -> Bool {
        let sampleLength = min(data.count, 8192)
        guard sampleLength > 0 else { return false }
        let slice = data.prefix(sampleLength)
        // Any NUL byte in the initial 8 KB reliably identifies binary payloads (PDF, PNG, Mach-O, ZIP, etc.).
        return slice.contains(0x00)
    }
}
