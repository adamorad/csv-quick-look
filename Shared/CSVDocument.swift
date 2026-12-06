import Foundation

// MARK: - Byte sources

/// Random-access read-only bytes. Implementations must be safe to read from several threads.
protocol CSVByteSource: AnyObject {
    var size: Int { get }
    /// Returns up to `count` bytes starting at `offset`; fewer at the end of the data.
    func read(offset: Int, count: Int) -> [UInt8]
}

/// Reads a file on demand with `pread`, so only the parts that are needed are loaded.
final class CSVFileSource: CSVByteSource {
    private let fd: Int32
    let size: Int

    init(url: URL) throws {
        fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw CSVDocumentError.unreadableFile }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            throw CSVDocumentError.unreadableFile
        }
        size = Int(info.st_size)
    }

    deinit { close(fd) }

    func read(offset: Int, count: Int) -> [UInt8] {
        let wanted = max(0, min(count, size - offset))
        guard wanted > 0 else { return [] }
        return [UInt8](unsafeUninitializedCapacity: wanted) { buffer, initialized in
            var done = 0
            while done < wanted {
                let got = pread(fd, buffer.baseAddress! + done, wanted - done, off_t(offset + done))
                if got <= 0 { break } // error or file shrank: return what we have
                done += got
            }
            initialized = done
        }
    }
}

/// Bytes held in memory (used for transcoded UTF-16 files and in tests).
final class CSVMemorySource: CSVByteSource {
    private let bytes: [UInt8]
    var size: Int { bytes.count }

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    func read(offset: Int, count: Int) -> [UInt8] {
        let lo = max(0, min(offset, bytes.count))
        let hi = max(lo, min(offset + count, bytes.count))
        return Array(bytes[lo..<hi])
    }
}

enum CSVDocumentError: LocalizedError {
    case unreadableFile, unsupportedEncoding

    var errorDescription: String? {
        switch self {
        case .unreadableFile: return "Could not read the file."
        case .unsupportedEncoding: return "Unsupported text encoding."
        }
    }
}

// MARK: - Document

/// A CSV/TSV file that is read lazily.
///
/// Opening reads only the first rows. `indexNextChunk()` then scans the rest of the file
/// for row boundaries, keeping the start offset of every `checkpointStride`-th row; any
/// indexed row can then be read by seeking to the nearest checkpoint. Indexing is fast
/// (no fields are decoded) and runs in the background while the first rows are shown.
///
/// Thread safety: `indexNextChunk()` must be called from one thread at a time; all
/// other methods may be called concurrently from any thread.
final class CSVDocument {
    let headers: [String]
    let delimiter: UInt8
    let byteOrderMark: CSVFormatDetector.ByteOrderMark
    /// Cells longer than this many characters are cut off in `rows(_:)` and `rows(in:)`.
    let maxCellLength: Int
    var columnCount: Int { headers.count }
    var fileSize: Int { source.size }

    private let source: CSVByteSource
    private let dataStart: Int
    private let checkpointStride: Int
    private let indexChunkSize: Int

    private let lock = NSLock()
    // Guarded by `lock`:
    private var checkpoints: [Int] = []   // start offset of file rows 0, stride, 2*stride, ...
    private var fileRowCount = 0          // non-blank rows indexed so far, header included
    private var indexedBytes = 0
    private var indexComplete = false

    // Owned by the indexing thread:
    private var indexScanner: CSVRowBoundaryScanner
    private var indexOffset: Int

    /// - Parameters:
    ///   - delimiter: the field separator, or `nil` to detect it from the start of the file.
    init(
        source: CSVByteSource, delimiter: UInt8? = nil, maxCellLength: Int = 2_000,
        checkpointStride: Int = 32, indexChunkSize: Int = 4 << 20
    ) throws {
        var source = source
        var bom = source.read(offset: 0, count: 4).withUnsafeBufferPointer { CSVFormatDetector.byteOrderMark(of: $0) }
        if bom == .utf16LE || bom == .utf16BE {
            // Slow path: UTF-16 cannot be scanned bytewise, so convert the whole file once.
            let raw = Data(source.read(offset: 0, count: source.size))
            guard let text = String(data: raw, encoding: bom == .utf16LE ? .utf16LittleEndian : .utf16BigEndian) else {
                throw CSVDocumentError.unsupportedEncoding
            }
            source = CSVMemorySource(Array(text.utf8))
            bom = .none
        }
        self.source = source
        self.byteOrderMark = bom
        self.dataStart = bom.length
        self.maxCellLength = maxCellLength
        self.checkpointStride = max(1, checkpointStride)
        self.indexChunkSize = max(1, indexChunkSize)

        let sample = source.read(offset: dataStart, count: 16 << 10)
        let delim = delimiter ?? sample.withUnsafeBufferPointer { CSVFormatDetector.detectDelimiter(in: $0) }
        self.delimiter = delim
        self.indexScanner = CSVRowBoundaryScanner(delimiter: delim, startOffset: dataStart)
        self.indexOffset = dataStart

        if let headerRange = Self.rowRanges(in: source, delimiter: delim, from: dataStart, skip: 0, count: 1).first {
            let bytes = source.read(offset: headerRange.lowerBound, count: headerRange.count)
            headers = bytes.withUnsafeBufferPointer { Self.fields(of: $0, delimiter: delim, maxLength: Int.max) }
        } else {
            headers = []
        }
    }

    convenience init(url: URL, delimiter: UInt8? = nil) throws {
        try self.init(source: CSVFileSource(url: url), delimiter: delimiter)
    }

    // MARK: Index

    struct IndexStatus: Equatable {
        /// Data rows (header excluded) whose position is known.
        var rowCount: Int
        var bytesScanned: Int
        var totalBytes: Int
        var isComplete: Bool

        var fraction: Double { totalBytes == 0 ? 1 : min(1, Double(bytesScanned) / Double(totalBytes)) }
    }

    var indexStatus: IndexStatus {
        lock.lock()
        defer { lock.unlock() }
        return IndexStatus(
            rowCount: max(0, fileRowCount - 1), bytesScanned: indexedBytes,
            totalBytes: source.size, isComplete: indexComplete)
    }

    /// Indexes the next chunk of the file.
    /// - Returns: `true` while more of the file remains to be indexed.
    @discardableResult
    func indexNextChunk() -> Bool {
        lock.lock()
        let done = indexComplete
        var rowNumber = fileRowCount
        lock.unlock()
        if done { return false }

        let chunk = source.read(offset: indexOffset, count: indexChunkSize)
        var newCheckpoints: [Int] = []
        let stride = checkpointStride
        let onRow: (Range<Int>) -> Bool = { range in
            if rowNumber % stride == 0 { newCheckpoints.append(range.lowerBound) }
            rowNumber += 1
            return true
        }
        chunk.withUnsafeBufferPointer { _ = indexScanner.feed($0, base: indexOffset, onRow: onRow) }
        indexOffset += chunk.count
        let atEnd = chunk.count < indexChunkSize || indexOffset >= source.size
        if atEnd { indexScanner.finish(at: indexOffset, onRow: onRow) }

        lock.lock()
        checkpoints.append(contentsOf: newCheckpoints)
        fileRowCount = rowNumber
        indexedBytes = indexOffset
        indexComplete = atEnd
        lock.unlock()
        return !atEnd
    }

    /// Indexes the whole file, stopping early if `isCancelled` returns true.
    func buildIndex(isCancelled: () -> Bool = { false }, progress: (IndexStatus) -> Void = { _ in }) {
        while !isCancelled() {
            let more = indexNextChunk()
            progress(indexStatus)
            if !more { break }
        }
    }

    // MARK: Reading rows

    /// Data rows (0 = first row after the header) in `range`, limited to the rows indexed
    /// so far. Rows are padded or cut to the header's column count; long cells are cut to
    /// `maxCellLength` characters plus "…".
    func rows(_ range: Range<Int>) -> [[String]] {
        lock.lock()
        let available = max(0, fileRowCount - 1)
        let lo = max(0, min(range.lowerBound, available))
        let hi = max(lo, min(range.upperBound, available))
        let firstFileRow = lo + 1
        let checkpointIndex = firstFileRow / checkpointStride
        let start = lo < hi ? checkpoints[checkpointIndex] : 0
        lock.unlock()
        guard lo < hi else { return [] }

        let ranges = Self.rowRanges(
            in: source, delimiter: delimiter, from: start,
            skip: firstFileRow - checkpointIndex * checkpointStride, count: hi - lo)
        guard let first = ranges.first, let last = ranges.last else { return [] }
        let span = source.read(offset: first.lowerBound, count: last.upperBound - first.lowerBound)
        return span.withUnsafeBufferPointer { buffer in
            ranges.map { r in
                let lo = r.lowerBound - first.lowerBound
                let hi = min(buffer.count, r.upperBound - first.lowerBound)
                return displayRow(UnsafeBufferPointer(rebasing: buffer[min(lo, hi)..<hi]))
            }
        }
    }

    /// Rows of a filtered or sorted view, by position in the view.
    func rows(in view: CSVRowView, _ range: Range<Int>) -> [[String]] {
        let lo = max(0, min(range.lowerBound, view.count))
        let hi = max(lo, min(range.upperBound, view.count))
        return (lo..<hi).map { i in
            let r = view.byteRanges[i]
            let bytes = source.read(offset: r.lowerBound, count: r.count)
            return bytes.withUnsafeBufferPointer { displayRow($0) }
        }
    }

    private func displayRow(_ bytes: UnsafeBufferPointer<UInt8>) -> [String] {
        var row = Self.fields(of: bytes, delimiter: delimiter, maxLength: maxCellLength)
        let n = columnCount
        if row.count < n {
            row.append(contentsOf: repeatElement("", count: n - row.count))
        } else if row.count > n {
            row.removeLast(row.count - n)
        }
        return row
    }

    static func fields(of bytes: UnsafeBufferPointer<UInt8>, delimiter: UInt8, maxLength: Int) -> [String] {
        var out: [String] = []
        CSVRowParser.parseRow(bytes, delimiter: delimiter) { field in
            if field.count > maxLength {
                // Byte count bounds character count, so only long fields need this check.
                let s = CSVTextDecoder.string(field)
                out.append(s.count > maxLength ? String(s.prefix(maxLength)) + "…" : s)
            } else {
                out.append(CSVTextDecoder.string(field))
            }
        }
        return out
    }

    /// Scans from `offset` (which must be a row start), skips `skip` rows and returns the
    /// byte ranges of the next `count` rows (fewer at the end of the file).
    static func rowRanges(
        in source: CSVByteSource, delimiter: UInt8, from offset: Int, skip: Int, count: Int,
        chunkSize: Int = 256 << 10
    ) -> [Range<Int>] {
        var scanner = CSVRowBoundaryScanner(delimiter: delimiter, startOffset: offset)
        var ranges: [Range<Int>] = []
        ranges.reserveCapacity(count)
        var toSkip = skip
        var position = offset
        let onRow: (Range<Int>) -> Bool = { range in
            if toSkip > 0 {
                toSkip -= 1
                return true
            }
            ranges.append(range)
            return ranges.count < count
        }
        guard count > 0 else { return [] }
        while true {
            let chunk = source.read(offset: position, count: chunkSize)
            let keepGoing = chunk.withUnsafeBufferPointer { scanner.feed($0, base: position, onRow: onRow) }
            if !keepGoing { return ranges }
            position += chunk.count
            if chunk.count < chunkSize {
                scanner.finish(at: position, onRow: onRow)
                return ranges
            }
        }
    }

    // MARK: Filter and sort

    /// Builds the row list for a filter and/or sort by reading the whole file once.
    ///
    /// - Parameters:
    ///   - limit: consider only the first `limit` data rows.
    /// - Returns: `nil` if cancelled.
    func makeView(
        filter: String, sortColumn: Int?, ascending: Bool, limit: Int = .max,
        isCancelled: () -> Bool = { false }
    ) -> CSVRowView? {
        let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        var ids: [Int32] = []
        var ranges: [Range<Int>] = []
        var keys: [CSVSortKey] = []
        let sortCol = sortColumn.flatMap { $0 >= 0 && $0 < columnCount ? $0 : nil }
        let delim = delimiter
        var cancelled = false
        let matcher = CSVTextMatcher(needle)

        Self.forEachRow(in: source, delimiter: delim, from: dataStart) { fileRow, range, bytes in
            if fileRow == 0 { return true } // header
            let dataRow = fileRow - 1
            if dataRow >= limit { return false }
            if dataRow & 0x3FF == 0, isCancelled() {
                cancelled = true
                return false
            }
            if let matcher {
                // Cheap check on the raw row first, then per field so that a match
                // spanning a delimiter or a quote does not count.
                guard matcher.matches(bytes) else { return true }
                var matched = false
                CSVRowParser.parseRow(bytes, delimiter: delim) { field in
                    if !matched, matcher.matches(field) { matched = true }
                }
                guard matched else { return true }
            }
            if let col = sortCol {
                var index = 0
                var value = ""
                CSVRowParser.parseRow(bytes, delimiter: delim) { field in
                    if index == col { value = CSVTextDecoder.string(field) }
                    index += 1
                }
                keys.append(CSVSortKey(value))
            }
            ids.append(Int32(truncatingIfNeeded: dataRow))
            ranges.append(range)
            return true
        }
        if cancelled || isCancelled() { return nil }

        if sortCol != nil {
            var order = Array(0..<ids.count)
            order.sort { a, b in
                let ka = keys[a], kb = keys[b]
                if ka.isEmpty != kb.isEmpty { return kb.isEmpty } // blanks last in both directions
                let c = ka.compare(kb)
                if c != 0 { return ascending ? c < 0 : c > 0 }
                return a < b // stable
            }
            if isCancelled() { return nil }
            ids = order.map { ids[$0] }
            ranges = order.map { ranges[$0] }
        }
        return CSVRowView(rowIDs: ids, byteRanges: ranges)
    }

    /// Reads the file sequentially and calls `body` with each non-blank row's number
    /// (0 = header), byte range and bytes. Return `false` from `body` to stop.
    static func forEachRow(
        in source: CSVByteSource, delimiter: UInt8, from offset: Int, chunkSize: Int = 8 << 20,
        _ body: (Int, Range<Int>, UnsafeBufferPointer<UInt8>) -> Bool
    ) {
        var scanner = CSVRowBoundaryScanner(delimiter: delimiter, startOffset: offset)
        var buffer: [UInt8] = []   // bytes from `bufferStart` on
        var bufferStart = offset
        var position = offset
        var rowNumber = 0
        var stopped = false
        while !stopped {
            let chunk = source.read(offset: position, count: chunkSize)
            let atEnd = chunk.count < chunkSize
            buffer.append(contentsOf: chunk)
            var completed: [Range<Int>] = []
            chunk.withUnsafeBufferPointer { _ = scanner.feed($0, base: position, onRow: { completed.append($0); return true }) }
            position += chunk.count
            if atEnd { scanner.finish(at: position, onRow: { completed.append($0); return true }) }
            buffer.withUnsafeBufferPointer { buf in
                for r in completed where !stopped {
                    let slice = UnsafeBufferPointer(rebasing: buf[(r.lowerBound - bufferStart)..<(r.upperBound - bufferStart)])
                    if !body(rowNumber, r, slice) { stopped = true }
                    rowNumber += 1
                }
            }
            if atEnd { break }
            // Keep only the unfinished row for the next round.
            let keepFrom = scanner.rowStart
            buffer.removeFirst(keepFrom - bufferStart)
            bufferStart = keepFrom
        }
    }
}

/// Case-insensitive search in raw row bytes, without decoding them.
///
/// Each character of the needle may appear in any of its byte spellings: lower or upper
/// case, composed or decomposed, in UTF-8 or Windows-1252 (the fallback encoding).
/// Case mappings that change length, such as "ß" to "SS", are not matched.
struct CSVTextMatcher {
    /// Per needle character, its possible byte spellings.
    private let spellings: [[[UInt8]]]
    /// Bytes that can start a match.
    private let firstBytes: [Bool]

    /// - Returns: `nil` for an empty needle.
    init?(_ needle: String) {
        guard !needle.isEmpty else { return nil }
        var spellings: [[[UInt8]]] = []
        for c in needle {
            // Collect bytes, not Strings: Swift treats composed and decomposed forms as equal.
            var variants = Set<[UInt8]>()
            for cased in [String(c), String(c).lowercased(), String(c).uppercased()] {
                for form in [cased.precomposedStringWithCanonicalMapping, cased.decomposedStringWithCanonicalMapping] {
                    variants.insert(Array(form.utf8))
                    if !c.isASCII, let data = form.data(using: .windowsCP1252) { variants.insert(Array(data)) }
                }
            }
            spellings.append(variants.filter { !$0.isEmpty }.sorted { $0.count > $1.count })
        }
        var first = [Bool](repeating: false, count: 256)
        for v in spellings[0] { first[Int(v[0])] = true }
        self.spellings = spellings
        self.firstBytes = first
    }

    func matches(_ haystack: UnsafeBufferPointer<UInt8>) -> Bool {
        let n = haystack.count
        var i = 0
        while i < n {
            if firstBytes[Int(haystack[i])], match(haystack, at: i, character: 0) { return true }
            i += 1
        }
        return false
    }

    private func match(_ haystack: UnsafeBufferPointer<UInt8>, at position: Int, character: Int) -> Bool {
        if character == spellings.count { return true }
        for v in spellings[character] where position + v.count <= haystack.count {
            var k = 0
            while k < v.count, haystack[position + k] == v[k] { k += 1 }
            if k == v.count, match(haystack, at: position + v.count, character: character + 1) { return true }
        }
        return false
    }
}

/// The rows that pass a filter, in sort order.
struct CSVRowView {
    /// Data row numbers (0 = first row after the header).
    let rowIDs: [Int32]
    let byteRanges: [Range<Int>]
    var count: Int { rowIDs.count }
}

/// Sort key: numbers sort before text and by value; text sorts ignoring case and accents.
/// Blank cells are placed last by `CSVDocument.makeView` whatever the direction.
struct CSVSortKey {
    let number: Double?
    let text: String
    let isEmpty: Bool

    init(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        isEmpty = trimmed.isEmpty
        if !trimmed.isEmpty, let d = Double(trimmed), d.isFinite {
            number = d
            text = ""
        } else {
            number = nil
            text = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
    }

    func compare(_ other: CSVSortKey) -> Int {
        switch (number, other.number) {
        case let (a?, b?): return a < b ? -1 : (a > b ? 1 : 0)
        case (.some, .none): return -1
        case (.none, .some): return 1
        case (.none, .none): return text < other.text ? -1 : (text > other.text ? 1 : 0)
        }
    }
}

/// A thread-safe cancellation flag for background work.
final class CSVCancellation {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}
