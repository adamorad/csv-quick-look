'use strict';

// The table shows rows from a "view": view 0 is the file in its own order; other views
// are filtered and/or sorted row lists built natively by Swift. Rows are fetched from
// Swift as they scroll into sight, as ranges of rows (each limited by Swift to a few MB of
// the file), and kept in a cache bounded by its total text.

// ─── State ──────────────────────────────────────────────────────
var ROW_H = 28;              // px; must match CSS --row-height
var HEADER_H = 32;           // px; must match CSS --header-height
var BUFFER_ROWS = 10;        // rows rendered above and below the visible ones
var MAX_SCROLL_PX = 8000000; // stay well under WebKit's element height limit
var CACHE_CHARS = 32000000;  // characters kept in cached rows (about 64 MB), besides those on screen
var CACHE_RANGES = 400;      // cached row ranges, so that looking a row up stays quick
var MAX_TEXT = 300;          // characters drawn per cell; the tooltip shows the rest

var colCount = 0;
var totalCols = 0; // columns in the file; only the first colCount are shown
var pageSize = 200;          // rows asked for at a time; fewer when rows are long
var maxRows = 100000;
var fileRows = 0;            // data rows indexed so far (all of them once complete)
var indexComplete = false;
var indexFraction = 0;
var sourceChanged = false;   // the file could not be read to its end

var viewId = 0;              // 0 = file order
var viewCount = 0;           // rows in the current non-zero view
var sortColIndex = -1;
var sortAsc = true;
var filterText = '';
var queryBusy = '';          // '', 'Filtering…' or 'Sorting…'
var querySeq = 0;

var chunks = [];             // cached row ranges: { view, start, rows, ids, chars, used }
var pending = [];            // requested row ranges: { view, start, end }
var emptyReplies = [];       // ranges Swift returned no rows for: { view, start, end, fileRows }
var useClock = 0;
var shownRows = { lo: 0, hi: 0 }; // rows of the current view last rendered; never evicted
var CELL_COST = 16;          // characters charged per stored cell, for the array slot it takes
var renderKey = '';
var rafPending = false;
var searchTimer = null;
var paintedReported = false;

// ─── Entry points called by Swift ─────────────────────────────────
function initTable(cfg) {
  document.body.classList.remove('theme-light', 'theme-dark');
  document.body.classList.add(cfg.isDark ? 'theme-dark' : 'theme-light');
  document.getElementById('file-name').textContent = cfg.fileName;

  colCount = cfg.headers.length;
  totalCols = Math.max(colCount, cfg.totalColumns || 0);
  pageSize = cfg.pageSize;
  maxRows = cfg.maxRows;
  applyStatus(cfg.status);
  storeChunk(0, 0, cfg.rows, null);

  buildHeader(cfg.headers);

  var container = document.getElementById('table-container');
  container.addEventListener('scroll', scheduleRender, { passive: true });
  window.addEventListener('resize', scheduleRender);
  document.getElementById('csv-tbody').addEventListener('mouseover', onCellHover);

  var searchInput = document.getElementById('search-input');
  searchInput.addEventListener('input', onSearchInput);
  searchInput.addEventListener('keydown', function(e) {
    // Cancel a pending debounced search too, or it would bring the cleared text back.
    if (e.key === 'Escape') { clearTimeout(searchTimer); searchInput.value = ''; setFilter(''); }
  });

  render();
  updateStatus();
}

// Called by Swift, once, when it finds that the file changed while open.
function csvSourceChanged() {
  noteSourceChanged();
}

function csvIndexProgress(status) {
  var before = rowCount();
  var wasComplete = indexComplete;
  applyStatus(status);
  if (viewId === 0 && (rowCount() !== before || indexComplete !== wasComplete)) render();
  updateStatus();
}

// The file changed while it was open (it could not be read in full). Rows read from it
// now may be missing or wrong, so the table is replaced by a notice to reopen it.
function noteSourceChanged() {
  if (sourceChanged) return;
  sourceChanged = true;
  document.getElementById('table-container').style.display = 'none';
  document.getElementById('truncation-notice').style.display = 'none';
  var search = document.getElementById('search-input');
  search.disabled = true;
  clearTimeout(searchTimer);
  queryBusy = '';
  showEmptyMessage(false);
  var el = document.createElement('div');
  el.id = 'changed-message';
  el.textContent = 'This file changed while it was open. Close and reopen the preview to see its current contents.';
  document.body.appendChild(el);
  updateStatus();
}

// Widens the row-number column to fit the largest row number (11 px tabular digits are
// about 7 px wide, plus padding).
var rowNumDigits = 0;
function fitRowNumbers() {
  var digits = String(Math.max(1, fileRows)).length;
  if (digits === rowNumDigits) return;
  rowNumDigits = digits;
  document.documentElement.style.setProperty('--rownum-width', Math.max(48, digits * 7 + 24) + 'px');
}

function applyStatus(status) {
  fileRows = status.rowCount;
  fitRowNumbers();
  indexComplete = status.complete;
  indexFraction = status.fraction;
  if (status.changed) noteSourceChanged();
}

// ─── Row source ─────────────────────────────────────────────────
function rowCount() {
  return viewId === 0 ? Math.min(fileRows, maxRows) : viewCount;
}

function chunkAt(view, i) {
  for (var k = 0; k < chunks.length; k++) {
    var c = chunks[k];
    if (c.view === view && i >= c.start && i < c.start + c.rows.length) return c;
  }
  return null;
}

function pendingAt(view, i) {
  for (var k = 0; k < pending.length; k++) {
    var p = pending[k];
    if (p.view === view && i >= p.start && i < p.end) return p;
  }
  return null;
}

function emptyAt(view, i) {
  emptyReplies = emptyReplies.filter(function(e) { return e.fileRows === fileRows; });
  for (var k = 0; k < emptyReplies.length; k++) {
    var e = emptyReplies[k];
    if (e.view === view && i >= e.start && i < e.end) return e;
  }
  return null;
}

function storeChunk(view, start, rows, ids) {
  if (!rows.length) return;
  chunks.push({ view: view, start: start, rows: rows, ids: ids, chars: rowCost(rows), used: ++useClock });
  evictChunks(shownRows.lo, shownRows.hi);
}

// What rows cost in the cache, in characters: their text, plus a charge for each cell
// kept. Empty cells padding a row to the column count are dropped first (they are drawn
// as empty anyway).
function rowCost(rows) {
  var n = 0;
  for (var i = 0; i < rows.length; i++) {
    var r = rows[i];
    while (r.length && r[r.length - 1] === '') r.pop();
    n += r.length * CELL_COST;
    for (var j = 0; j < r.length; j++) n += r[j].length;
  }
  return n;
}

// Drops least recently used ranges beyond the limits, except those overlapping the rows
// on screen (rows `lo` to `hi` of the current view).
function evictChunks(lo, hi) {
  var total = 0;
  chunks.forEach(function(c) { total += c.chars; });
  if (total <= CACHE_CHARS && chunks.length <= CACHE_RANGES) return;
  var order = chunks.slice().sort(function(a, b) { return a.used - b.used; });
  var drop = new Set();
  var count = chunks.length;
  for (var k = 0; k < order.length && (total > CACHE_CHARS || count > CACHE_RANGES); k++) {
    var c = order[k];
    if (c.view === viewId && c.start < hi && c.start + c.rows.length > lo) continue;
    drop.add(c);
    total -= c.chars;
    count--;
  }
  chunks = chunks.filter(function(c) { return !drop.has(c); });
}

// Returns { cells, number } for row `i` of the current view, or null if not loaded yet.
function getRow(i) {
  var c = chunkAt(viewId, i);
  if (!c) return null;
  var k = i - c.start;
  return { cells: c.rows[k], number: c.ids ? c.ids[k] + 1 : i + 1 };
}

// Asks Swift for rows `start` to `end` of the current view. Swift may return fewer (only
// the rows indexed so far, or as many long rows as fit its size limit); the next render
// asks for the rest if they are still needed.
function requestRows(start, end) {
  var req = { view: viewId, start: start, end: end };
  pending.push(req);
  var knownRows = fileRows;
  window.webkit.messageHandlers.csv.postMessage({
    op: 'rows', view: req.view, start: start, count: end - start
  }).then(function(reply) {
    pending = pending.filter(function(p) { return p !== req; });
    if (!reply || reply.stale) return;
    // Rows of a filtered or sorted view that is no longer shown are not kept.
    if (req.view !== viewId && req.view !== 0) return;
    var rows = reply.rows || [];
    if (rows.length) storeChunk(req.view, start, rows, reply.ids || null);
    else emptyReplies.push({ view: req.view, start: start, end: end, fileRows: knownRows }); // ask again once more rows are known
    if (req.view === viewId) render();
  }, function() {
    pending = pending.filter(function(p) { return p !== req; });
  });
}

// Requests the rows of the current view from `lo` to `hi` that are neither cached nor
// requested. Each request covers up to `pageSize` rows. A gap that ends at cached rows
// (as when scrolling up) is filled from further up, so that it is not asked for a few
// rows at a time.
function fetchMissing(lo, hi, n) {
  var missing = false;
  for (var i = lo; i < hi; ) {
    var c = chunkAt(viewId, i);
    if (c) { c.used = ++useClock; i = c.start + c.rows.length; continue; }
    missing = true;
    var p = pendingAt(viewId, i);
    if (p) { i = p.end; continue; }
    var e = emptyAt(viewId, i);
    if (e) { i = e.end; continue; }
    var end = i;
    while (end < n && end - i < pageSize && !chunkAt(viewId, end) && !pendingAt(viewId, end) && !emptyAt(viewId, end)) end++;
    // The rows needed now first: Swift returns rows from the start of a range, and long
    // rows can make it return only a few.
    requestRows(i, end);
    if (end < n && end - i < pageSize) {
      // A short gap above cached rows (as when scrolling up): fetch the rows above it too,
      // so that scrolling on up does not ask for a row or two at a time.
      var above = i;
      while (above > 0 && end - above < pageSize && !chunkAt(viewId, above - 1) && !pendingAt(viewId, above - 1) &&
             !emptyAt(viewId, above - 1)) above--;
      if (above < i) requestRows(above, i);
    }
    i = end;
  }
  return missing;
}

// ─── Header ─────────────────────────────────────────────────────
function buildHeader(headers) {
  var thead = document.getElementById('csv-thead');
  var tr = document.createElement('tr');

  var th0 = document.createElement('th');
  th0.className = 'row-num-col';
  th0.textContent = '#';
  tr.appendChild(th0);

  headers.forEach(function(h, i) {
    var th = document.createElement('th');
    th.textContent = h || ('Column ' + (i + 1));
    th.title = h;
    th.dataset.col = i;
    th.addEventListener('click', function() { sortBy(i); });
    tr.appendChild(th);
  });

  thead.appendChild(tr);
}

function updateSortIndicators() {
  document.querySelectorAll('#csv-thead th').forEach(function(th) {
    th.classList.remove('sort-asc', 'sort-desc');
    if (th.dataset.col !== undefined && Number(th.dataset.col) === sortColIndex) {
      th.classList.add(sortAsc ? 'sort-asc' : 'sort-desc');
    }
  });
}

// ─── Virtual scroll ──────────────────────────────────────────────
// The scrollable height is capped at MAX_SCROLL_PX. Beyond that, scroll positions are
// mapped proportionally onto rows, so the last row can always be reached.
function scheduleRender() {
  if (rafPending) return;
  rafPending = true;
  requestAnimationFrame(function() { rafPending = false; render(); });
}

function render() {
  if (sourceChanged) return;
  var container = document.getElementById('table-container');
  var n = rowCount();
  var fullHeight = n * ROW_H;
  var height = Math.min(fullHeight, MAX_SCROLL_PX);
  var viewport = Math.max(0, container.clientHeight - HEADER_H);
  var s = container.scrollTop;

  // Position within the full (unscaled) table that is at the top of the viewport.
  var p = s;
  if (fullHeight > height) {
    var maxScroll = height - viewport;
    var fullMax = fullHeight - viewport;
    p = maxScroll > 0 ? Math.min(fullMax, s * fullMax / maxScroll) : 0;
  }
  var first = Math.min(Math.floor(p / ROW_H), Math.max(0, n - 1));
  var sub = p - first * ROW_H;
  var visible = Math.ceil(viewport / ROW_H) + 1;
  var start = Math.max(0, first - BUFFER_ROWS);
  var end = Math.min(n, first + visible + BUFFER_ROWS);

  var top = Math.max(0, s - sub - (first - start) * ROW_H);
  var bottom = Math.max(0, height - top - (end - start) * ROW_H);
  document.getElementById('top-spacer').style.height = top + 'px';
  document.getElementById('bottom-spacer').style.height = bottom + 'px';

  // Fetch any rows this window needs, and keep the cache within its limits.
  shownRows = { lo: start, hi: end };
  var missing = fetchMissing(start, end, n);
  evictChunks(start, end);

  // Before the early return below: the empty state can change without the rows changing
  // (e.g. when reading finishes and there are still no rows).
  showEmptyMessage(n === 0 && !queryBusy && (viewId !== 0 || indexComplete));

  var key = viewId + ':' + start + ':' + end + ':' + missing;
  if (key === renderKey && !missing) return;
  renderKey = key;

  var html = '';
  for (var i = start; i < end; i++) {
    var row = getRow(i);
    if (!row) {
      html += '<tr class="loading"><td class="row-num-col"></td>';
      for (var c = 0; c < colCount; c++) html += '<td></td>';
      html += '</tr>';
      continue;
    }
    html += '<tr data-row="' + i + '"><td class="row-num-col">' + row.number + '</td>';
    for (var j = 0; j < colCount; j++) {
      var cell = row.cells[j] || '';
      if (cell.length > MAX_TEXT) cell = cell.slice(0, MAX_TEXT) + '…';
      html += '<td>' + escapeHtml(cell) + '</td>';
    }
    html += '</tr>';
  }
  document.getElementById('csv-tbody').innerHTML = html;

  if (!paintedReported && n > 0 && !missing) {
    paintedReported = true;
    window.webkit.messageHandlers.csv.postMessage({ op: 'painted' });
  }
}

// Tooltips are set on demand so long cells are not copied into the DOM on every scroll.
function onCellHover(e) {
  var td = e.target.closest('td');
  if (!td || td.title || td.classList.contains('row-num-col')) return;
  var tr = td.parentElement;
  if (!tr.dataset.row) return;
  var i = Number(tr.dataset.row);
  var row = getRow(i);
  var col = td.cellIndex - 1;
  if (!row || col < 0 || !row.cells[col]) return;
  var text = row.cells[col];
  td.title = text;
  // Pages carry only the start of long cells; ask for the whole text.
  if (text.charAt(text.length - 1) !== '…') return;
  var view = viewId;
  window.webkit.messageHandlers.csv.postMessage({ op: 'cell', view: view, row: i, column: col }).then(function(reply) {
    if (reply && typeof reply.text === 'string' && view === viewId && tr.dataset.row === String(i)) td.title = reply.text;
  }, function() {});
}

function showEmptyMessage(show) {
  var el = document.getElementById('empty-message');
  if (show) {
    if (!el) {
      el = document.createElement('div');
      el.id = 'empty-message';
      document.body.appendChild(el);
    }
    el.textContent = filterText.trim() ? 'No matching rows' : 'No rows';
  } else if (el) {
    el.remove();
  }
}

// ─── Sort / filter (run natively over the whole file) ────────────
function sortBy(colIndex) {
  if (sortColIndex === colIndex) {
    sortAsc = !sortAsc;
  } else {
    sortColIndex = colIndex;
    sortAsc = true;
  }
  updateSortIndicators();
  runQuery('Sorting…');
}

function onSearchInput(e) {
  clearTimeout(searchTimer);
  var q = e.target.value;
  searchTimer = setTimeout(function() { setFilter(q); }, 200);
}

function setFilter(query) {
  document.getElementById('search-input').value = query;
  if (query.trim() === filterText.trim()) return;
  filterText = query;
  runQuery('Filtering…');
}

function runQuery(label) {
  if (sourceChanged) return;
  var seq = ++querySeq;
  queryBusy = label;
  updateStatus();
  window.webkit.messageHandlers.csv.postMessage({
    op: 'query', filter: filterText, sortColumn: sortColIndex, ascending: sortAsc
  }).then(function(reply) {
    if (seq !== querySeq || !reply || reply.cancelled) return;
    queryBusy = '';
    viewId = reply.view;
    viewCount = reply.count || 0;
    renderKey = '';
    document.getElementById('table-container').scrollTop = 0;
    render();
    updateStatus();
  }, function() {
    if (seq === querySeq) { queryBusy = ''; updateStatus(); }
  });
}

// ─── Status bar ──────────────────────────────────────────────────
function updateStatus() {
  var el = document.getElementById('status-text');
  if (sourceChanged) {
    el.textContent = 'File changed while open';
    return;
  }
  var parts = [];
  if (queryBusy) {
    parts.push(queryBusy);
  } else if (viewId !== 0 && filterText.trim()) {
    parts.push(fmt(viewCount) + ' of ' + fmt(Math.min(fileRows, maxRows)) + (indexComplete ? '' : '+') + ' rows');
  } else {
    var n = Math.min(fileRows, maxRows);
    parts.push(fmt(n) + (indexComplete ? '' : '+') + ' row' + (n !== 1 ? 's' : ''));
  }
  if (!indexComplete) parts.push('reading ' + Math.floor(indexFraction * 100) + '%');
  parts.push((totalCols > colCount ? fmt(colCount) + ' of ' : '') + fmt(totalCols) + ' col' + (totalCols !== 1 ? 's' : ''));
  el.textContent = parts.join(' · ');

  var notice = document.getElementById('truncation-notice');
  var cut = [];
  if (fileRows > maxRows) cut.push(fmt(maxRows) + ' of ' + fmt(fileRows) + (indexComplete ? '' : '+') + ' rows');
  if (totalCols > colCount) cut.push(fmt(colCount) + ' of ' + fmt(totalCols) + ' columns');
  if (cut.length) {
    notice.textContent = 'Showing first ' + cut.join(' and ');
    notice.style.display = 'block';
  } else {
    notice.style.display = 'none';
  }
}

// ─── Utilities ───────────────────────────────────────────────────
function fmt(n) {
  return n.toLocaleString();
}

function escapeHtml(s) {
  if (!s) return '';
  return s
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}
