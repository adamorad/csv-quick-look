import Cocoa
import QuickLookUI
import WebKit
import os

private let log = Logger(subsystem: "com.adammorad.csvquicklook.extension", category: "preview")

/// Shows a CSV/TSV file in a web-view table without loading the whole file.
///
/// The first rows are parsed and sent with the page. The rest of the file is indexed in
/// the background, and the page asks for rows as the user scrolls (`op: "rows"`). Filter
/// and sort run natively over the whole file (`op: "query"`) and produce a row view that
/// the page then reads from in the same way.
class PreviewViewController: NSViewController, QLPreviewingController {

    private static let pageSize = 200
    /// Characters of each cell sent with a page of rows (more than a cell shows); the
    /// tooltip asks for the whole cell (`op: "cell"`).
    private static let pageCellLength = 200

    private var webView: WKWebView!
    private var document: CSVDocument?
    private var maxRows = 100_000
    private var pendingInitScript: String?
    private var pageLoaded = false
    private var latestStatus: CSVDocument.IndexStatus?
    /// The page has been told that the file changed while open.
    private var changeReported = false
    private var lastStatusPush = Date.distantPast
    private var views: [Int: CSVRowView] = [:]
    private var nextViewID = 1
    private var startTime = Date()

    private let indexQueue = DispatchQueue(label: "csvquicklook.index", qos: .userInitiated)
    private let readQueue = DispatchQueue(label: "csvquicklook.read", qos: .userInitiated, attributes: .concurrent)
    private let queryQueue = DispatchQueue(label: "csvquicklook.query", qos: .userInitiated)
    private var indexCancellation = CSVCancellation()
    private var queryCancellation = CSVCancellation()

    deinit {
        indexCancellation.cancel()
        queryCancellation.cancel()
    }

    override func loadView() {
        let config = WKWebViewConfiguration()
        config.userContentController.addScriptMessageHandler(
            ScriptBridge(owner: self), contentWorld: .page, name: "csv")
        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        self.view = webView
    }

    // MARK: - QLPreviewingController

    func preparePreviewOfFile(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
        startTime = Date()
        indexCancellation.cancel()
        queryCancellation.cancel()
        let indexCancellation = CSVCancellation()
        self.indexCancellation = indexCancellation

        let sharedDefaults = UserDefaults(suiteName: "group.com.adammorad.csvquicklook") ?? .standard
        let storedMax = sharedDefaults.object(forKey: "maxRows") as? Double ?? 0
        let maxRows = storedMax > 0 ? Int(storedMax) : 100_000
        let autoDetect = sharedDefaults.object(forKey: "autoDetectDelimiter") as? Bool ?? true

        indexQueue.async { [weak self] in
            let document: CSVDocument
            do {
                document = try CSVDocument(url: url, delimiter: autoDetect ? nil : UInt8(ascii: ","))
            } catch {
                handler(error)
                return
            }
            document.indexNextChunk()
            let firstPage = document.pageRows(0..<min(Self.pageSize, maxRows), maxCellLength: Self.pageCellLength)
            // Long rows make smaller pages, so that each page stays about the same size.
            let pageSize = Self.rowsPerPage(firstPage)
            let status = document.indexStatus

            DispatchQueue.main.async {
                // A newer request on this controller supersedes this one.
                guard let self, !indexCancellation.isCancelled else { handler(nil); return }
                log.notice("first rows ready after \(self.elapsedMS(), privacy: .public) ms")
                self.document = document
                self.changeReported = false
                self.maxRows = maxRows
                self.views = [:]
                self.latestStatus = status
                self.pendingInitScript = self.initScript(
                    document: document, firstPage: firstPage, pageSize: pageSize, status: status,
                    fileName: url.lastPathComponent)
                self.loadHTML()
                handler(nil)
            }

            // Index the rest of the file, reporting progress to the page.
            document.buildIndex(isCancelled: { indexCancellation.isCancelled }) { status in
                DispatchQueue.main.async {
                    // Progress queued before a newer request must not update its page.
                    guard !indexCancellation.isCancelled else { return }
                    self?.indexDidProgress(status)
                }
            }
        }
    }

    // MARK: - Page

    private func loadHTML() {
        guard
            let resourceURL = Bundle.main.resourceURL,
            let htmlURL = Bundle.main.url(forResource: "preview", withExtension: "html")
        else { return }
        pageLoaded = false
        webView.loadFileURL(htmlURL, allowingReadAccessTo: resourceURL)
    }

    private func initScript(
        document: CSVDocument, firstPage: (rows: [[String]], cut: Bool), pageSize: Int,
        status: CSVDocument.IndexStatus, fileName: String
    ) -> String? {
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let config: [String: Any] = [
            "headers": document.headers,
            "totalColumns": document.totalColumnCount,
            "rows": firstPage.rows,
            "status": Self.statusObject(status),
            "isDark": isDark,
            "fileName": fileName,
            "maxRows": maxRows,
            "pageSize": pageSize,
        ]
        guard
            let data = try? JSONSerialization.data(withJSONObject: config),
            let json = String(data: data, encoding: .utf8)
        else { return nil }
        return "initTable(\(json));"
    }

    /// Rows per page so that a page holds about `CSVDocument.maxPageBytes` of text, judged
    /// from the first page (which may hold only a few rows if they are long).
    private static func rowsPerPage(_ firstPage: (rows: [[String]], cut: Bool)) -> Int {
        let bytes = firstPage.rows.reduce(0) { $0 + $1.reduce(0) { $0 + $1.utf8.count + 1 } }
        guard bytes > 0 else { return pageSize }
        return min(pageSize, max(1, firstPage.rows.count * CSVDocument.maxPageBytes / bytes))
    }

    private static func statusObject(_ status: CSVDocument.IndexStatus) -> [String: Any] {
        [
            "rowCount": status.rowCount, "fraction": status.fraction, "complete": status.isComplete,
            "changed": status.sourceChanged,
        ]
    }

    private func indexDidProgress(_ status: CSVDocument.IndexStatus) {
        latestStatus = status
        if let document { reportSourceChangeIfNeeded(document) }
        if status.isComplete {
            log.notice("index complete after \(self.elapsedMS(), privacy: .public) ms: \(status.rowCount, privacy: .public) rows")
        }
        // Throttle updates; always send the final one.
        guard pageLoaded, status.isComplete || Date().timeIntervalSince(lastStatusPush) > 0.15 else { return }
        pushStatus(status)
    }

    private func pushStatus(_ status: CSVDocument.IndexStatus) {
        lastStatusPush = Date()
        guard
            let data = try? JSONSerialization.data(withJSONObject: Self.statusObject(status)),
            let json = String(data: data, encoding: .utf8)
        else { return }
        webView.evaluateJavaScript("csvIndexProgress(\(json));")
    }

    /// Tells the page, once, that the file changed while open, so it can stop showing rows.
    /// Called after every read on the main queue, whatever became of the request (answered,
    /// superseded or cancelled), so the signal cannot be lost with a discarded reply.
    private func reportSourceChangeIfNeeded(_ document: CSVDocument) {
        guard document === self.document, !changeReported, pageLoaded, document.indexStatus.sourceChanged else { return }
        changeReported = true
        log.notice("file changed while open")
        webView.evaluateJavaScript("csvSourceChanged();")
    }

    private func elapsedMS() -> Int { Int(Date().timeIntervalSince(startTime) * 1000) }

    // MARK: - Messages from the page

    fileprivate func handleMessage(_ body: Any, reply: @escaping (Any?, String?) -> Void) {
        guard let message = body as? [String: Any], let op = message["op"] as? String else {
            reply(nil, "bad message")
            return
        }
        func int(_ key: String) -> Int? { (message[key] as? NSNumber)?.intValue }

        switch op {
        case "rows":
            guard let document, let start = int("start"), let count = int("count") else {
                reply(nil, "bad rows request")
                return
            }
            let viewID = int("view") ?? 0
            let view = viewID == 0 ? nil : views[viewID]
            if viewID != 0 && view == nil {
                reply(["view": viewID, "start": start, "stale": true], nil)
                return
            }
            let maxRows = self.maxRows
            readQueue.async { [weak self] in
                var result: [String: Any] = ["view": viewID, "start": start]
                // Long rows can make fewer rows come back; the page asks for the rest.
                if let view {
                    let range = max(0, min(start, view.count))..<max(0, min(start + count, view.count))
                    let page = document.pageRows(in: view, range, maxCellLength: Self.pageCellLength)
                    result["rows"] = page.rows
                    result["ids"] = view.rowIDs[range.prefix(page.rows.count)].map { Int($0) }
                } else {
                    let page = document.pageRows(start..<max(start, min(start + count, maxRows)), maxCellLength: Self.pageCellLength)
                    result["rows"] = page.rows
                }
                DispatchQueue.main.async { [weak self] in
                    reply(result, nil)
                    self?.reportSourceChangeIfNeeded(document)
                }
            }

        case "cell":
            // The whole text of one cell (up to the document's cell length), for a tooltip.
            guard let document, let row = int("row"), let column = int("column"), row >= 0 else {
                reply(nil, "bad cell request")
                return
            }
            let viewID = int("view") ?? 0
            let view = viewID == 0 ? nil : views[viewID]
            if viewID != 0 && view == nil {
                reply(["stale": true], nil)
                return
            }
            let maxRows = self.maxRows
            readQueue.async { [weak self] in
                let rows: [[String]]
                if let view {
                    rows = row < view.count ? document.rows(in: view, row..<(row + 1)) : []
                } else {
                    rows = row < maxRows ? document.rows(row..<(row + 1)) : []
                }
                var result: [String: Any] = ["view": viewID, "row": row, "column": column]
                if let cells = rows.first, column >= 0, column < cells.count { result["text"] = cells[column] }
                DispatchQueue.main.async { [weak self] in
                    reply(result, nil)
                    self?.reportSourceChangeIfNeeded(document)
                }
            }

        case "query":
            guard let document else {
                reply(nil, "no document")
                return
            }
            queryCancellation.cancel()
            let filter = message["filter"] as? String ?? ""
            let sortColumn = int("sortColumn").flatMap { $0 >= 0 ? $0 : nil }
            let ascending = message["ascending"] as? Bool ?? true
            if filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && sortColumn == nil {
                views = [:]
                reply(["view": 0], nil)
                reportSourceChangeIfNeeded(document)
                return
            }
            let cancellation = CSVCancellation()
            queryCancellation = cancellation
            let maxRows = self.maxRows
            let started = Date()
            queryQueue.async { [weak self] in
                let view = document.makeView(
                    filter: filter, sortColumn: sortColumn, ascending: ascending, limit: maxRows,
                    isCancelled: { cancellation.isCancelled })
                DispatchQueue.main.async {
                    defer { self?.reportSourceChangeIfNeeded(document) }
                    guard let self, let view, !cancellation.isCancelled else {
                        reply(["cancelled": true], nil)
                        return
                    }
                    log.notice("query took \(Int(Date().timeIntervalSince(started) * 1000), privacy: .public) ms")
                    let id = self.nextViewID
                    self.nextViewID += 1
                    self.views = [id: view]
                    reply(["view": id, "count": view.count], nil)
                }
            }

        case "painted":
            log.notice("first rows painted after \(self.elapsedMS(), privacy: .public) ms")
            reply(nil, nil)

        default:
            reply(nil, "unknown op")
        }
    }
}

// MARK: - WKNavigationDelegate

extension PreviewViewController: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageLoaded = true
        if let script = pendingInitScript {
            pendingInitScript = nil
            webView.evaluateJavaScript(script)
        }
        if let status = latestStatus { pushStatus(status) }
        if let document { reportSourceChangeIfNeeded(document) }
    }
}

/// Forwards page messages without the content controller retaining the view controller.
private final class ScriptBridge: NSObject, WKScriptMessageHandlerWithReply {
    weak var owner: PreviewViewController?

    init(owner: PreviewViewController) { self.owner = owner }

    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard let owner else {
            replyHandler(nil, "preview closed")
            return
        }
        owner.handleMessage(message.body, reply: replyHandler)
    }
}
