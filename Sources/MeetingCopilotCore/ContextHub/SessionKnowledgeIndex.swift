import Darwin
import Foundation

// MARK: - Per-Session In-Memory BM25 RAG Models

public struct KnowledgeChunk: Sendable, Equatable {
    public let id: String
    public let fileName: String
    public let heading: String?
    public let citation: String
    public let text: String

    public init(
        id: String,
        fileName: String,
        heading: String? = nil,
        citation: String? = nil,
        text: String
    ) {
        self.id = id
        self.fileName = fileName
        let cleanHeading = heading?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedHeading = (cleanHeading?.isEmpty == false) ? cleanHeading : nil
        self.heading = normalizedHeading
        if let citation {
            self.citation = citation
        } else if let normalizedHeading {
            self.citation = "[\(fileName)#\(normalizedHeading)]"
        } else {
            self.citation = "[\(fileName)]"
        }
        self.text = text
    }
}

public struct KnowledgeChunkHit: Sendable, Equatable {
    public let chunk: KnowledgeChunk
    public let score: Double

    public init(chunk: KnowledgeChunk, score: Double) {
        self.chunk = chunk
        self.score = score
    }
}

// MARK: - Per-Session In-Memory BM25 Knowledge Index

/// Pure-Swift, zero-dependency, 100% in-memory BM25 index scoped to a single meeting session.
/// Consumes 0 MB when cleared or deallocated.
public actor SessionKnowledgeIndex {
    public static let defaultMaxFiles: Int = 40
    public static let defaultMaxFileSizeBytes: Int = 256 * 1024
    public static let defaultTargetChunkChars: Int = 500
    public static let defaultMaxScanDepth: Int = 2
    public static let bm25K1: Double = 1.5
    public static let bm25B: Double = 0.75

    public static let ignoredDirectoryNames: Set<String> = [
        ".git",
        "node_modules",
        ".build",
        "dist",
        ".output"
    ]

    public static let boundDirAllowedExtensions: Set<String> = [
        "md",
        "txt"
    ]

    private static let englishStopWords: Set<String> = [
        "is", "to", "of", "in", "on", "at", "by", "an", "as", "be",
        "or", "it", "we", "do", "no", "if", "so", "the", "and", "for",
        "that", "this", "with", "are", "was", "from", "have", "not",
        "but", "you", "your", "our", "can", "will", "its", "has", "had"
    ]

    private static let chineseStopChars: Set<Character> = [
        "的", "了", "在", "是", "我", "有", "和", "就", "不", "人",
        "都", "一", "个", "上", "也", "很", "到", "说", "要", "去",
        "你", "会", "着", "没", "看", "好", "这", "那", "啊", "呢",
        "吗", "吧", "哦", "嗯", "把", "被", "给", "让", "从", "对",
        "与", "及", "或", "而", "但", "并", "之", "为", "以", "于"
    ]

    private let maxFiles: Int
    private let maxFileSizeBytes: Int
    private let targetChunkChars: Int
    private let maxScanDepth: Int

    private var chunks: [KnowledgeChunk] = []
    private var docTermFreqs: [[String: Int]] = []
    private var docLengths: [Int] = []
    private var avgDocLength: Double = 0
    private var docFreq: [String: Int] = [:]
    private var _indexedFileCount: Int = 0

    public init(
        maxFiles: Int = SessionKnowledgeIndex.defaultMaxFiles,
        maxFileSizeBytes: Int = SessionKnowledgeIndex.defaultMaxFileSizeBytes,
        targetChunkChars: Int = SessionKnowledgeIndex.defaultTargetChunkChars,
        maxScanDepth: Int = SessionKnowledgeIndex.defaultMaxScanDepth
    ) {
        self.maxFiles = max(1, maxFiles)
        self.maxFileSizeBytes = max(1024, maxFileSizeBytes)
        self.targetChunkChars = max(100, targetChunkChars)
        self.maxScanDepth = max(0, maxScanDepth)
    }

    public var chunkCount: Int {
        chunks.count
    }

    public var indexedFileCount: Int {
        _indexedFileCount
    }

    public func clear() {
        chunks.removeAll(keepingCapacity: false)
        docTermFreqs.removeAll(keepingCapacity: false)
        docLengths.removeAll(keepingCapacity: false)
        docFreq.removeAll(keepingCapacity: false)
        avgDocLength = 0
        _indexedFileCount = 0
    }

    /// Rebuilds the in-memory BM25 index from explicit `contextFiles` first, then shallow (depth <= 2)
    /// `.md`/`.txt` files discovered in `boundDirs`. Returns the total number of indexed chunks.
    @discardableResult
    public func rebuild(contextFiles: [String], boundDirs: [String]) async -> Int {
        clear()

        let candidates = Self.collectCandidateURLs(
            contextFiles: contextFiles,
            boundDirs: boundDirs,
            maxScanDepth: maxScanDepth
        )

        var seenResolvedPaths: Set<String> = []
        var builtChunks: [KnowledgeChunk] = []
        var builtTermFreqs: [[String: Int]] = []
        var builtDocLengths: [Int] = []
        var builtDocFreq: [String: Int] = [:]
        var fileCount = 0

        for url in candidates {
            if fileCount >= maxFiles {
                break
            }
            if Task.isCancelled {
                break
            }

            let resolvedURL = url.resolvingSymlinksInPath().standardizedFileURL
            guard seenResolvedPaths.insert(resolvedURL.path).inserted else {
                continue
            }

            guard let text = Self.loadSafeRegularUTF8Text(
                at: resolvedURL,
                maxFileSizeBytes: maxFileSizeBytes
            ) else {
                continue
            }

            let fileName = url.lastPathComponent.isEmpty ? resolvedURL.lastPathComponent : url.lastPathComponent
            let fileChunks = Self.chunkMarkdown(
                text: text,
                fileName: fileName,
                fileIndex: fileCount,
                targetChunkChars: targetChunkChars
            )
            guard !fileChunks.isEmpty else {
                continue
            }

            fileCount += 1
            for chunk in fileChunks {
                let searchableText: String
                if let heading = chunk.heading {
                    searchableText = "\(heading)\n\(chunk.text)"
                } else {
                    searchableText = chunk.text
                }
                let tokens = Self.tokenize(searchableText)
                var tf: [String: Int] = [:]
                tf.reserveCapacity(tokens.count)
                for token in tokens {
                    tf[token, default: 0] += 1
                }
                for uniqueTerm in tf.keys {
                    builtDocFreq[uniqueTerm, default: 0] += 1
                }
                builtChunks.append(chunk)
                builtTermFreqs.append(tf)
                builtDocLengths.append(tokens.count)
            }
        }

        self.chunks = builtChunks
        self.docTermFreqs = builtTermFreqs
        self.docLengths = builtDocLengths
        self.docFreq = builtDocFreq
        self._indexedFileCount = fileCount
        if builtDocLengths.isEmpty {
            self.avgDocLength = 0
        } else {
            let totalLength = builtDocLengths.reduce(0, +)
            self.avgDocLength = Double(totalLength) / Double(builtDocLengths.count)
        }

        return builtChunks.count
    }

    /// Retrieves up to `topK` highest-scoring BM25 chunks (`score > 0`) bounded by `maxTotalChars`.
    public func retrieve(
        query: String,
        topK: Int = 3,
        maxTotalChars: Int = 1_800
    ) -> [KnowledgeChunkHit] {
        guard !chunks.isEmpty, topK > 0, maxTotalChars > 0 else {
            return []
        }

        let queryTokens = Self.tokenize(query)
        guard !queryTokens.isEmpty else {
            return []
        }
        let uniqueQueryTerms = Set(queryTokens)

        let totalDocs = Double(chunks.count)
        let avgdl = max(1.0, avgDocLength)
        let k1 = Self.bm25K1
        let b = Self.bm25B

        var scored: [(index: Int, score: Double)] = []
        scored.reserveCapacity(min(chunks.count, topK * 4))

        for idx in chunks.indices {
            let tfMap = docTermFreqs[idx]
            guard !tfMap.isEmpty else { continue }
            let dl = Double(docLengths[idx])
            var score = 0.0

            for term in uniqueQueryTerms {
                guard let tfInt = tfMap[term], tfInt > 0, let dfInt = docFreq[term] else {
                    continue
                }
                let tf = Double(tfInt)
                let df = Double(dfInt)
                // Lucene-style non-negative BM25 IDF so small corpora (N = 1..2) never drop valid matches.
                let idf = log(1.0 + (totalDocs - df + 0.5) / (df + 0.5))
                let numerator = tf * (k1 + 1.0)
                let denominator = tf + k1 * (1.0 - b + b * (dl / avgdl))
                score += idf * (numerator / denominator)
            }

            if score > 0 {
                scored.append((index: idx, score: score))
            }
        }

        guard !scored.isEmpty else {
            return []
        }

        scored.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 1e-12 {
                return lhs.score > rhs.score
            }
            return lhs.index < rhs.index
        }

        var results: [KnowledgeChunkHit] = []
        results.reserveCapacity(min(topK, scored.count))
        var usedChars = 0

        for candidate in scored {
            if results.count >= topK {
                break
            }
            let chunk = chunks[candidate.index]
            let separatorChars = results.isEmpty ? 0 : 2 // "\n\n"
            let blockChars = chunk.citation.count + 1 + chunk.text.count

            if usedChars + separatorChars + blockChars <= maxTotalChars {
                results.append(KnowledgeChunkHit(chunk: chunk, score: candidate.score))
                usedChars += separatorChars + blockChars
            } else if results.isEmpty {
                // Guarantee at least the top-1 hit fits when maxTotalChars is tighter than one full chunk.
                let availableForText = maxTotalChars - chunk.citation.count - 1
                if availableForText >= 12 {
                    let clippedText = String(chunk.text.prefix(availableForText - 1)) + "…"
                    let clippedChunk = KnowledgeChunk(
                        id: chunk.id,
                        fileName: chunk.fileName,
                        heading: chunk.heading,
                        citation: chunk.citation,
                        text: clippedText
                    )
                    results.append(KnowledgeChunkHit(chunk: clippedChunk, score: candidate.score))
                    usedChars = chunk.citation.count + 1 + clippedText.count
                }
                break
            }
        }

        return results
    }

    /// Formats retrieved hits into `[filename#heading]\n<text>` blocks separated by blank lines.
    public static func formatGroundedContext(_ hits: [KnowledgeChunkHit]) -> String {
        guard !hits.isEmpty else { return "" }
        return hits
            .map { "\($0.chunk.citation)\n\($0.chunk.text)" }
            .joined(separator: "\n\n")
    }

    // MARK: - Hybrid CJK + English Tokenizer

    /// Tokenizes mixed English/alphanumeric words (>= 2 chars, lowercased) and CJK bigrams + unigrams,
    /// stripping trivial stop tokens.
    public static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var asciiBuffer: [Character] = []
        var cjkBuffer: [Character] = []

        func flushASCII() {
            guard !asciiBuffer.isEmpty else { return }
            if asciiBuffer.count >= 2 {
                let word = String(asciiBuffer)
                if !englishStopWords.contains(word) {
                    tokens.append(word)
                }
            }
            asciiBuffer.removeAll(keepingCapacity: true)
        }

        func flushCJK() {
            guard !cjkBuffer.isEmpty else { return }
            let count = cjkBuffer.count
            if count >= 2 {
                for i in 0..<(count - 1) {
                    let first = cjkBuffer[i]
                    let second = cjkBuffer[i + 1]
                    if chineseStopChars.contains(first) && chineseStopChars.contains(second) {
                        continue
                    }
                    tokens.append(String([first, second]))
                }
            }
            for ch in cjkBuffer where !chineseStopChars.contains(ch) {
                tokens.append(String(ch))
            }
            cjkBuffer.removeAll(keepingCapacity: true)
        }

        for scalar in text.unicodeScalars {
            if isASCIIAlphanumeric(scalar) {
                flushCJK()
                let lower = Character(scalar).lowercased()
                for ch in lower {
                    asciiBuffer.append(ch)
                }
            } else if isCJKIdeograph(scalar) {
                flushASCII()
                cjkBuffer.append(Character(scalar))
            } else {
                flushASCII()
                flushCJK()
            }
        }
        flushASCII()
        flushCJK()
        return tokens
    }

    private static func isASCIIAlphanumeric(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (v >= 0x30 && v <= 0x39)
            || (v >= 0x41 && v <= 0x5A)
            || (v >= 0x61 && v <= 0x7A)
    }

    private static func isCJKIdeograph(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (v >= 0x4E00 && v <= 0x9FFF)
            || (v >= 0x3400 && v <= 0x4DBF)
            || (v >= 0xF900 && v <= 0xFAFF)
    }

    // MARK: - Heading-Aware Markdown Chunking

    public static func chunkMarkdown(
        text: String,
        fileName: String,
        fileIndex: Int,
        targetChunkChars: Int = SessionKnowledgeIndex.defaultTargetChunkChars
    ) -> [KnowledgeChunk] {
        let normalizedLineEndings = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalizedLineEndings.components(separatedBy: "\n")

        struct Section {
            let heading: String?
            let body: String
        }

        var sections: [Section] = []
        var currentHeading: String? = nil
        var currentLines: [String] = []
        var inCodeFence = false

        func flushSection() {
            let body = currentLines
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                sections.append(Section(heading: currentHeading, body: body))
            }
            currentLines.removeAll(keepingCapacity: true)
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inCodeFence.toggle()
                currentLines.append(line)
                continue
            }

            if !inCodeFence, let parsedHeading = parseMarkdownHeading(trimmed) {
                flushSection()
                currentHeading = parsedHeading
            } else {
                currentLines.append(line)
            }
        }
        flushSection()

        var result: [KnowledgeChunk] = []
        var chunkSeq = 0
        let budget = max(100, targetChunkChars)

        for section in sections {
            let rawParagraphs = section.body
                .components(separatedBy: "\n\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            var buffer = ""
            for paragraph in rawParagraphs {
                if paragraph.count > budget {
                    if !buffer.isEmpty {
                        result.append(KnowledgeChunk(
                            id: "\(fileIndex)-\(chunkSeq)",
                            fileName: fileName,
                            heading: section.heading,
                            text: buffer
                        ))
                        chunkSeq += 1
                        buffer = ""
                    }
                    for piece in splitOversizedParagraph(paragraph, maxChars: budget) {
                        result.append(KnowledgeChunk(
                            id: "\(fileIndex)-\(chunkSeq)",
                            fileName: fileName,
                            heading: section.heading,
                            text: piece
                        ))
                        chunkSeq += 1
                    }
                    continue
                }

                if buffer.isEmpty {
                    buffer = paragraph
                } else if buffer.count + 2 + paragraph.count <= budget {
                    buffer += "\n\n" + paragraph
                } else {
                    result.append(KnowledgeChunk(
                        id: "\(fileIndex)-\(chunkSeq)",
                        fileName: fileName,
                        heading: section.heading,
                        text: buffer
                    ))
                    chunkSeq += 1
                    buffer = paragraph
                }
            }

            if !buffer.isEmpty {
                result.append(KnowledgeChunk(
                    id: "\(fileIndex)-\(chunkSeq)",
                    fileName: fileName,
                    heading: section.heading,
                    text: buffer
                ))
                chunkSeq += 1
            }
        }

        return result
    }

    private static func parseMarkdownHeading(_ trimmedLine: String) -> String? {
        guard trimmedLine.hasPrefix("#") else { return nil }
        var hashCount = 0
        var idx = trimmedLine.startIndex
        while idx < trimmedLine.endIndex && trimmedLine[idx] == "#" {
            hashCount += 1
            idx = trimmedLine.index(after: idx)
        }
        guard (1...6).contains(hashCount), idx < trimmedLine.endIndex else {
            return nil
        }
        guard trimmedLine[idx] == " " || trimmedLine[idx] == "\t" else {
            return nil
        }
        var title = String(trimmedLine[idx...]).trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip optional closing ATX hashes (e.g. "## Title ##")
        while title.hasSuffix("#") {
            title.removeLast()
        }
        title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }

    private static func splitOversizedParagraph(_ paragraph: String, maxChars: Int) -> [String] {
        guard paragraph.count > maxChars else { return [paragraph] }

        // Split on sentence boundaries / newlines first, then pack into <= maxChars chunks.
        let terminators: Set<Character> = ["。", "！", "？", "!", "?", ";", "；", "\n"]
        var sentences: [String] = []
        var current = ""

        for ch in paragraph {
            current.append(ch)
            if terminators.contains(ch) {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    sentences.append(trimmed)
                }
                current.removeAll(keepingCapacity: true)
            }
        }
        let trailing = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trailing.isEmpty {
            sentences.append(trailing)
        }

        var chunks: [String] = []
        var buffer = ""

        func appendHardSlices(_ text: String) {
            var cursor = text.startIndex
            while cursor < text.endIndex {
                let end = text.index(cursor, offsetBy: maxChars, limitedBy: text.endIndex) ?? text.endIndex
                let slice = String(text[cursor..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !slice.isEmpty {
                    chunks.append(slice)
                }
                cursor = end
            }
        }

        for sentence in sentences {
            if sentence.count > maxChars {
                if !buffer.isEmpty {
                    chunks.append(buffer)
                    buffer = ""
                }
                appendHardSlices(sentence)
                continue
            }

            if buffer.isEmpty {
                buffer = sentence
            } else if buffer.count + 1 + sentence.count <= maxChars {
                buffer += " " + sentence
            } else {
                chunks.append(buffer)
                buffer = sentence
            }
        }
        if !buffer.isEmpty {
            chunks.append(buffer)
        }

        return chunks
    }

    // MARK: - Safe File Discovery & Loading

    private static func collectCandidateURLs(
        contextFiles: [String],
        boundDirs: [String],
        maxScanDepth: Int
    ) -> [URL] {
        var candidates: [URL] = []

        for raw in SessionMetadata.normalizePathList(contextFiles) {
            let expanded = (raw as NSString).expandingTildeInPath
            candidates.append(URL(fileURLWithPath: expanded))
        }

        let fm = FileManager.default
        for rawDir in SessionMetadata.normalizePathList(boundDirs) {
            let expanded = (rawDir as NSString).expandingTildeInPath
            let dirURL = URL(fileURLWithPath: expanded)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            scanDirectory(
                dirURL,
                depth: 0,
                maxDepth: maxScanDepth,
                fileManager: fm,
                into: &candidates
            )
        }

        return candidates
    }

    private static func scanDirectory(
        _ directoryURL: URL,
        depth: Int,
        maxDepth: Int,
        fileManager: FileManager,
        into results: inout [URL]
    ) {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let sorted = entries.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        for entry in sorted {
            let name = entry.lastPathComponent
            if name.hasPrefix(".") || ignoredDirectoryNames.contains(name) {
                continue
            }

            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isSymlink = values?.isSymbolicLink == true
            let isDirectory = values?.isDirectory == true

            if isDirectory {
                // Never recurse into symlinked directories to prevent cycles/escapes.
                guard !isSymlink, depth < maxDepth else { continue }
                scanDirectory(
                    entry,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    fileManager: fileManager,
                    into: &results
                )
            } else {
                let ext = entry.pathExtension.lowercased()
                if boundDirAllowedExtensions.contains(ext) {
                    results.append(entry)
                }
            }
        }
    }

    /// Verifies via POSIX `stat` + Foundation `isRegularFile` that the resolved target is an ordinary
    /// regular file (never opening FIFOs, sockets, devices, or directories) within `maxFileSizeBytes`.
    private static func loadSafeRegularUTF8Text(
        at resolvedURL: URL,
        maxFileSizeBytes: Int
    ) -> String? {
        var st = stat()
        guard stat(resolvedURL.path, &st) == 0 else {
            return nil
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        guard st.st_size > 0, Int64(st.st_size) <= Int64(maxFileSizeBytes) else {
            return nil
        }

        let isRegular = (try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        guard isRegular else {
            return nil
        }

        guard let data = try? Data(contentsOf: resolvedURL) else {
            return nil
        }
        guard data.count <= maxFileSizeBytes else {
            return nil
        }

        // Reject binary payloads containing NUL bytes in the leading sample.
        let sampleLen = min(data.count, 4_096)
        if data.prefix(sampleLen).contains(0) {
            return nil
        }

        guard let rawText = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
