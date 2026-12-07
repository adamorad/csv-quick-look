import Foundation

// MARK: - Byte sources

/// Random-access read-only bytes. Implementations must be safe to read from several threads.
protocol CSVByteSource: AnyObject {
    /// The size when the source was opened.
    var size: Int { get }
    /// Returns up to `count` bytes starting at `offset`. Fewer bytes than
    /// `min(count, size - offset)` means the data could not be read (e.g. the file shrank).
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
                if got < 0, errno == EINTR { continue } // interrupted: try again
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
    case unreadableFile, unsupportedEncoding, fileChanged, cancelled, fileTooLarge

    var errorDescription: String? {
        switch self {
        case .unreadableFile: return "Could not read the file."
        case .unsupportedEncoding: return "Unsupported text encoding."
        case .fileChanged: return "The file changed while it was being opened. Open it again."
        case .cancelled: return "Opening the file was cancelled."
        case .fileTooLarge:
            let limit = ByteCountFormatter.string(fromByteCount: Int64(CSVDocument.maxUTF16FileSize), countStyle: .file)
            return "UTF-16 files larger than \(limit) cannot be shown as a table."
        }
    }
}

/// Reads the fields of one row fed in pieces, following `CSVRowParser`'s rules (a quote is
/// special only at the start of a field; text after a closing quote is dropped up to the
/// next delimiter; line breaks outside quotes, the row's end, are ignored). It counts all
/// fields but keeps only the first bytes of the first `maxFields` of them, so a row of any
/// length is read in bounded memory.
struct CSVStreamingFieldReader {
    private enum State { case fieldStart, unquoted, quoted, quoteInQuoted, afterQuoted }
    private let delimiter: UInt8
    private let maxFields: Int
    private let maxFieldBytes: Int
    private var state = State.fieldStart
    private var delimiters = 0
    /// The kept start of each of the first `maxFields` fields, and whether it was cut.
    private(set) var fields: [(bytes: [UInt8], cut: Bool)] = [([], false)]

    init(delimiter: UInt8, maxFields: Int, maxFieldBytes: Int) {
        self.delimiter = delimiter
        self.maxFields = max(1, maxFields)
        self.maxFieldBytes = maxFieldBytes
    }

    var count: Int { delimiters + 1 }

    private mutating func keep(_ b: UInt8) {
        guard delimiters < maxFields else { return }
        if fields[delimiters].bytes.count < maxFieldBytes {
            fields[delimiters].bytes.append(b)
        } else {
            fields[delimiters].cut = true
        }
    }

    private mutating func nextField() {
        delimiters += 1
        if delimiters < maxFields { fields.append(([], false)) }
        state = .fieldStart
    }

    mutating func feed(_ bytes: UnsafeBufferPointer<UInt8>) {
        for b in bytes {
            switch state {
            case .fieldStart:
                if b == CSVByte.quote {
                    state = .quoted
                } else if b == delimiter {
                    nextField()
                } else if b != CSVByte.cr, b != CSVByte.lf {
                    keep(b)
                    state = .unquoted
                }
            case .unquoted:
                if b == delimiter { nextField() } else if b != CSVByte.cr, b != CSVByte.lf { keep(b) }
            case .afterQuoted:
                if b == delimiter { nextField() }
            case .quoted:
                if b == CSVByte.quote { state = .quoteInQuoted } else { keep(b) }
            case .quoteInQuoted:
                if b == CSVByte.quote {
                    keep(b) // an escaped quote
                    state = .quoted
                } else if b == delimiter {
                    nextField()
                } else {
                    state = .afterQuoted
                }
            }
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
/// Thread safety: all methods may be called from any thread. Indexing calls are
/// serialized; reads and queries run concurrently with them.
final class CSVDocument {
    /// Column names, at most `maxColumns` of them.
    let headers: [String]
    /// Columns in the header row, including those beyond `maxColumns` that are not shown.
    let totalColumnCount: Int
    let delimiter: UInt8
    let byteOrderMark: CSVFormatDetector.ByteOrderMark
    /// Cells longer than this many characters are cut off in `rows(_:)` and `rows(in:)`.
    let maxCellLength: Int
    var columnCount: Int { headers.count }
    var fileSize: Int { source.size }

    /// At most this many bytes of a row are read to display it; longer rows are cut.
    static let maxDisplayRowBytes = 1 << 20

    /// At most this many columns are shown, so that a page of rows stays small however
    /// wide the header is (short rows are padded to the column count).
    static let maxColumns = 1_000

    /// Default limit on the file bytes behind one page of rows (see `pageRows`).
    static let maxPageBytes = 4 << 20

    /// Bytes read at a time while converting a UTF-16 file, between cancellation checks.
    static let openChunkSize = 4 << 20

    /// UTF-16 files are converted in memory (up to 1.5 times their size), so larger ones
    /// are refused with `CSVDocumentError.fileTooLarge`.
    static let maxUTF16FileSize = 256 << 20

    /// A read while opening: throws `.cancelled` if cancelled before or during it, and
    /// `.fileChanged` if it returns less than the source's size promises.
    private static func openRead(
        _ source: CSVByteSource, offset: Int, count: Int, _ isCancelled: () -> Bool
    ) throws -> [UInt8] {
        if isCancelled() { throw CSVDocumentError.cancelled }
        let bytes = source.read(offset: offset, count: count)
        if isCancelled() { throw CSVDocumentError.cancelled }
        if bytes.count < max(0, min(count, source.size - offset)) { throw CSVDocumentError.fileChanged }
        return bytes
    }

    /// Converts a UTF-16 file (after its 2-byte byte-order mark) to UTF-8, one chunk at a
    /// time so that no copy of the whole file is held besides the result.
    /// - Returns: the UTF-8 bytes, and whether the source returned less than its size.
    /// - Throws: `.cancelled`; `.unsupportedEncoding` for invalid UTF-16, or `.fileChanged`
    ///   if the text was cut by a short read.
    private static func transcodeUTF16(
        _ source: CSVByteSource, bigEndian: Bool, isCancelled: () -> Bool
    ) throws -> ([UInt8], Bool) {
        var out: [UInt8] = []
        out.reserveCapacity(source.size / 2)
        var pending: [UInt8] = [] // bytes of an incomplete code unit or surrogate pair
        var offset = 2
        var short = false
        var invalid = false
        while offset < source.size, !invalid {
            if isCancelled() { throw CSVDocumentError.cancelled }
            let wanted = min(openChunkSize, source.size - offset)
            let chunk = source.read(offset: offset, count: wanted)
            offset += chunk.count
            short = chunk.count < wanted
            let bytes = pending + chunk
            var units: [UInt16] = []
            units.reserveCapacity(bytes.count / 2)
            var i = 0
            while i + 1 < bytes.count {
                let (hi, lo) = bigEndian ? (bytes[i], bytes[i + 1]) : (bytes[i + 1], bytes[i])
                units.append(UInt16(hi) << 8 | UInt16(lo))
                i += 2
            }
            var keep = bytes.count - i // an odd trailing byte
            if let last = units.last, (0xD800...0xDBFF).contains(last) {
                units.removeLast() // a high surrogate: its pair is in the next chunk
                keep += 2
            }
            pending = Array(bytes.suffix(keep))
            invalid = transcode(units.makeIterator(), from: UTF16.self, to: UTF8.self, stoppingOnError: true) {
                out.append($0)
            }
            if short { break }
        }
        if isCancelled() { throw CSVDocumentError.cancelled }
        if invalid || !pending.isEmpty {
            // A cut in the middle of a character makes valid text undecodable.
            throw short ? CSVDocumentError.fileChanged : CSVDocumentError.unsupportedEncoding
        }
        return (out, short)
    }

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
    private var sourceChanged = false
    private var lastRowEnd: (fileRow: Int, offset: Int)? // where the last `pageRows` call stopped

    // Guarded by `indexLock`:
    private let indexLock = NSLock()
    private var indexScanner: CSVRowBoundaryScanner
    private var indexOffset: Int

    /// - Parameters:
    ///   - delimiter: the field separator, or `nil` to detect it from the start of the file.
    ///   - preferredDelimiter: used to break ties when detecting, e.g. tab for a `.tsv` file.
    ///   - isCancelled: checked between reads while opening; opening then throws
    ///     `CSVDocumentError.cancelled`. Converting a UTF-16 file reads it whole, and a
    ///     header can be long, so opening is not always quick.
    init(
        source: CSVByteSource, delimiter: UInt8? = nil, preferredDelimiter: UInt8? = nil,
        maxCellLength: Int = 2_000, checkpointStride: Int = 32, indexChunkSize: Int = 4 << 20,
        isCancelled: () -> Bool = { false }
    ) throws {
        var source = source
        var openedShort = false
        // Every read while opening goes through `openRead` (or checks the same way), so that a
        // file that changes or a cancellation during any of them stops the opening.
        var bom = try Self.openRead(source, offset: 0, count: 4, isCancelled)
            .withUnsafeBufferPointer { CSVFormatDetector.byteOrderMark(of: $0) }
        if bom == .utf16LE || bom == .utf16BE {
            // Slow path: UTF-16 cannot be scanned bytewise, so the whole file is converted to
            // UTF-8 in memory, a chunk at a time. Large files are refused rather than loaded.
            guard source.size <= Self.maxUTF16FileSize else { throw CSVDocumentError.fileTooLarge }
            let (utf8, short) = try Self.transcodeUTF16(source, bigEndian: bom == .utf16BE, isCancelled: isCancelled)
            openedShort = short
            source = CSVMemorySource(utf8)
            bom = .none
        }
        self.source = source
        self.byteOrderMark = bom
        self.dataStart = bom.length
        self.maxCellLength = maxCellLength
        self.checkpointStride = max(1, checkpointStride)
        self.indexChunkSize = max(1, indexChunkSize)

        let sample = try Self.openRead(source, offset: dataStart, count: 16 << 10, isCancelled)
        let isWholeFile = dataStart + sample.count >= source.size
        let delim = delimiter ?? sample.withUnsafeBufferPointer {
            CSVFormatDetector.detectDelimiter(in: $0, isWholeFile: isWholeFile, preferred: preferredDelimiter)
        }
        self.delimiter = delim
        self.indexScanner = CSVRowBoundaryScanner(delimiter: delim, startOffset: dataStart)
        self.indexOffset = dataStart

        var headerCancelled = false
        var headerScanShort = false
        let headerRanges = Self.rowRanges(
            in: source, delimiter: delim, from: dataStart, skip: 0, count: 1,
            isCancelled: isCancelled, onCancel: { headerCancelled = true }, onShortRead: { headerScanShort = true })
        if headerCancelled || isCancelled() { throw CSVDocumentError.cancelled }
        // A short read would hide columns, or the whole header.
        if headerScanShort { throw CSVDocumentError.fileChanged }
        if let headerRange = headerRanges.first {
            if headerRange.count <= Self.maxDisplayRowBytes {
                let bytes = try Self.openRead(source, offset: headerRange.lowerBound, count: headerRange.count, isCancelled)
                (headers, totalColumnCount) = bytes.withUnsafeBufferPointer {
                    Self.fields(of: $0, delimiter: delim, maxLength: maxCellLength, maxFields: Self.maxColumns)
                }
            } else {
                // A very long header is read a chunk at a time, keeping the start of each
                // name shown, so that it is never held in memory whole.
                var reader = CSVStreamingFieldReader(
                    delimiter: delim, maxFields: Self.maxColumns,
                    maxFieldBytes: maxCellLength > Int.max / 4 ? Int.max : maxCellLength * 4 + 4)
                var offset = headerRange.lowerBound
                while offset < headerRange.upperBound {
                    let chunk = try Self.openRead(
                        source, offset: offset, count: min(256 << 10, headerRange.upperBound - offset), isCancelled)
                    chunk.withUnsafeBufferPointer { reader.feed($0) }
                    offset += chunk.count
                }
                totalColumnCount = reader.count
                headers = reader.fields.map { field in
                    field.bytes.withUnsafeBufferPointer { buffer in
                        guard field.cut else { return Self.displayText(buffer, maxLength: maxCellLength) }
                        // Do not decode a character cut in two.
                        let head = UnsafeBufferPointer(rebasing: buffer[0..<CSVTextDecoder.cutPoint(buffer, at: buffer.count)])
                        let text = Self.displayText(head, maxLength: maxCellLength)
                        return text.hasSuffix("…") ? text : text + "…"
                    }
                }
            }
        } else {
            headers = []
            totalColumnCount = 0
        }
        sourceChanged = openedShort
    }

    /// Opens a file; a `.tsv` or `.tab` file prefers tab when the delimiter is detected.
    convenience init(url: URL, delimiter: UInt8? = nil) throws {
        let ext = url.pathExtension.lowercased()
        let preferred: UInt8? = (ext == "tsv" || ext == "tab") ? 0x09 : nil
        try self.init(source: CSVFileSource(url: url), delimiter: delimiter, preferredDelimiter: preferred)
    }

    // MARK: Index

    struct IndexStatus: Equatable {
        /// Data rows (header excluded) whose position is known.
        var rowCount: Int
        var bytesScanned: Int
        var totalBytes: Int
        var isComplete: Bool
        /// Part of the file could not be read (e.g. it shrank since it was opened), while
        /// indexing, reading rows or running a query. From then on, rows returned by this
        /// document may be missing, cut short or wrong: callers should stop showing them and
        /// open the file again (the Quick Look preview asks the user to reopen it).
        var sourceChanged: Bool = false

        var fraction: Double { totalBytes == 0 ? 1 : min(1, Double(bytesScanned) / Double(totalBytes)) }
    }

    var indexStatus: IndexStatus {
        lock.lock()
        defer { lock.unlock() }
        return IndexStatus(
            rowCount: max(0, fileRowCount - 1), bytesScanned: indexedBytes,
            totalBytes: source.size, isComplete: indexComplete, sourceChanged: sourceChanged)
    }

    /// Indexes the next chunk of the file.
    /// - Returns: `true` while more of the file remains to be indexed.
    @discardableResult
    func indexNextChunk() -> Bool {
        indexLock.lock()
        defer { indexLock.unlock() }

        lock.lock()
        let done = indexComplete
        var rowNumber = fileRowCount
        lock.unlock()
        if done { return false }

        let expected = min(indexChunkSize, max(0, source.size - indexOffset))
        let chunk = source.read(offset: indexOffset, count: indexChunkSize)
        let shortRead = chunk.count < expected
        var newCheckpoints: [Int] = []
        let stride = checkpointStride
        let onRow: (Range<Int>) -> Bool = { range in
            if rowNumber % stride == 0 { newCheckpoints.append(range.lowerBound) }
            rowNumber += 1
            return true
        }
        chunk.withUnsafeBufferPointer { _ = indexScanner.feed($0, base: indexOffset, onRow: onRow) }
        indexOffset += chunk.count
        let atEnd = shortRead || indexOffset >= source.size
        if atEnd && !shortRead { indexScanner.finish(at: indexOffset, onRow: onRow) }

        lock.lock()
        checkpoints.append(contentsOf: newCheckpoints)
        fileRowCount = rowNumber
        indexedBytes = indexOffset
        indexComplete = atEnd
        if shortRead { sourceChanged = true }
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
    ///
    /// `isCancelled` is checked between reads; a cancelled call returns `[]`.
    func rows(_ range: Range<Int>, isCancelled: () -> Bool = { false }) -> [[String]] {
        pageRows(range, maxBytes: .max, isCancelled: isCancelled).rows
    }

    /// Rows of a filtered or sorted view, by position in the view.
    func rows(in view: CSVRowView, _ range: Range<Int>) -> [[String]] {
        pageRows(in: view, range, maxBytes: .max).rows
    }

    /// Like `rows(_:)`, but stops once the rows read add up to more than `maxBytes` of the
    /// file (at least one row is returned), so that a page of rows stays small however
    /// long its rows are. `cut` is true if rows were left out for that reason; ask for
    /// the rest in another call.
    ///
    /// `maxCellLength` overrides the document's for these rows (pages can carry less text
    /// than a single cell shown in full).
    func pageRows(
        _ range: Range<Int>, maxBytes: Int = CSVDocument.maxPageBytes, maxCellLength: Int? = nil,
        isCancelled: () -> Bool = { false }
    ) -> (rows: [[String]], cut: Bool) {
        let cellLength = maxCellLength ?? self.maxCellLength
        lock.lock()
        let available = max(0, fileRowCount - 1)
        let lo = max(0, min(range.lowerBound, available))
        let hi = max(lo, min(range.upperBound, available))
        let firstFileRow = lo + 1
        let checkpointIndex = firstFileRow / checkpointStride
        var start = lo < hi ? checkpoints[checkpointIndex] : 0
        var skip = firstFileRow - checkpointIndex * checkpointStride
        // Continue from where the previous call ended if that is nearer than the checkpoint,
        // so that fetching the rest of a range of long rows does not read them again.
        if let end = lastRowEnd, end.fileRow <= firstFileRow, end.fileRow > checkpointIndex * checkpointStride {
            start = end.offset
            skip = firstFileRow - end.fileRow
        }
        lock.unlock()
        guard lo < hi else { return ([], false) }

        var cut = false
        let ranges = Self.rowRanges(
            in: source, delimiter: delimiter, from: start,
            skip: skip, count: hi - lo,
            isCancelled: isCancelled, onShortRead: { noteSourceChanged() },
            maxBytes: maxBytes, onBudgetReached: { cut = true })
        guard let first = ranges.first, let last = ranges.last, !isCancelled() else { return ([], false) }
        lock.lock()
        lastRowEnd = (firstFileRow + ranges.count, last.upperBound)
        lock.unlock()
        let spanLength = last.upperBound - first.lowerBound
        guard spanLength <= Self.maxDisplayRowBytes else {
            // Some rows are very long: read each one separately, cut to a bounded size.
            var out: [[String]] = []
            for r in ranges {
                if isCancelled() { return ([], false) }
                out.append(displayRow(at: r, maxLength: cellLength))
            }
            return (out, cut)
        }
        let span = source.read(offset: first.lowerBound, count: spanLength)
        if span.count < spanLength { noteSourceChanged() }
        let rows = span.withUnsafeBufferPointer { buffer in
            // After a short read (the file shrank) rows that were not read in full are left out.
            ranges.prefix { $0.upperBound - first.lowerBound <= buffer.count }.map { r in
                let lo = r.lowerBound - first.lowerBound
                let hi = r.upperBound - first.lowerBound
                return displayRow(UnsafeBufferPointer(rebasing: buffer[lo..<hi]), cut: false, maxLength: cellLength)
            }
        }
        return (rows, cut)
    }

    /// Like `rows(in:_:)`, limited to about `maxBytes` of the file as `pageRows(_:)` is.
    func pageRows(
        in view: CSVRowView, _ range: Range<Int>, maxBytes: Int = CSVDocument.maxPageBytes, maxCellLength: Int? = nil
    ) -> (rows: [[String]], cut: Bool) {
        let lo = max(0, min(range.lowerBound, view.count))
        let hi = max(lo, min(range.upperBound, view.count))
        let all = Array(view.byteRanges[lo..<hi])
        let ranges = Self.budgetPrefix(all, maxBytes: maxBytes)
        let cellLength = maxCellLength ?? self.maxCellLength
        return (ranges.map { displayRow(at: $0, maxLength: cellLength) }, ranges.count < all.count)
    }

    /// The leading rows whose displayed bytes add up to at most `maxBytes`; at least one.
    private static func budgetPrefix(_ ranges: [Range<Int>], maxBytes: Int) -> ArraySlice<Range<Int>> {
        var total = 0
        var n = 0
        for r in ranges {
            total += min(r.count, maxDisplayRowBytes)
            if n > 0, total > maxBytes { break }
            n += 1
        }
        return ranges.prefix(n)
    }

    private func displayRow(at range: Range<Int>, maxLength: Int) -> [String] {
        let cap = Self.maxDisplayRowBytes
        // Three extra bytes show whether only the line break lies beyond the cap, and
        // whether a character at the cap continues past it.
        let wanted = min(range.count, cap + 3)
        let bytes = source.read(offset: range.lowerBound, count: wanted)
        if bytes.count < wanted { noteSourceChanged() }
        return bytes.withUnsafeBufferPointer { buffer in
            if buffer.count == range.count {
                // The whole row was read. It counts as complete if it fits, or if only its
                // line break lies beyond the cap (a real one, not inside an open quote).
                let onlyLineBreakBeyond = buffer.dropFirst(min(cap, buffer.count))
                    .allSatisfy { $0 == CSVByte.cr || $0 == CSVByte.lf }
                if buffer.count <= cap || (onlyLineBreakBeyond && endsWithRowTerminator(buffer)) {
                    return displayRow(buffer, cut: false, maxLength: maxLength)
                }
            }
            let end = CSVTextDecoder.cutPoint(buffer, at: min(cap, buffer.count))
            return displayRow(UnsafeBufferPointer(rebasing: buffer[0..<end]), cut: true, maxLength: maxLength)
        }
    }

    /// Whether a complete row ends with a line break outside quotes (rather than at the end
    /// of the file inside an unterminated quoted field).
    private func endsWithRowTerminator(_ row: UnsafeBufferPointer<UInt8>) -> Bool {
        var scanner = CSVRowBoundaryScanner(delimiter: delimiter, startOffset: 0)
        var end = -1
        scanner.feed(row, base: 0) { end = $0.upperBound; return false }
        return end == row.count
    }

    private func noteSourceChanged() {
        lock.lock()
        sourceChanged = true
        lock.unlock()
    }

    /// - Parameter cut: `bytes` is only the start of the row; its last field is marked as
    ///   cut and the fields after it are shown as "…".
    private func displayRow(_ bytes: UnsafeBufferPointer<UInt8>, cut: Bool, maxLength: Int) -> [String] {
        let n = columnCount
        var (row, total) = Self.fields(of: bytes, delimiter: delimiter, maxLength: maxLength, maxFields: n)
        // Mark the cut unless it lies in a column that is not shown.
        if cut, total <= n, let last = row.last, !last.hasSuffix("…") { row[row.count - 1] = last + "…" }
        if row.count < n {
            row.append(contentsOf: repeatElement(cut ? "…" : "", count: n - row.count))
        } else if row.count > n {
            row.removeLast(row.count - n)
        }
        return row
    }

    static func fields(of bytes: UnsafeBufferPointer<UInt8>, delimiter: UInt8, maxLength: Int) -> [String] {
        fields(of: bytes, delimiter: delimiter, maxLength: maxLength, maxFields: .max).fields
    }

    /// The first `maxFields` fields as text, and how many fields the row has.
    static func fields(
        of bytes: UnsafeBufferPointer<UInt8>, delimiter: UInt8, maxLength: Int, maxFields: Int
    ) -> (fields: [String], total: Int) {
        var out: [String] = []
        var total = 0
        CSVRowParser.parseRow(bytes, delimiter: delimiter) { field in
            if total < maxFields { out.append(displayText(field, maxLength: maxLength)) }
            total += 1
        }
        return (out, total)
    }

    /// The field as text, cut to `maxLength` characters plus "…". Only a bounded prefix of a
    /// long field is decoded.
    static func displayText(_ field: UnsafeBufferPointer<UInt8>, maxLength: Int) -> String {
        // Byte count bounds character count, so only long fields need cutting.
        guard field.count > maxLength else { return CSVTextDecoder.string(field) }
        let maxBytes = maxLength > Int.max / 4 ? Int.max : maxLength * 4
        let head = CSVTextDecoder.prefix(field, maxBytes: maxBytes)
        let s = CSVTextDecoder.string(head)
        if s.count > maxLength { return String(s.prefix(maxLength)) + "…" }
        return head.count < field.count ? s + "…" : s
    }

    /// Scans from `offset` (which must be a row start), skips `skip` rows and returns the
    /// byte ranges of the next `count` rows (fewer at the end of the file).
    /// `onShortRead` is called if the source returns less than it should (the file shrank).
    /// `isCancelled` is checked before each read; if it returns true the scan stops, calls
    /// `onCancel` and returns the ranges found so far.
    static func rowRanges(
        in source: CSVByteSource, delimiter: UInt8, from offset: Int, skip: Int, count: Int,
        chunkSize: Int = 256 << 10, isCancelled: () -> Bool = { false }, onCancel: () -> Void = {},
        onShortRead: () -> Void = {}, maxBytes: Int = .max, onBudgetReached: () -> Void = {}
    ) -> [Range<Int>] {
        var scanner = CSVRowBoundaryScanner(delimiter: delimiter, startOffset: offset)
        var ranges: [Range<Int>] = []
        ranges.reserveCapacity(count)
        var toSkip = skip
        var position = offset
        var budget = 0
        var budgetReached = false
        var rowStart = offset // where the row being scanned starts (or blank lines before it)
        let onRow: (Range<Int>) -> Bool = { range in
            rowStart = range.upperBound
            if toSkip > 0 {
                toSkip -= 1
                return true
            }
            // Stop at the row that would take the rows past `maxBytes` (keeping at least one),
            // so that the rest of a long range is not read.
            budget += min(range.count, maxDisplayRowBytes)
            if !ranges.isEmpty, budget > maxBytes {
                budgetReached = true
                return false
            }
            ranges.append(range)
            return ranges.count < count
        }
        guard count > 0 else { return [] }
        while true {
            if isCancelled() {
                onCancel()
                return ranges
            }
            let expected = min(chunkSize, max(0, source.size - position))
            let chunk = source.read(offset: position, count: chunkSize)
            let shortRead = chunk.count < expected
            if shortRead { onShortRead() }
            let keepGoing = chunk.withUnsafeBufferPointer { scanner.feed($0, base: position, onRow: onRow) }
            if !keepGoing {
                if budgetReached { onBudgetReached() }
                return ranges
            }
            position += chunk.count
            // A row that is already longer than what is left of the budget is not read to
            // its end (it would be left out anyway).
            if !ranges.isEmpty, min(position - rowStart, maxDisplayRowBytes) > maxBytes - budget {
                onBudgetReached()
                return ranges
            }
            if chunk.count < chunkSize {
                // At the real end of the file the last row counts even without a line
                // break; after a short read (the file shrank) it may be incomplete.
                if !shortRead { scanner.finish(at: position, onRow: onRow) }
                if budgetReached { onBudgetReached() }
                return ranges
            }
        }
    }

    // MARK: Filter and sort

    /// Builds the row list for a filter and/or sort by reading the whole file once.
    ///
    /// The filter matches inside single fields, ignoring case, as the fields are displayed
    /// (quotes unescaped, same text encoding). The sort puts blank cells last in both
    /// directions and keeps file order for equal cells; see `CSVSortKey` for the order.
    ///
    /// - Parameters:
    ///   - limit: consider only the first `limit` data rows.
    /// - Returns: `nil` if cancelled.
    func makeView(
        filter: String, sortColumn: Int?, ascending: Bool, limit: Int = .max,
        isCancelled: () -> Bool = { false }
    ) -> CSVRowView? {
        if isCancelled() { return nil }
        let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        var ids: [Int32] = []
        var ranges: [Range<Int>] = []
        var keys: [CSVSortKey] = []
        let shown = columnCount
        let sortCol = sortColumn.flatMap { $0 >= 0 && $0 < shown ? $0 : nil }
        let delim = delimiter
        var cancelled = false
        var matcher = CSVTextMatcher(needle)

        Self.forEachRow(
            in: source, delimiter: delim, from: dataStart, isCancelled: isCancelled,
            onShortRead: { noteSourceChanged() }
        ) { fileRow, range, bytes in
            if fileRow == 0 { return true } // header
            let dataRow = fileRow - 1
            if dataRow >= limit { return false }
            if dataRow & 0x3FF == 0, isCancelled() {
                cancelled = true
                return false
            }
            if matcher != nil {
                // Cheap check on the raw row first, then per field so that a match
                // spanning a delimiter or a quote does not count.
                // Only shown columns are searched.
                let rowMayMatch = matcher!.mayMatchRow(bytes, isCancelled: isCancelled)
                var matched = false
                if rowMayMatch {
                    var index = 0
                    CSVRowParser.parseRow(bytes, delimiter: delim) { field in
                        if !matched, index < shown, !matcher!.wasCancelled,
                            matcher!.matchesField(field, isCancelled: isCancelled) {
                            matched = true
                        }
                        index += 1
                    }
                }
                if matcher!.wasCancelled {
                    cancelled = true
                    return false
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
            guard let order = Self.sortedOrder(keys, ascending: ascending, isCancelled: isCancelled) else { return nil }
            ids = order.map { ids[$0] }
            ranges = order.map { ranges[$0] }
        }
        return CSVRowView(rowIDs: ids, byteRanges: ranges)
    }

    /// The order of `keys`: blanks last in both directions, ties in their original order.
    /// - Returns: `nil` if cancelled.
    static func sortedOrder(_ keys: [CSVSortKey], ascending: Bool, isCancelled: () -> Bool) -> [Int]? {
        var order = Array(0..<keys.count)
        // A sort cannot be interrupted, so once cancelled it is made to finish at once:
        // every comparison becomes a cheap integer one. Cancellation is checked every
        // 64k comparisons.
        var comparisons = 0
        var cancelled = false
        order.sort { a, b in
            if cancelled { return a < b }
            comparisons &+= 1
            if comparisons & 0xFFFF == 0, isCancelled() {
                cancelled = true
                return a < b
            }
            let ka = keys[a], kb = keys[b]
            if ka.isEmpty != kb.isEmpty { return kb.isEmpty } // blanks last in both directions
            let c = ka.compare(kb)
            if c != 0 { return ascending ? c < 0 : c > 0 }
            return a < b // stable
        }
        return cancelled || isCancelled() ? nil : order
    }

    /// Reads the file sequentially and calls `body` with each non-blank row's number
    /// (0 = header), byte range and bytes. Return `false` from `body` to stop. Reading also
    /// stops, between chunks, once `isCancelled` returns true.
    static func forEachRow(
        in source: CSVByteSource, delimiter: UInt8, from offset: Int, chunkSize: Int = 8 << 20,
        isCancelled: () -> Bool = { false }, onShortRead: () -> Void = {},
        _ body: (Int, Range<Int>, UnsafeBufferPointer<UInt8>) -> Bool
    ) {
        var scanner = CSVRowBoundaryScanner(delimiter: delimiter, startOffset: offset)
        var buffer: [UInt8] = []   // bytes from `bufferStart` on
        var bufferStart = offset
        var position = offset
        var rowNumber = 0
        var stopped = false
        while !stopped, !isCancelled() {
            let expected = min(chunkSize, max(0, source.size - position))
            let chunk = source.read(offset: position, count: chunkSize)
            let atEnd = chunk.count < chunkSize
            // A short read means the file shrank: its last row may be incomplete, so it is
            // dropped, as the indexer does.
            let shortRead = chunk.count < expected
            if shortRead { onShortRead() }
            buffer.append(contentsOf: chunk)
            let chunkStart = position
            position += chunk.count
            let start = bufferStart
            buffer.withUnsafeBufferPointer { buf in
                // Rows are handed to `body` as soon as they are found, so no list of rows builds up.
                let onRow: (Range<Int>) -> Bool = { r in
                    let slice = UnsafeBufferPointer(rebasing: buf[(r.lowerBound - start)..<(r.upperBound - start)])
                    let goOn = body(rowNumber, r, slice)
                    rowNumber += 1
                    if !goOn { stopped = true }
                    return goOn
                }
                let fresh = UnsafeBufferPointer(rebasing: buf[(chunkStart - start)...])
                scanner.feed(fresh, base: chunkStart, onRow: onRow)
                if atEnd, !shortRead, !stopped { scanner.finish(at: position, onRow: onRow) }
            }
            if atEnd { break }
            // Keep only the unfinished row for the next round.
            let keepFrom = scanner.rowStart
            buffer.removeFirst(keepFrom - bufferStart)
            bufferStart = keepFrom
        }
    }
}

/// Case-insensitive search in field bytes, without decoding them.
///
/// Each character of the needle may appear in any of its byte spellings: lower or upper
/// case, composed or decomposed. A field is searched in the encoding it is displayed in
/// (see `CSVTextDecoder.encoding(of:)`): UTF-8, Windows-1252 or ISO Latin-1. Case mappings that change length, such as "ß" to "SS", are not matched, and
/// accents are significant.
struct CSVTextMatcher {
    /// Per needle character, its possible byte spellings, longest first.
    private let utf8Spellings: [[[UInt8]]]
    private let cp1252Spellings: [[[UInt8]]]
    private let latin1Spellings: [[[UInt8]]]
    /// Both of the above, for the quick check on a raw row.
    private let anySpellings: [[[UInt8]]]
    private let firstUTF8: [Bool]
    private let firstCP1252: [Bool]
    private let firstLatin1: [Bool]
    private let firstAny: [Bool]
    /// Escaped quotes (`""`) differ between a raw row and its fields, so the raw check is skipped.
    private let needleHasQuote: Bool
    // Reused scratch space for the match positions.
    private var ends: [Int] = []
    private var nextEnds: [Int] = []
    /// Bytes compared since cancellation was last checked.
    private var work = 0
    /// A search stopped because `isCancelled` returned true; its result is meaningless.
    private(set) var wasCancelled = false

    /// - Returns: `nil` for an empty needle.
    init?(_ needle: String) {
        guard !needle.isEmpty else { return nil }
        var utf8: [[[UInt8]]] = []
        var cp1252: [[[UInt8]]] = []
        var latin1: [[[UInt8]]] = []
        var any: [[[UInt8]]] = []
        for c in needle {
            // Collect bytes, not Strings: Swift treats composed and decomposed forms as equal.
            var u = Set<[UInt8]>()
            var w = Set<[UInt8]>()
            var l = Set<[UInt8]>()
            for cased in [String(c), String(c).lowercased(), String(c).uppercased()] {
                for form in [cased.precomposedStringWithCanonicalMapping, cased.decomposedStringWithCanonicalMapping] {
                    u.insert(Array(form.utf8))
                    if let data = form.data(using: .windowsCP1252) { w.insert(Array(data)) }
                    if let data = form.data(using: .isoLatin1) { l.insert(Array(data)) }
                }
            }
            func sorted(_ s: Set<[UInt8]>) -> [[UInt8]] { s.filter { !$0.isEmpty }.sorted { $0.count > $1.count } }
            utf8.append(sorted(u))
            cp1252.append(sorted(w))
            latin1.append(sorted(l))
            any.append(sorted(u.union(w).union(l)))
        }
        func firstBytes(_ spellings: [[[UInt8]]]) -> [Bool] {
            var first = [Bool](repeating: false, count: 256)
            for v in spellings[0] { first[Int(v[0])] = true }
            return first
        }
        utf8Spellings = utf8
        cp1252Spellings = cp1252
        latin1Spellings = latin1
        anySpellings = any
        firstUTF8 = firstBytes(utf8)
        firstCP1252 = firstBytes(cp1252)
        firstLatin1 = firstBytes(latin1)
        firstAny = firstBytes(any)
        needleHasQuote = needle.utf8.contains(CSVByte.quote)
    }

    /// Quick check on a raw row: `false` means no field of the row can match.
    /// A long needle against repetitive text can make one search slow, so `isCancelled` is
    /// checked every so many match attempts; see `wasCancelled`.
    mutating func mayMatchRow(_ row: UnsafeBufferPointer<UInt8>, isCancelled: () -> Bool = { false }) -> Bool {
        needleHasQuote || find(in: row, anySpellings, firstAny, isCancelled)
    }

    /// Whether the (unescaped) field contains the needle.
    mutating func matchesField(_ field: UnsafeBufferPointer<UInt8>, isCancelled: () -> Bool = { false }) -> Bool {
        switch CSVTextDecoder.encoding(of: field) {
        case .utf8: return find(in: field, utf8Spellings, firstUTF8, isCancelled)
        case .windows1252: return find(in: field, cp1252Spellings, firstCP1252, isCancelled)
        case .latin1: return find(in: field, latin1Spellings, firstLatin1, isCancelled)
        }
    }

    private mutating func find(
        in haystack: UnsafeBufferPointer<UInt8>, _ spellings: [[[UInt8]]], _ first: [Bool], _ isCancelled: () -> Bool
    ) -> Bool {
        let n = haystack.count
        var i = 0
        while i < n {
            if first[Int(haystack[i])] {
                if match(haystack, at: i, spellings, isCancelled) { return true }
                if wasCancelled { return false }
            }
            i += 1
        }
        return false
    }

    /// Follows every spelling of each needle character in turn, keeping the set of
    /// positions where a partial match can continue. Uses no recursion, so long needles
    /// cannot exhaust the stack.
    private mutating func match(
        _ haystack: UnsafeBufferPointer<UInt8>, at start: Int, _ spellings: [[[UInt8]]], _ isCancelled: () -> Bool
    ) -> Bool {
        let n = haystack.count
        ends.removeAll(keepingCapacity: true)
        ends.append(start)
        for options in spellings {
            // Check about every million bytes compared: often enough to stop a slow search
            // at once, even within one long attempt, and rarely enough to cost nothing.
            if work >= 1 << 20 {
                work = 0
                if isCancelled() {
                    wasCancelled = true
                    return false
                }
            }
            nextEnds.removeAll(keepingCapacity: true)
            for p in ends {
                for v in options where p + v.count <= n {
                    var k = 0
                    while k < v.count, haystack[p + k] == v[k] { k += 1 }
                    work += k + 1
                    if k == v.count, !nextEnds.contains(p + v.count) { nextEnds.append(p + v.count) }
                }
            }
            if nextEnds.isEmpty { return false }
            swap(&ends, &nextEnds)
        }
        return true
    }
}

/// The rows that pass a filter, in sort order.
struct CSVRowView {
    /// Data row numbers (0 = first row after the header).
    let rowIDs: [Int32]
    let byteRanges: [Range<Int>]
    var count: Int { rowIDs.count }
}

/// Sort key. Ascending order puts numbers (by value) before text; text sorts ignoring case
/// and accents. Descending order is the exact reverse (text first), as in spreadsheets.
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
