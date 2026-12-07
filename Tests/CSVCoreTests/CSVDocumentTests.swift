import XCTest
@testable import CSVCore

final class CSVDocumentTests: XCTestCase {

    // MARK: Helpers

    private func document(
        _ text: String, delimiter: UInt8? = nil, stride: Int = 32, chunk: Int = 4 << 20, maxCell: Int = .max
    ) throws -> CSVDocument {
        try document(Array(text.utf8), delimiter: delimiter, stride: stride, chunk: chunk, maxCell: maxCell)
    }

    private func document(
        _ bytes: [UInt8], delimiter: UInt8? = nil, stride: Int = 32, chunk: Int = 4 << 20, maxCell: Int = .max
    ) throws -> CSVDocument {
        let doc = try CSVDocument(
            source: CSVMemorySource(bytes), delimiter: delimiter, maxCellLength: maxCell,
            checkpointStride: stride, indexChunkSize: chunk)
        doc.buildIndex()
        return doc
    }

    private func allRows(_ doc: CSVDocument) -> [[String]] {
        doc.rows(0..<doc.indexStatus.rowCount)
    }

    // MARK: Parsing rules

    func testQuotingAndLineBreaks() throws {
        let csv = "name,note\r\n"
            + "\"Smith, J\",\"said \"\"hi\"\"\"\r\n"
            + "multi,\"line one\nline two\"\r\n"
            + "\r\n"                      // blank line: skipped
            + "\"\"\n"                    // single empty quoted field: skipped
            + "cr,only\r"                 // bare CR ends a row
            + "a\"b,\"x\"junk\n"          // quote inside a field is literal; text after a closing quote is dropped
            + "short\n"                   // padded
            + "1,2,3\n"                   // cut to the header's width
            + "last,row"                  // no final line break
        let doc = try document(csv)
        XCTAssertEqual(doc.headers, ["name", "note"])
        XCTAssertEqual(allRows(doc), [
            ["Smith, J", "said \"hi\""],
            ["multi", "line one\nline two"],
            ["cr", "only"],
            ["a\"b", "x"],
            ["short", ""],
            ["1", "2"],
            ["last", "row"],
        ])
        XCTAssertTrue(doc.indexStatus.isComplete)
    }

    func testUnterminatedQuoteRunsToEndOfFile() throws {
        let doc = try document("a,b\n1,\"open\n2,3\n")
        XCTAssertEqual(allRows(doc), [["1", "open\n2,3\n"]])
    }

    func testEmptyAndHeaderOnlyFiles() throws {
        let empty = try document("")
        XCTAssertEqual(empty.headers, [])
        XCTAssertEqual(empty.indexStatus.rowCount, 0)
        XCTAssertEqual(allRows(empty), [])

        let headerOnly = try document("a,b\n")
        XCTAssertEqual(headerOnly.headers, ["a", "b"])
        XCTAssertEqual(headerOnly.indexStatus.rowCount, 0)
    }

    // MARK: Chunk boundaries

    /// Every split point must give the same rows: chunks of 1–7 bytes split quotes,
    /// `""` escapes, CRLFs and multi-byte characters.
    func testIndexingIsIndependentOfChunkSize() throws {
        let csv = "h1,h2\r\n\"a\"\"b\",\"c\r\nd\"\r\nü€,😀\r\n\r\nx,y"
        let expected = [["a\"b", "c\r\nd"], ["ü€", "😀"], ["x", "y"]]
        for chunk in 1...7 {
            for stride in 1...3 {
                let doc = try document(csv, stride: stride, chunk: chunk)
                XCTAssertEqual(allRows(doc), expected, "chunk \(chunk) stride \(stride)")
            }
        }
        let bytes = Array(csv.utf8)
        for chunk in 1...7 {
            let ranges = CSVDocument.rowRanges(
                in: CSVMemorySource(bytes), delimiter: 0x2C, from: 0, skip: 1, count: 10, chunkSize: chunk)
            XCTAssertEqual(ranges.count, 3, "rowRanges chunk \(chunk)")
            var seen: [[String]] = []
            CSVDocument.forEachRow(in: CSVMemorySource(bytes), delimiter: 0x2C, from: 0, chunkSize: chunk) { n, _, b in
                if n > 0 { seen.append(CSVDocument.fields(of: b, delimiter: 0x2C, maxLength: .max)) }
                return true
            }
            XCTAssertEqual(seen, expected, "forEachRow chunk \(chunk)")
        }
    }

    func testRandomAccessMatchesSequentialRead() throws {
        var csv = "id,text\n"
        for i in 0..<500 {
            csv += i % 7 == 0 ? "\(i),\"multi\nline \(i)\"\n" : "\(i),plain \(i)\n"
            if i % 50 == 0 { csv += "\n" }
        }
        let doc = try document(csv, stride: 16, chunk: 333)
        let all = allRows(doc)
        guard all.count == 500 else { return XCTFail("expected 500 rows, got \(all.count)") }
        for start in [0, 1, 15, 16, 17, 255, 498, 499] {
            for count in [1, 3, 40] {
                let end = min(500, start + count)
                XCTAssertEqual(doc.rows(start..<(start + count)), Array(all[start..<end]), "rows \(start)+\(count)")
            }
        }
        XCTAssertEqual(doc.rows(600..<700), [])
    }

    func testPartialIndexServesOnlyIndexedRows() throws {
        var csv = "a\n"
        for i in 0..<100 { csv += "\(i)\n" }
        let doc = try CSVDocument(source: CSVMemorySource(Array(csv.utf8)), checkpointStride: 4, indexChunkSize: 50)
        doc.indexNextChunk()
        let status = doc.indexStatus
        XCTAssertFalse(status.isComplete)
        XCTAssertGreaterThan(status.rowCount, 0)
        XCTAssertLessThan(status.rowCount, 100)
        XCTAssertEqual(doc.rows(0..<1000).count, status.rowCount)
        doc.buildIndex()
        XCTAssertEqual(doc.indexStatus.rowCount, 100)
        XCTAssertEqual(doc.rows(99..<100), [["99"]])
    }

    // MARK: Encodings and delimiters

    func testByteOrderMarksAndFallbackEncoding() throws {
        let utf8BOM = try document([0xEF, 0xBB, 0xBF] + Array("a,b\n1,ü\n".utf8))
        XCTAssertEqual(utf8BOM.headers, ["a", "b"])
        XCTAssertEqual(allRows(utf8BOM), [["1", "ü"]])

        let text = "a;b\n1;ü😀\n"
        let le = try document([0xFF, 0xFE] + Array(text.data(using: .utf16LittleEndian)!))
        XCTAssertEqual(le.headers, ["a", "b"])
        XCTAssertEqual(allRows(le), [["1", "ü😀"]])
        let be = try document([0xFE, 0xFF] + Array(text.data(using: .utf16BigEndian)!))
        XCTAssertEqual(allRows(be), [["1", "ü😀"]])

        // Windows-1252 bytes (é = 0xE9, € = 0x80) are not valid UTF-8; that field falls back.
        let cp1252: [UInt8] = Array("name,price\ncaf".utf8) + [0xE9] + Array(",5 ".utf8) + [0x80] + Array("\nok,ü\n".utf8)
        XCTAssertEqual(allRows(try document(cp1252)), [["café", "5 €"], ["ok", "ü"]])
    }

    func testDelimiterDetection() throws {
        XCTAssertEqual(try document("a\tb\tc\n1\t2\t3\n").delimiter, 0x09)
        XCTAssertEqual(try document("a;b\n\"1,5\";\"2,5\"\n").delimiter, 0x3B)
        XCTAssertEqual(try document("a|b\n1|2\n").delimiter, 0x7C)
        XCTAssertEqual(try document("\"x,y,z\";b\n").delimiter, 0x3B, "commas inside quotes do not count")
        XCTAssertEqual(try document("single\n").delimiter, 0x2C)
        XCTAssertEqual(try document("a;b\n1;2\n", delimiter: 0x2C).headers, ["a;b"], "a fixed delimiter skips detection")
    }

    func testLongCellsAreCutForDisplay() throws {
        let long = String(repeating: "é", count: 50)
        let doc = try document("a\n\(long)\n", maxCell: 10)
        XCTAssertEqual(allRows(doc), [[String(repeating: "é", count: 10) + "…"]])
    }

    // MARK: Filter and sort

    func testFilterAndSort() throws {
        let csv = "name,value\nbeta,10\nAlpha,9\nGAMMA,x\nalpha,100\n\"de,lta\",\nÉclair,-1\n"
        let doc = try document(csv)
        func names(_ view: CSVRowView?) -> [String] { doc.rows(in: view!, 0..<100).map { $0[0] } }

        XCTAssertEqual(names(doc.makeView(filter: "ALPHA", sortColumn: nil, ascending: true)), ["Alpha", "alpha"])
        XCTAssertEqual(names(doc.makeView(filter: "a,1", sortColumn: nil, ascending: true)), [], "no match across fields")
        // Numbers first, by value; then text ignoring case and accents; blanks last;
        // ties keep file order.
        XCTAssertEqual(
            names(doc.makeView(filter: "", sortColumn: 1, ascending: true)),
            ["Éclair", "Alpha", "beta", "alpha", "GAMMA", "de,lta"])
        XCTAssertEqual(
            names(doc.makeView(filter: "", sortColumn: 1, ascending: false)),
            ["GAMMA", "alpha", "beta", "Alpha", "Éclair", "de,lta"])
        XCTAssertEqual(names(doc.makeView(filter: "ÉCL", sortColumn: nil, ascending: true)), ["Éclair"], "non-ASCII filter")

        // Non-ASCII filters find upper/lower case, decomposed and Windows-1252 spellings.
        let mixed: [UInt8] = Array("name\nMÜLLER\nmüller\nmu\u{308}ller\nmuller\n".utf8) + Array("m".utf8) + [0xFC] + Array("ller\n".utf8)
        let mixedDoc = try document(mixed)
        XCTAssertEqual(mixedDoc.makeView(filter: "Mü", sortColumn: nil, ascending: true)!.rowIDs, [0, 1, 2, 4])
        XCTAssertEqual(
            names(doc.makeView(filter: "", sortColumn: 0, ascending: false)),
            ["GAMMA", "Éclair", "de,lta", "beta", "Alpha", "alpha"])
        let limited = doc.makeView(filter: "", sortColumn: 0, ascending: true, limit: 2)!
        XCTAssertEqual(limited.rowIDs, [1, 0])
        XCTAssertNil(doc.makeView(filter: "a", sortColumn: nil, ascending: true, isCancelled: { true }))
    }

    // MARK: Review findings (2026-12-07)

    func testVeryLongFilterDoesNotExhaustTheStack() throws {
        let long = String(repeating: "a", count: 200_000)
        let doc = try document("h\n\(long)\nb\n")
        XCTAssertEqual(doc.makeView(filter: long, sortColumn: nil, ascending: true)?.rowIDs, [0])
    }

    func testDelimiterDetectionUsesConsistentFieldCounts() throws {
        // A long tab-separated row with many commas must not turn the file into one column.
        let tsv = "name\tnote\nx\t" + String(repeating: "a", count: 2_100) + ",one,two,three,four\ny\tz\n"
        XCTAssertEqual(try document(tsv).delimiter, 0x09)
        XCTAssertEqual(try document(tsv).headers, ["name", "note"])
        // Equally consistent candidates: the preferred one (from a .tsv name) wins the tie.
        let ambiguous = "a,b\tc\n1,2\t3\n"
        XCTAssertEqual(try document(ambiguous).delimiter, 0x2C)
        let preferTab = try CSVDocument(source: CSVMemorySource(Array(ambiguous.utf8)), preferredDelimiter: 0x09)
        XCTAssertEqual(preferTab.delimiter, 0x09)
    }

    func testFilterMatchesFieldsAsDisplayed() throws {
        // `""` in a quoted field is one quote once unescaped.
        let quoted = try document("a\n\"x\"\"y\"\nxy\n")
        XCTAssertEqual(quoted.makeView(filter: "x\"y", sortColumn: nil, ascending: true)?.rowIDs, [0])
        // "©" is 0xA9 in Windows-1252, which is also the second byte of UTF-8 "é" (C3 A9).
        let utf8 = try document("a\ncafé\n")
        XCTAssertEqual(utf8.makeView(filter: "©", sortColumn: nil, ascending: true)?.rowIDs, [])
        // A Windows-1252 field is still found by its characters.
        let cp1252: [UInt8] = Array("a\ncaf".utf8) + [0xE9] + Array("\n(c) ".utf8) + [0xA9] + Array("\n".utf8)
        let legacy = try document(cp1252)
        XCTAssertEqual(legacy.makeView(filter: "É", sortColumn: nil, ascending: true)?.rowIDs, [0])
        XCTAssertEqual(legacy.makeView(filter: "©", sortColumn: nil, ascending: true)?.rowIDs, [1])
    }

    func testConcurrentIndexingIsSerialized() throws {
        var csv = "a,b\n"
        for i in 0..<2_000 { csv += "\(i),x\n" }
        let source = SlowSource(Array(csv.utf8))
        let doc = try CSVDocument(source: source, checkpointStride: 8, indexChunkSize: 1_000)
        DispatchQueue.concurrentPerform(iterations: 4) { _ in doc.buildIndex() }
        let status = doc.indexStatus
        XCTAssertEqual(status.bytesScanned, csv.utf8.count)
        XCTAssertEqual(status.rowCount, 2_000)
        XCTAssertEqual(doc.rows(1_999..<2_000), [["1999", "x"]])
    }

    func testCancelledQueryReadsNothing() throws {
        let source = CountingSource(Array("a\n1\n2\n".utf8))
        let doc = try CSVDocument(source: source)
        source.reads = 0
        XCTAssertNil(doc.makeView(filter: "1", sortColumn: 0, ascending: true, isCancelled: { true }))
        XCTAssertEqual(source.reads, 0)
    }

    func testVeryLongRowsAreReadInBoundedPieces() throws {
        let big = String(repeating: "x", count: 3 << 20)
        let source = CountingSource(Array("a,b\n\(big),tail\nshort,row\n".utf8))
        let doc = try CSVDocument(source: source, maxCellLength: 10)
        doc.buildIndex()
        let view = try XCTUnwrap(doc.makeView(filter: "tail", sortColumn: nil, ascending: true))
        source.largestRead = 0
        XCTAssertEqual(doc.rows(0..<2), [["xxxxxxxxxx…", "…"], ["short", "row"]])
        XCTAssertEqual(doc.rows(in: view, 0..<1), [["xxxxxxxxxx…", "…"]])
        XCTAssertLessThanOrEqual(source.largestRead, CSVDocument.maxDisplayRowBytes + 3) // +3: lookahead past the cut
        // A long cell cut between the bytes of a character keeps valid text.
        let emoji = try document("a\na" + String(repeating: "😀", count: 10) + "\n", maxCell: 3)
        XCTAssertEqual(allRows(emoji), [["a😀😀…"]])
    }

    func testShrunkFileIsReportedNotTreatedAsTheEnd() throws {
        let source = CountingSource(Array("a,b\n1,2\n3,4\n".utf8))
        let doc = try CSVDocument(source: source)
        source.truncate(to: 6)
        doc.buildIndex()
        XCTAssertTrue(doc.indexStatus.sourceChanged)
        XCTAssertTrue(doc.indexStatus.isComplete)
    }

    // MARK: Review findings, round 2 (2026-12-07)

    func testDelimiterTiesGoToTheCandidateWithMoreFields() throws {
        XCTAssertEqual(try document("name, title;age;city\nDoe, Jane;42;Paris\n").delimiter, 0x3B)
        // The last row of a small file counts even without a final line break.
        XCTAssertEqual(try document("label, wording;z\nitem;value").delimiter, 0x3B)
    }

    func testSortUsesWholeValues() throws {
        let prefix = String(repeating: "a", count: 1_000)
        let doc = try document("v\n\(prefix)z\n\(prefix)b\n")
        XCTAssertEqual(doc.makeView(filter: "", sortColumn: 0, ascending: true)?.rowIDs, [1, 0])
    }

    func testVeryLongHeaderKeepsAllColumns() throws {
        let header = String(repeating: "x", count: 1 << 20) + ",tail\n"
        let doc = try document(header + "left,RIGHT\n", delimiter: 0x2C, maxCell: 10)
        XCTAssertEqual(doc.headers, ["xxxxxxxxxx…", "tail"])
        XCTAssertEqual(allRows(doc), [["left", "RIGHT"]])
    }

    func testQueriesIgnoreTheIncompleteRowOfAShrunkFile() throws {
        let source = CountingSource(Array("a,b\nx,2\nx,4\n".utf8))
        let doc = try CSVDocument(source: source)
        source.truncate(to: 10)
        doc.buildIndex()
        XCTAssertEqual(doc.indexStatus.rowCount, 1)
        XCTAssertEqual(doc.makeView(filter: "x", sortColumn: nil, ascending: true)?.rowIDs, [0])
    }

    func testRowCutAtTheReadLimitKeepsValidText() throws {
        let cap = CSVDocument.maxDisplayRowBytes
        // The cut falls inside "é": the partial character is dropped, not shown as "Ã".
        let cut = try document("a,b,c\n" + String(repeating: "x", count: cap - 2) + ",éclair,tail\n", maxCell: 10)
        XCTAssertEqual(cut.rows(0..<1), [["xxxxxxxxxx…", "…", "…"]])
        // Only the line break lies beyond the limit: the row is complete.
        let exact = try document("a\n" + String(repeating: "y", count: cap) + "\r\nz\n")
        let row = exact.rows(0..<1)
        XCTAssertEqual(row.first?.first?.count, cap)
        XCTAssertEqual(row.first?.first?.last, "y")
    }

    func testSearchUsesLatin1WhenWindows1252CannotDecode() throws {
        // 0x81 is undefined in Windows-1252, so this field is shown as ISO Latin-1:
        // 0x80 is a control character there, not "€".
        let bytes: [UInt8] = Array("a\n".utf8) + [0x81, 0x80] + Array("\ncaf".utf8) + [0xE9, 0x81] + Array("\n".utf8)
        let doc = try document(bytes)
        XCTAssertEqual(doc.makeView(filter: "€", sortColumn: nil, ascending: true)?.rowIDs, [])
        XCTAssertEqual(doc.makeView(filter: "É", sortColumn: nil, ascending: true)?.rowIDs, [1])
    }

    // MARK: Review findings, round 3 (2026-12-07)

    func testDelimiterTiesPreferWellPlacedQuotes() throws {
        let doc = try document("first;middle;last,\"notes\"\nDoe;J;Jane,\"x,y\"\n")
        XCTAssertEqual(doc.delimiter, 0x2C)
        XCTAssertEqual(allRows(doc), [["Doe;J;Jane", "x,y"]])
    }

    func testCustomPreferredDelimiterIsConsidered() throws {
        let doc = try CSVDocument(source: CSVMemorySource(Array("a:b,c\nx:y\nu:v\n".utf8)), preferredDelimiter: 0x3A)
        XCTAssertEqual(doc.delimiter, 0x3A)
    }

    func testRowCutKeepsWindows1252AndRespectsOpenQuotes() throws {
        let cap = CSVDocument.maxDisplayRowBytes
        // E9 followed by ASCII is Windows-1252 "é", not the start of a UTF-8 character.
        let cp1252: [UInt8] = Array("a,b,c\n".utf8) + Array(repeating: 0x78, count: cap - 2) + [0x2C, 0xE9]
            + Array("X,tail\n".utf8)
        XCTAssertEqual(try document(cp1252, maxCell: 10).rows(0..<1), [["xxxxxxxxxx…", "é…", "…"]])
        // The "\n" beyond the cap is inside an unterminated quote, not a line break.
        let open = try document("a,b,c\n" + String(repeating: "x", count: cap - 3) + ",\"v\n", maxCell: 10)
        XCTAssertEqual(open.rows(0..<1), [["xxxxxxxxxx…", "v…", "…"]])
    }

    func testPagingAfterTheFileShrankReportsIt() throws {
        let source = CountingSource(Array("a,b\nx,2\nx,4\n".utf8))
        let doc = try CSVDocument(source: source)
        doc.buildIndex()
        source.truncate(to: 10)
        XCTAssertEqual(doc.rows(0..<2), [["x", "2"]])
        XCTAssertTrue(doc.indexStatus.sourceChanged)
    }

    // MARK: Review findings, round 4 (2026-12-07)

    func testEveryShortReadIsReported() throws {
        // Paging that stops before the short chunk is used still notices it.
        let paging = CountingSource(Array("a,b\nx,2\nx,4\n".utf8))
        let pagedDoc = try CSVDocument(source: paging)
        pagedDoc.buildIndex()
        paging.truncate(to: 10)
        XCTAssertEqual(pagedDoc.rows(0..<1), [["x", "2"]])
        XCTAssertTrue(pagedDoc.indexStatus.sourceChanged)
        // So does a query that finds nothing.
        let query = CountingSource(Array("a,b\nx,2\nx,4\n".utf8))
        let queryDoc = try CSVDocument(source: query)
        query.truncate(to: 10)
        XCTAssertEqual(queryDoc.makeView(filter: "4", sortColumn: nil, ascending: true)?.rowIDs, [])
        XCTAssertTrue(queryDoc.indexStatus.sourceChanged)
    }

    func testRowsCutOffByAShrinkAreLeftOut() throws {
        let source = CountingSource(Array("a,b\nx,2\nx,4\n".utf8))
        let doc = try CSVDocument(source: source)
        doc.buildIndex()
        source.truncate(to: 9, afterReads: 1) // after rowRanges, before the rows are read
        XCTAssertEqual(doc.rows(0..<2), [["x", "2"]])
        XCTAssertTrue(doc.indexStatus.sourceChanged)
    }

    func testRowCutKeepsBytesThatAreNotAValidUTF8Character() throws {
        let cap = CSVDocument.maxDisplayRowBytes
        // C0 A1 looks like a lead and a continuation byte but is not valid UTF-8 ("À¡" in Windows-1252).
        let bytes: [UInt8] = Array("a,b,c\n".utf8) + Array(repeating: 0x78, count: cap - 2) + [0x2C, 0xC0, 0xA1]
            + Array("X,tail\n".utf8)
        XCTAssertEqual(try document(bytes, maxCell: 10).rows(0..<1), [["xxxxxxxxxx…", "À…", "…"]])
    }

    func testSlowSearchCanBeCancelled() throws {
        // A long needle that almost matches everywhere makes each match attempt expensive.
        let needle = String(repeating: "a", count: 16_000) + "b"
        let row = String(repeating: "a", count: 40_000)
        let doc = try document("h\n\(row)\n\(row)\n\(row)\n")
        // makeView checks on entry, before reading and before the first row; the fourth
        // check can only come from inside the match. Uncancelled, this search takes about
        // 18 s even in an optimized build.
        var calls = 0
        let started = Date()
        let view = doc.makeView(filter: needle, sortColumn: nil, ascending: true, isCancelled: {
            calls += 1
            return calls > 3
        })
        XCTAssertNil(view)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    // MARK: Review findings, round 5 (2026-12-07)

    func testSearchWithOneHugeCharacterCanBeCancelled() throws {
        // One grapheme of 60,000 combining accents: counting characters would check for
        // cancellation far too rarely, so the check counts bytes compared.
        let needle = String(repeating: "\u{301}", count: 60_000) + "\u{300}"
        let doc = try document("h\nx" + String(repeating: "\u{301}", count: 150_000) + "\n")
        var calls = 0
        let started = Date()
        let view = doc.makeView(filter: needle, sortColumn: nil, ascending: true, isCancelled: {
            calls += 1
            return calls > 3
        })
        XCTAssertNil(view)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testSortedPageAfterAShrinkReportsIt() throws {
        let source = CountingSource(Array("name,n\na,1\nb,2\nc,0\n".utf8))
        let doc = try CSVDocument(source: source)
        doc.buildIndex()
        let view = try XCTUnwrap(doc.makeView(filter: "", sortColumn: 1, ascending: true))
        XCTAssertFalse(doc.indexStatus.sourceChanged)
        source.truncate(to: 15)
        _ = doc.rows(in: view, 0..<3)
        XCTAssertTrue(doc.indexStatus.sourceChanged)
    }

    // MARK: Review findings, round 6 (2026-12-07)

    func testUTF16FileThatShrinksWhileOpeningIsReported() throws {
        let text = "name\nalpha\nbeta\n"
        let source = CountingSource([0xFF, 0xFE] + Array(text.data(using: .utf16LittleEndian)!))
        source.truncate(to: 18, afterReads: 1) // after the byte-order mark is read
        let doc = try CSVDocument(source: source)
        XCTAssertTrue(doc.indexStatus.sourceChanged)

        // Cut inside a surrogate pair: the text cannot be decoded, and the error says why.
        let emoji = CountingSource([0xFF, 0xFE] + Array("h\n😀\nz\n".data(using: .utf16LittleEndian)!))
        emoji.truncate(to: 8, afterReads: 1)
        XCTAssertThrowsError(try CSVDocument(source: emoji)) { error in
            XCTAssertEqual(error as? CSVDocumentError, .fileChanged)
        }
    }

    // MARK: Das Commander review, round 2 (2026-12-07)

    func testCancelledUTF16OpenStopsReading() throws {
        // 20 MiB of UTF-16 needs five 4 MiB reads to convert.
        let line = String(repeating: "x", count: 1_023) + "\n"
        let text = "name\n" + String(repeating: line, count: 10 * 1_024)
        let source = CountingSource([0xFF, 0xFE] + Array(text.data(using: .utf16LittleEndian)!))
        var checks = 0
        XCTAssertThrowsError(try CSVDocument(source: source, isCancelled: { checks += 1; return checks > 2 })) {
            XCTAssertEqual($0 as? CSVDocumentError, .cancelled)
        }
        XCTAssertLessThanOrEqual(source.reads, 3) // the byte-order mark and two chunks
        XCTAssertNoThrow(try CSVDocument(source: CountingSource([0xFF, 0xFE] + Array(text.data(using: .utf16LittleEndian)!))))
    }

    func testCancelledHeaderScanStopsOpening() throws {
        // A 4 MiB header takes 16 reads of 256 KiB to find its end.
        let header = Array(repeating: "c", count: 2 << 20).joined(separator: ",")
        let source = CountingSource(Array((header + "\n1\n").utf8))
        var checks = 0
        XCTAssertThrowsError(try CSVDocument(source: source, delimiter: 0x2C, isCancelled: { checks += 1; return checks > 3 })) {
            XCTAssertEqual($0 as? CSVDocumentError, .cancelled)
        }
        XCTAssertLessThanOrEqual(source.reads, 5) // byte-order mark, sample, three chunks (16 uncancelled)
    }

    func testCancelledRowFetchStopsReading() throws {
        // One 8 MiB row: finding its end takes 32 reads of 256 KiB.
        let csv = "a,b\n" + String(repeating: "y", count: 8 << 20) + ",1\nz,2\n"
        let source = CountingSource(Array(csv.utf8))
        let doc = try CSVDocument(source: source, delimiter: 0x2C)
        doc.buildIndex()
        let before = source.reads
        var checks = 0
        XCTAssertEqual(doc.rows(0..<2, isCancelled: { checks += 1; return checks > 2 }), [])
        XCTAssertLessThanOrEqual(source.reads - before, 2)
        XCTAssertEqual(doc.rows(1..<2), [["z", "2"]])
    }

    // MARK: Das Commander review, round 7 (2026-12-07)

    func testStreamingFieldReaderMatchesTheRowParser() {
        let rows = [
            "a,b,c\n", "a,,c,\r\n", "\"q\",\"x\"\"y\",z\n", "\"open,quote\",b\n", "\"x\"junk,b\n",
            "mid\"quote,b\n", "\"\",\"\"\"\"\n", ",\n", "only\n", "\"line\nbreak\",2\r\n", "é,ü€\n",
        ]
        var rng = SplitMix64(seed: 7)
        for row in rows {
            for delimiter: UInt8 in [0x2C, 0x3B] {
                let text = delimiter == 0x2C ? row : row.replacingOccurrences(of: ",", with: ";")
                let bytes = Array(text.utf8)
                let expected = bytes.withUnsafeBufferPointer { CSVDocument.fields(of: $0, delimiter: delimiter, maxLength: .max) }
                var reader = CSVStreamingFieldReader(delimiter: delimiter, maxFields: .max, maxFieldBytes: .max)
                var i = 0
                while i < bytes.count {
                    let n = min(bytes.count - i, 1 + Int(rng.next() % 4))
                    bytes[i..<(i + n)].withUnsafeBufferPointer { reader.feed($0) }
                    i += n
                }
                XCTAssertEqual(reader.count, expected.count, text)
                XCTAssertEqual(reader.fields.map { String(decoding: $0.bytes, as: UTF8.self) }, expected, text)
            }
        }
    }

    func testVeryLongHeaderIsReadInPieces() throws {
        let names = (0..<200_000).map { "column\($0)" } // about 2.2 MB
        let source = CountingSource(Array((names.joined(separator: ",") + "\n1,2\n").utf8))
        let doc = try CSVDocument(source: source, delimiter: 0x2C)
        XCTAssertEqual(doc.totalColumnCount, 200_000)
        XCTAssertEqual(doc.headers, Array(names.prefix(CSVDocument.maxColumns)))
        XCTAssertLessThanOrEqual(source.largestRead, 256 << 10)
    }

    func testScanStopsBeforeAnOversizedRow() throws {
        // Four rows of 256 KiB, then one of 16 MiB.
        let csv = "n,t\n" + (0..<4).map { "\($0),\(String(repeating: "a", count: 256 << 10))\n" }.joined()
            + "4,\(String(repeating: "b", count: 16 << 20))\n5,c\n"
        let source = CountingSource(Array(csv.utf8))
        let doc = try CSVDocument(source: source, delimiter: 0x2C)
        doc.buildIndex()
        source.bytesRead = 0
        let page = doc.pageRows(0..<10, maxBytes: 1_100_000)
        XCTAssertEqual(page.rows.count, 4)
        XCTAssertTrue(page.cut)
        XCTAssertLessThan(source.bytesRead, 4 << 20, "the 16 MiB row is not read to its end")
        let next = doc.pageRows(4..<10, maxBytes: 1_100_000)
        XCTAssertEqual(next.rows.first?.first, "4")
    }

    // MARK: Das Commander review, round 6 (2026-12-07)

    func testAPageOfLongRowsReadsAboutItsBudget() throws {
        // 200 short rows, then 100 rows of 512 KiB (the review's case, scaled down).
        let dense = String(repeating: "d", count: 512 << 10)
        let csv = "n,text\n" + (0..<200).map { "\($0),short\n" }.joined() + (200..<300).map { "\($0),\(dense)\n" }.joined()
        let source = CountingSource(Array(csv.utf8))
        let doc = try CSVDocument(source: source, delimiter: 0x2C)
        doc.buildIndex()
        let budget = 2 << 20
        source.bytesRead = 0
        let page = doc.pageRows(200..<300, maxBytes: budget)
        XCTAssertTrue(page.cut)
        XCTAssertEqual(page.rows.count, 3) // each row is a little over 512 KiB
        // The scan stops at the fourth row instead of reading all 100 (50 MiB).
        XCTAssertLessThanOrEqual(source.bytesRead, 2 * budget + (1 << 20), "bytes read for one page")
        XCTAssertEqual(page.rows.map { $0[0] }, ["200", "201", "202"])
    }

    func testContinuingFromThePreviousPageGivesTheSameRows() throws {
        // CRLF, blank lines and quoted line breaks, with rows long enough to cut pages short.
        var csv = "id,text\r\n"
        for i in 0..<120 {
            csv += i % 7 == 0 ? "\r\n" : ""
            csv += "\(i),\"line\nbreak \(String(repeating: "z", count: 900 + i))\"\r\n"
        }
        let doc = try CSVDocument(source: CSVMemorySource(Array(csv.utf8)), delimiter: 0x2C, checkpointStride: 32)
        doc.buildIndex()
        let expected = doc.rows(0..<120)
        XCTAssertEqual(expected.count, 120)
        for start in [0, 5, 40, 70] {
            var got: [[String]] = []
            while got.count < 120 - start {
                let page = doc.pageRows((start + got.count)..<120, maxBytes: 4_000)
                guard !page.rows.isEmpty else { return XCTFail("no rows from \(start + got.count)") }
                got += page.rows
            }
            XCTAssertEqual(got, Array(expected[start...]), "from row \(start)")
        }
        // A jump backwards does not use the previous end.
        XCTAssertEqual(doc.pageRows(3..<5).rows, Array(expected[3..<5]))
    }

    /// Opens `bytes` with one read (number `k` of the opening) cut short, and with
    /// cancellation arriving during read `k`, for every read the opening makes.
    private func sweepOpeningReads(_ bytes: [UInt8], _ label: String, file: StaticString = #filePath, line: UInt = #line) throws {
        final class Faulty: CSVByteSource {
            let bytes: [UInt8]
            var size: Int { bytes.count }
            var reads = 0
            var shortAt = -1
            var cancelAt = -1
            var cancelled = false
            init(_ bytes: [UInt8]) { self.bytes = bytes }
            func read(offset: Int, count: Int) -> [UInt8] {
                defer { reads += 1 }
                if reads == cancelAt { cancelled = true }
                let lo = max(0, min(offset, bytes.count))
                var hi = max(lo, min(offset + count, bytes.count))
                if reads == shortAt, hi > lo { hi = lo + (hi - lo) / 2 }
                return Array(bytes[lo..<hi])
            }
        }
        let clean = Faulty(bytes)
        _ = try CSVDocument(source: clean)
        XCTAssertGreaterThan(clean.reads, 0, file: file, line: line)
        for k in 0..<clean.reads {
            let short = Faulty(bytes)
            short.shortAt = k
            do {
                let doc = try CSVDocument(source: short)
                XCTAssertTrue(doc.indexStatus.sourceChanged, "\(label): short read \(k) opened cleanly", file: file, line: line)
            } catch {
                XCTAssertEqual(error as? CSVDocumentError, .fileChanged, "\(label): short read \(k)", file: file, line: line)
            }
            let cancel = Faulty(bytes)
            cancel.cancelAt = k
            XCTAssertThrowsError(try CSVDocument(source: cancel, isCancelled: { cancel.cancelled }),
                                 "\(label): cancelled during read \(k)", file: file, line: line) {
                XCTAssertEqual($0 as? CSVDocumentError, .cancelled, "\(label): read \(k)", file: file, line: line)
            }
        }
    }

    func testEveryReadWhileOpeningIsChecked() throws {
        let long = (0..<40_000).map { "column\($0)" }.joined(separator: ",") // a header of several scan reads
        try sweepOpeningReads(Array(("a,b\n" + String(repeating: "1,2\n", count: 10_000)).utf8), "plain")
        try sweepOpeningReads(Array((long + "\n1\n").utf8), "long header")
        try sweepOpeningReads([0xEF, 0xBB, 0xBF] + Array("a;b\n1;2\n".utf8), "UTF-8 byte-order mark")
        let utf16 = String(repeating: "x;y\n", count: 600_000).data(using: .utf16LittleEndian)! // two chunks
        try sweepOpeningReads([0xFF, 0xFE] + Array(utf16), "UTF-16")
        try sweepOpeningReads(Array("\n\n".utf8), "blank")
    }

    // MARK: Das Commander review, round 5 (2026-12-07)

    func testPagesStayWithinTheirByteBudget() throws {
        // 300 rows of about 100 KiB each: 30 MiB if a page of 200 were read at once.
        let cell = String(repeating: "d", count: 100)
        let row = Array(repeating: cell, count: 1_000).joined(separator: ",")
        let header = (0..<1_000).map { "c\($0)" }.joined(separator: ",")
        let csv = header + "\n" + (0..<300).map { "\($0)" + row.dropFirst(3) }.joined(separator: "\n") + "\n"
        let doc = try CSVDocument(source: CSVMemorySource(Array(csv.utf8)), delimiter: 0x2C)
        doc.buildIndex()
        let budget = 1 << 20
        let first = doc.pageRows(0..<200, maxBytes: budget)
        XCTAssertTrue(first.cut)
        XCTAssertEqual(first.rows.count, budget / (row.utf8.count + 1))
        // The rest follows in further calls, in order.
        var all = first.rows
        while all.count < 200 {
            let next = doc.pageRows(all.count..<200, maxBytes: budget)
            XCTAssertFalse(next.rows.isEmpty)
            all += next.rows
        }
        XCTAssertEqual(all, doc.rows(0..<200))
        // A single row larger than the budget still comes back.
        XCTAssertEqual(doc.pageRows(5..<6, maxBytes: 10).rows.count, 1)
        // Views are limited the same way.
        let view = try XCTUnwrap(doc.makeView(filter: "", sortColumn: 0, ascending: false))
        let viewPage = doc.pageRows(in: view, 0..<200, maxBytes: budget)
        XCTAssertTrue(viewPage.cut)
        XCTAssertEqual(viewPage.rows, Array(doc.rows(in: view, 0..<viewPage.rows.count)))
        XCTAssertFalse(doc.pageRows(0..<3).cut)
    }

    func testShortHeaderReadIsReportedNotHidden() {
        final class ShortOnce: CSVByteSource {
            let bytes = Array("alpha,beta,gamma\n1,2,3\n".utf8)
            var size: Int { bytes.count }
            var reads = 0
            func read(offset: Int, count: Int) -> [UInt8] {
                reads += 1
                let lo = min(offset, bytes.count)
                // Reads: byte-order mark, sample, header scan, then the whole header (short).
                let hi = reads == 4 ? min(lo + 6, bytes.count) : min(offset + count, bytes.count)
                return Array(bytes[lo..<hi])
            }
        }
        XCTAssertThrowsError(try CSVDocument(source: ShortOnce(), delimiter: 0x2C)) {
            XCTAssertEqual($0 as? CSVDocumentError, .fileChanged)
        }
    }

    func testCancelDuringTheScanOfABlankFileStopsOpening() {
        var checks = 0
        XCTAssertThrowsError(try CSVDocument(source: CSVMemorySource([]), delimiter: 0x2C, isCancelled: { checks += 1; return checks > 1 })) {
            XCTAssertEqual($0 as? CSVDocumentError, .cancelled)
        }
    }

    // MARK: Das Commander review, round 4 (2026-12-07)

    func testWideHeaderShowsBoundedColumns() throws {
        let wide = 25_000
        let header = (0..<wide).map { "c\($0)" }.joined(separator: ",")
        let hidden = String(repeating: ",", count: CSVDocument.maxColumns + 5) + "needle"
        let csv = header + "\n" + String(repeating: "x\n", count: 300) + hidden + "\n"
        let doc = try CSVDocument(source: CSVMemorySource(Array(csv.utf8)), delimiter: 0x2C)
        doc.buildIndex()
        XCTAssertEqual(doc.totalColumnCount, wide)
        XCTAssertEqual(doc.columnCount, CSVDocument.maxColumns)
        XCTAssertEqual(doc.headers.last, "c\(CSVDocument.maxColumns - 1)")
        let page = doc.rows(0..<200)
        XCTAssertEqual(page.count, 200)
        XCTAssertEqual(page.map(\.count).reduce(0, +), 200 * CSVDocument.maxColumns)
        // Only shown columns are filtered and sorted.
        XCTAssertEqual(doc.makeView(filter: "needle", sortColumn: nil, ascending: true)?.count, 0)
        XCTAssertEqual(doc.makeView(filter: "x", sortColumn: CSVDocument.maxColumns + 5, ascending: false)?.rowIDs,
                       Array(0..<300))
    }

    func testCutInAHiddenColumnIsNotMarked() throws {
        let n = CSVDocument.maxColumns
        let header = (0..<(n + 1)).map { "c\($0)" }.joined(separator: ",")
        let row = (0..<n).map { _ in "v" }.joined(separator: ",") + "," + String(repeating: "y", count: 2 << 20)
        let doc = try CSVDocument(source: CSVMemorySource(Array((header + "\n" + row + "\n").utf8)), delimiter: 0x2C)
        doc.buildIndex()
        XCTAssertEqual(doc.rows(0..<1), [Array(repeating: "v", count: n)])
    }

    func testCancelDuringTheLastHeaderScanReadStopsOpening() {
        // The scan finds the header's end in its first read; cancellation arrives during it.
        let source = CountingSource(Array("a,b\n1,2\n".utf8))
        var checks = 0
        XCTAssertThrowsError(try CSVDocument(source: source, delimiter: 0x2C, isCancelled: { checks += 1; return checks > 1 })) {
            XCTAssertEqual($0 as? CSVDocumentError, .cancelled)
        }
    }

    // MARK: Das Commander review, round 3 (2026-12-07)

    func testUTF16PairSplitAcrossChunksIsKept() throws {
        // The emoji's high surrogate is the last code unit of the first 4 MiB chunk.
        // Short rows (64 code units each) keep every row below the display cut.
        let before = CSVDocument.openChunkSize / 2 - 1 - 2 // code units after "h\n"
        let rows = before / 64
        let row = String(repeating: "x", count: 63) + "\n"
        let tail = String(repeating: "x", count: before % 64) + "😀"
        let text = "h\n" + String(repeating: row, count: rows) + tail + "\nz\n"
        for bigEndian in [false, true] {
            let body = text.data(using: bigEndian ? .utf16BigEndian : .utf16LittleEndian)!
            let bom: [UInt8] = bigEndian ? [0xFE, 0xFF] : [0xFF, 0xFE]
            let doc = try CSVDocument(source: CSVMemorySource(bom + Array(body)))
            doc.buildIndex()
            XCTAssertEqual(doc.headers, ["h"])
            XCTAssertEqual(doc.rows(rows..<(rows + 2)), [[tail], ["z"]])
        }
    }

    func testLargeUTF16FileIsRefusedWithoutReadingIt() {
        final class HugeUTF16: CSVByteSource {
            let size = CSVDocument.maxUTF16FileSize + 2
            var bytesRead = 0
            func read(offset: Int, count: Int) -> [UInt8] {
                let n = max(0, min(count, size - offset))
                bytesRead += n
                return (0..<n).map { i in offset + i == 0 ? 0xFF : (offset + i == 1 ? 0xFE : (offset + i) % 2 == 0 ? 0x61 : 0) }
            }
        }
        let source = HugeUTF16()
        XCTAssertThrowsError(try CSVDocument(source: source)) {
            XCTAssertEqual($0 as? CSVDocumentError, .fileTooLarge)
        }
        XCTAssertLessThanOrEqual(source.bytesRead, 4)
    }

    func testInvalidUTF16IsReported() {
        // A lone low surrogate.
        XCTAssertThrowsError(try CSVDocument(source: CSVMemorySource([0xFF, 0xFE, 0x61, 0, 0x0A, 0, 0x00, 0xDC, 0x0A, 0]))) {
            XCTAssertEqual($0 as? CSVDocumentError, .unsupportedEncoding)
        }
        // An odd number of bytes.
        XCTAssertThrowsError(try CSVDocument(source: CSVMemorySource([0xFF, 0xFE, 0x61, 0, 0x0A, 0, 0x62]))) {
            XCTAssertEqual($0 as? CSVDocumentError, .unsupportedEncoding)
        }
    }

    // MARK: Das Commander review (2026-12-07)

    func testCancelledSortStopsEarly() throws {
        let keys = (0..<300_000).map { CSVSortKey("item \(($0 &* 7919) % 300_000)") }
        var full = 0
        XCTAssertNotNil(CSVDocument.sortedOrder(keys, ascending: true, isCancelled: { full += 1; return false }))
        // Cancelled at the first check: the remaining comparisons are cheap and unchecked.
        var cancelledChecks = 0
        XCTAssertNil(CSVDocument.sortedOrder(keys, ascending: true, isCancelled: { cancelledChecks += 1; return true }))
        XCTAssertEqual(cancelledChecks, 1)
        XCTAssertGreaterThan(full, 10, "an uncancelled sort of this size checks many times")
    }

    // MARK: Agreement with the original parser

    /// On LF-only input the new parser must agree with the original String-based one.
    /// (On CRLF input the original treats "\r\n" as one Character and merges rows.)
    func testAgreesWithLegacyParserOnRandomInput() throws {
        var rng = SplitMix64(seed: 42)
        let pieces = ["a", "b", "1", "2.5", " ", ",", ";", "\"", "\"\"", "\n", "ü", "€", "😀", "x\"y", ""]
        for round in 0..<300 {
            var csv = ""
            for _ in 0..<(1 + Int(rng.next() % 6)) {
                var fields: [String] = []
                for _ in 0..<(1 + Int(rng.next() % 4)) {
                    var f = ""
                    for _ in 0..<Int(rng.next() % 4) { f += pieces[Int(rng.next() % UInt64(pieces.count))] }
                    let quote = rng.next() % 2 == 0
                    fields.append(quote ? "\"" + f.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : f)
                }
                csv += fields.joined(separator: ",") + (rng.next() % 5 == 0 ? "\n\n" : "\n")
            }
            if rng.next() % 3 == 0 { csv.removeLast() }

            let legacy = LegacyCSVParser.parse(csv, delimiter: ",")
            let doc = try document(csv, delimiter: 0x2C, stride: 2, chunk: 1 + Int(rng.next() % 9))
            XCTAssertEqual(doc.headers, legacy.headers, "round \(round): \(csv.debugDescription)")
            XCTAssertEqual(allRows(doc), legacy.rows, "round \(round): \(csv.debugDescription)")
        }
    }
}

/// In-memory source that records its reads and can pretend the file shrank.
final class CountingSource: CSVByteSource {
    private var bytes: [UInt8]
    let size: Int
    var reads = 0
    var largestRead = 0
    var bytesRead = 0
    init(_ bytes: [UInt8]) {
        self.bytes = bytes
        size = bytes.count
    }
    private var pendingTruncation: (length: Int, afterReads: Int)?
    func truncate(to n: Int) { bytes = Array(bytes.prefix(n)) }
    /// Truncates once `afterReads` more reads have completed.
    func truncate(to n: Int, afterReads: Int) { pendingTruncation = (n, reads + afterReads) }
    func read(offset: Int, count: Int) -> [UInt8] {
        if let t = pendingTruncation, reads >= t.afterReads {
            truncate(to: t.length)
            pendingTruncation = nil
        }
        reads += 1
        let lo = max(0, min(offset, bytes.count))
        let hi = max(lo, min(offset + count, bytes.count))
        largestRead = max(largestRead, hi - lo)
        bytesRead += hi - lo
        return Array(bytes[lo..<hi])
    }
}

/// In-memory source whose reads are slow, so that concurrent callers overlap.
final class SlowSource: CSVByteSource {
    private let bytes: [UInt8]
    var size: Int { bytes.count }
    init(_ bytes: [UInt8]) { self.bytes = bytes }
    func read(offset: Int, count: Int) -> [UInt8] {
        usleep(200)
        let lo = max(0, min(offset, bytes.count))
        let hi = max(lo, min(offset + count, bytes.count))
        return Array(bytes[lo..<hi])
    }
}

/// Small deterministic random number generator for reproducible tests.
struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
