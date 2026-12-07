import Foundation

// Byte-level CSV tokenizer.
//
// All structural characters (quote, delimiter, CR, LF) are ASCII, so the file can be
// scanned as raw bytes without decoding it first. This works for UTF-8 and for
// single-byte encodings such as Windows-1252. UTF-16 files are transcoded to UTF-8
// before scanning (see `CSVDocument`).
//
// Quoting rules (unchanged from the original String-based parser):
// - A field that starts with `"` is quoted: it runs to the next lone `"`, `""` is an
//   escaped quote, and delimiters and line breaks inside it are literal.
// - Bytes between a closing quote and the next delimiter or line break are dropped.
// - A `"` that is not at the start of a field is a literal character.
// - CR, LF and CRLF all end a row.
// - A row consisting of a single empty field (an empty line or `""`) is skipped.

enum CSVByte {
    static let quote: UInt8 = 0x22
    static let cr: UInt8 = 0x0D
    static let lf: UInt8 = 0x0A
}

/// Incremental scanner that finds row boundaries without materialising fields.
///
/// Feed it consecutive buffers of the file; it reports the byte range of every
/// non-blank row. Its state survives buffer boundaries, so a quoted field, a `""`
/// escape or a CRLF may be split across buffers.
struct CSVRowBoundaryScanner {
    private enum State: UInt8 { case fieldStart, unquoted, quoted, quoteInQuoted, afterQuoted }

    let delimiter: UInt8
    private var state: State = .fieldStart
    private var rowHasContent = false
    private var swallowLF = false
    /// Absolute offset of the row currently being scanned.
    private(set) var rowStart: Int

    init(delimiter: UInt8, startOffset: Int) {
        self.delimiter = delimiter
        self.rowStart = startOffset
    }

    /// Scans `bytes`, which start at absolute file offset `base`.
    ///
    /// `onRow` receives each completed non-blank row as `start..<end`, where `end`
    /// is the offset just past the row's line break. Return `false` from `onRow` to stop;
    /// the scanner is then positioned at the start of the next row.
    /// - Returns: `false` if `onRow` stopped the scan.
    @discardableResult
    mutating func feed(_ bytes: UnsafeBufferPointer<UInt8>, base: Int, onRow: (Range<Int>) -> Bool) -> Bool {
        let delim = delimiter
        var i = 0
        let n = bytes.count
        if swallowLF, n > 0 {
            swallowLF = false
            if bytes[0] == CSVByte.lf {
                rowStart = base + 1
                i = 1
            }
        }
        while i < n {
            let b = bytes[i]
            switch state {
            case .fieldStart:
                if b == CSVByte.quote {
                    state = .quoted
                } else if b == delim {
                    rowHasContent = true
                } else if b == CSVByte.lf || b == CSVByte.cr {
                    if !endRow(at: base + i, byte: b, bytes: bytes, index: &i, base: base, onRow: onRow) { return false }
                    continue
                } else {
                    rowHasContent = true
                    state = .unquoted
                }
            case .unquoted:
                if b == delim {
                    state = .fieldStart
                } else if b == CSVByte.lf || b == CSVByte.cr {
                    if !endRow(at: base + i, byte: b, bytes: bytes, index: &i, base: base, onRow: onRow) { return false }
                    continue
                }
            case .quoted:
                if b == CSVByte.quote {
                    state = .quoteInQuoted
                } else {
                    rowHasContent = true
                }
            case .quoteInQuoted:
                if b == CSVByte.quote {
                    rowHasContent = true
                    state = .quoted
                } else if b == delim {
                    rowHasContent = true
                    state = .fieldStart
                } else if b == CSVByte.lf || b == CSVByte.cr {
                    if !endRow(at: base + i, byte: b, bytes: bytes, index: &i, base: base, onRow: onRow) { return false }
                    continue
                } else {
                    state = .afterQuoted
                }
            case .afterQuoted:
                if b == delim {
                    rowHasContent = true
                    state = .fieldStart
                } else if b == CSVByte.lf || b == CSVByte.cr {
                    if !endRow(at: base + i, byte: b, bytes: bytes, index: &i, base: base, onRow: onRow) { return false }
                    continue
                }
            }
            i += 1
        }
        return true
    }

    /// Reports the final row if the file does not end with a line break.
    mutating func finish(at endOffset: Int, onRow: (Range<Int>) -> Bool) {
        if rowHasContent {
            _ = onRow(rowStart..<endOffset)
        }
        rowHasContent = false
        state = .fieldStart
        rowStart = endOffset
    }

    // Handles a line break at `bytes[index]`; advances `index` past it (and past the LF of a CRLF).
    private mutating func endRow(
        at offset: Int, byte: UInt8, bytes: UnsafeBufferPointer<UInt8>, index: inout Int, base: Int,
        onRow: (Range<Int>) -> Bool
    ) -> Bool {
        var end = offset + 1
        index += 1
        if byte == CSVByte.cr {
            if index < bytes.count {
                if bytes[index] == CSVByte.lf {
                    end += 1
                    index += 1
                }
            } else {
                swallowLF = true
            }
        }
        let start = rowStart
        let hadContent = rowHasContent
        rowStart = end
        rowHasContent = false
        state = .fieldStart
        if hadContent {
            return onRow(start..<end)
        }
        return true
    }
}

/// Splits one complete row into fields.
enum CSVRowParser {
    /// Parses the row at the start of `bytes`, calling `field` once per field with its
    /// unescaped bytes. The row ends at the first unquoted line break or at the end of `bytes`.
    /// - Returns: the number of bytes consumed, including the line break.
    @discardableResult
    static func parseRow(
        _ bytes: UnsafeBufferPointer<UInt8>, delimiter: UInt8,
        field: (UnsafeBufferPointer<UInt8>) -> Void
    ) -> Int {
        let n = bytes.count
        var i = 0
        var scratch: [UInt8] = []
        while true {
            if i < n, bytes[i] == CSVByte.quote {
                // Quoted field.
                i += 1
                let contentStart = i
                var hasEscapes = false
                var contentEnd = n
                while i < n {
                    if bytes[i] == CSVByte.quote {
                        if i + 1 < n, bytes[i + 1] == CSVByte.quote {
                            hasEscapes = true
                            i += 2
                            continue
                        }
                        contentEnd = i
                        i += 1
                        break
                    }
                    i += 1
                }
                if hasEscapes {
                    scratch.removeAll(keepingCapacity: true)
                    var j = contentStart
                    while j < contentEnd {
                        let b = bytes[j]
                        scratch.append(b)
                        j += (b == CSVByte.quote && j + 1 < contentEnd && bytes[j + 1] == CSVByte.quote) ? 2 : 1
                    }
                    scratch.withUnsafeBufferPointer { field($0) }
                } else {
                    field(UnsafeBufferPointer(rebasing: bytes[contentStart..<contentEnd]))
                }
                // Drop anything between the closing quote and the next delimiter or line break.
                while i < n, bytes[i] != delimiter, bytes[i] != CSVByte.lf, bytes[i] != CSVByte.cr { i += 1 }
            } else {
                let start = i
                while i < n, bytes[i] != delimiter, bytes[i] != CSVByte.lf, bytes[i] != CSVByte.cr { i += 1 }
                field(UnsafeBufferPointer(rebasing: bytes[start..<i]))
            }
            if i >= n { return n }
            if bytes[i] == delimiter {
                i += 1
                continue
            }
            // Line break.
            if bytes[i] == CSVByte.cr, i + 1 < n, bytes[i + 1] == CSVByte.lf { return i + 2 }
            return i + 1
        }
    }
}

/// Turns field bytes into Strings.
///
/// Each field is decoded as UTF-8; a field that is not valid UTF-8 falls back to
/// Windows-1252, then ISO Latin-1. Deciding per field means a stray Latin-1 byte late
/// in an otherwise UTF-8 file only affects that cell.
enum CSVTextDecoder {
    /// The encoding a field is shown in.
    enum FieldEncoding { case utf8, windows1252, latin1 }

    static func string(_ bytes: UnsafeBufferPointer<UInt8>) -> String {
        if bytes.isEmpty { return "" }
        if isASCII(bytes) { return String(decoding: bytes, as: UTF8.self) }
        if let s = String(bytes: bytes, encoding: .utf8) { return s }
        if let s = String(bytes: bytes, encoding: .windowsCP1252) { return s }
        return String(bytes: bytes, encoding: .isoLatin1) ?? String(decoding: bytes, as: UTF8.self)
    }

    /// The encoding `string(_:)` uses for these bytes (ASCII counts as UTF-8).
    static func encoding(of bytes: UnsafeBufferPointer<UInt8>) -> FieldEncoding {
        if isASCII(bytes) || String(bytes: bytes, encoding: .utf8) != nil { return .utf8 }
        return String(bytes: bytes, encoding: .windowsCP1252) != nil ? .windows1252 : .latin1
    }

    static func isASCII(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        for b in bytes where b >= 0x80 { return false }
        return true
    }

    /// The first `maxBytes` bytes of `bytes`, shortened so that a UTF-8 character is not cut.
    static func prefix(_ bytes: UnsafeBufferPointer<UInt8>, maxBytes: Int) -> UnsafeBufferPointer<UInt8> {
        guard bytes.count > maxBytes else { return bytes }
        return UnsafeBufferPointer(rebasing: bytes[0..<cutPoint(bytes, at: maxBytes)])
    }

    /// Where to cut `bytes` at or before `end` without splitting a UTF-8 character.
    ///
    /// The bytes after `end` decide: the last character is only moved out if, together with
    /// them, it is a valid UTF-8 character. A byte such as Windows-1252 "é" (E9) followed by
    /// ASCII, or "À" (C0) followed by "¡" (A1), is kept.
    static func cutPoint(_ bytes: UnsafeBufferPointer<UInt8>, at end: Int) -> Int {
        guard end > 0, end < bytes.count else { return min(max(end, 0), bytes.count) }
        var back = 0
        while back < 3, end - back - 1 >= 0, bytes[end - back - 1] & 0xC0 == 0x80 { back += 1 }
        let lead = end - back - 1
        guard lead >= 0 else { return end }
        let b = bytes[lead]
        let length = b >= 0xF0 ? 4 : (b >= 0xE0 ? 3 : (b >= 0xC0 ? 2 : 1))
        guard length > back + 1 else { return end }
        // Move the cut only if the bytes from `lead` form one valid UTF-8 character that
        // continues past `end`; anything else is not UTF-8 there and stays.
        guard lead + length <= bytes.count else { return end }
        let character = UnsafeBufferPointer(rebasing: bytes[lead..<(lead + length)])
        return String(bytes: character, encoding: .utf8) != nil ? lead : end
    }
}

enum CSVFormatDetector {
    static let delimiterCandidates: [UInt8] = [0x2C, 0x09, 0x3B, 0x7C] // , \t ; |

    /// Picks the candidate that splits the sample's rows most consistently.
    ///
    /// For each candidate (and `preferred`, if it is not one of them) the sample is split
    /// into rows and fields with the normal quoting rules. A candidate scores one point for
    /// every row with as many fields as the first row, provided the first row has at least
    /// two. The highest score wins. Ties go, in order, to `preferred` (e.g. tab for a `.tsv`
    /// file), to the candidate with fewer misplaced quotes (a `"` inside an unquoted field,
    /// or text after a closing quote: signs that the field was split in the wrong place), to
    /// the candidate giving more fields, and to the earlier candidate. A sample that no
    /// candidate splits gives `preferred`, or a comma.
    /// - Parameter isWholeFile: the sample ends where the file ends, so its last row is complete.
    static func detectDelimiter(
        in sample: UnsafeBufferPointer<UInt8>, isWholeFile: Bool = false, preferred: UInt8? = nil,
        maxRows: Int = 100
    ) -> UInt8 {
        var candidates = delimiterCandidates
        if let p = preferred, !candidates.contains(p) { candidates.append(p) }
        // Larger is better, compared in order.
        var best: (rank: [Int], delimiter: UInt8)?
        for candidate in candidates {
            var rows: [Range<Int>] = []
            var scanner = CSVRowBoundaryScanner(delimiter: candidate, startOffset: 0)
            let stopped = !scanner.feed(sample, base: 0) { rows.append($0); return rows.count < maxRows }
            // The last row counts if it is complete (the file ends there) or if it is the only one.
            if !stopped, isWholeFile || rows.isEmpty { scanner.finish(at: sample.count) { rows.append($0); return true } }
            var expected = 0
            var score = 0
            var misplacedQuotes = 0
            for (i, r) in rows.enumerated() {
                let row = UnsafeBufferPointer(rebasing: sample[r])
                let fields = fieldCount(row, delimiter: candidate, misplacedQuotes: &misplacedQuotes)
                if i == 0 {
                    guard fields >= 2 else { break }
                    expected = fields
                }
                if fields == expected { score += 1 }
            }
            guard score > 0 else { continue }
            let rank = [score, candidate == preferred ? 1 : 0, -misplacedQuotes, expected]
            if best.map({ $0.rank.lexicographicallyPrecedes(rank) }) ?? true { best = (rank, candidate) }
        }
        return best?.delimiter ?? preferred ?? delimiterCandidates[0]
    }

    /// Counts the fields of one row as `CSVRowParser` splits it, adding to `misplacedQuotes`
    /// each quote inside an unquoted field and each closing quote followed by other text.
    static func fieldCount(_ row: UnsafeBufferPointer<UInt8>, delimiter: UInt8, misplacedQuotes: inout Int) -> Int {
        let n = row.count
        var i = 0
        var fields = 0
        while true {
            fields += 1
            if i < n, row[i] == CSVByte.quote {
                i += 1
                while i < n {
                    if row[i] == CSVByte.quote {
                        if i + 1 < n, row[i + 1] == CSVByte.quote { i += 2; continue }
                        i += 1
                        break
                    }
                    i += 1
                }
                if i < n, row[i] != delimiter, row[i] != CSVByte.lf, row[i] != CSVByte.cr { misplacedQuotes += 1 }
                while i < n, row[i] != delimiter, row[i] != CSVByte.lf, row[i] != CSVByte.cr { i += 1 }
            } else {
                while i < n, row[i] != delimiter, row[i] != CSVByte.lf, row[i] != CSVByte.cr {
                    if row[i] == CSVByte.quote { misplacedQuotes += 1 }
                    i += 1
                }
            }
            if i >= n || row[i] != delimiter { return fields }
            i += 1
        }
    }

    enum ByteOrderMark: Equatable {
        case none, utf8, utf16LE, utf16BE

        var length: Int {
            switch self {
            case .none: return 0
            case .utf8: return 3
            case .utf16LE, .utf16BE: return 2
            }
        }
    }

    static func byteOrderMark(of prefix: UnsafeBufferPointer<UInt8>) -> ByteOrderMark {
        if prefix.count >= 3, prefix[0] == 0xEF, prefix[1] == 0xBB, prefix[2] == 0xBF { return .utf8 }
        if prefix.count >= 2 {
            if prefix[0] == 0xFF, prefix[1] == 0xFE { return .utf16LE }
            if prefix[0] == 0xFE, prefix[1] == 0xFF { return .utf16BE }
        }
        return .none
    }
}
