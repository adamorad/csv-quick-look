'use strict';

// The table shows rows from a "view": view 0 is the file in its own order; other views
// are filtered and/or sorted row lists built natively by Swift. Rows are fetched from
// Swift a page at a time as they scroll into sight and kept in a small cache.

// ─── State ──────────────────────────────────────────────────────
var ROW_H = 28;              // px; must match CSS --row-height
var HEADER_H = 32;           // px; must match CSS --header-height
var BUFFER_ROWS = 10;        // rows rendered above and below the visible ones
var MAX_SCROLL_PX = 8000000; // stay well under WebKit's element height limit
var CACHE_PAGES = 40;
var CACHE_CHARS = 32000000;  // characters kept in cached pages (about 64 MB)
var MAX_TEXT = 300;          // characters drawn per cell; the tooltip shows the rest

var colCount = 0;
var totalCols = 0; // columns in the file; only the first colCount are shown
var pageSize = 200;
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

var cache = new Map();       // "view:page" -> { rows, ids, fetchedAt, partial, chars }, least recently used first
var windowPages = { view: 0, first: 0, last: -1 }; // pages the rendered rows need; never evicted
var inFlight = new Set();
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
  storePage(0, 0, cfg.rows, null, fileRows, !!cfg.firstPageCut);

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

function applyStatus(status) {
  fileRows = status.rowCount;
  indexComplete = status.complete;
  indexFraction = status.fraction;
  if (status.changed) noteSourceChanged();
}

// ─── Row source ─────────────────────────────────────────────────
function rowCount() {
  return viewId === 0 ? Math.min(fileRows, maxRows) : viewCount;
}

function cacheKey(view, page) { return view + ':' + page; }

// `partial`: Swift cut the page short because its rows are long; the rest is fetched
// when it is scrolled into sight.
function storePage(view, page, rows, ids, fetchedAt, partial, chars) {
  var key = cacheKey(view, page);
  cache.delete(key);
  if (chars === undefined) chars = pageChars(rows);
  cache.set(key, { rows: rows, ids: ids, fetchedAt: fetchedAt, partial: partial, chars: chars });
  evictPages();
}

function pageChars(rows) {
  var n = 0;
  for (var i = 0; i < rows.length; i++) {
    var r = rows[i];
    for (var j = 0; j < r.length; j++) n += r[j].length;
  }
  return n;
}

// Drops least recently used pages beyond the page and character limits, except those the
// rendered rows need.
function evictPages() {
  var total = 0;
  cache.forEach(function(e) { total += e.chars; });
  var size = cache.size;
  var keys = Array.from(cache.keys());
  for (var i = 0; i < keys.length && (size > CACHE_PAGES || total > CACHE_CHARS); i++) {
    var parts = keys[i].split(':');
    var v = Number(parts[0]), p = Number(parts[1]);
    if (v === windowPages.view && p >= windowPages.first && p <= windowPages.last) continue;
    total -= cache.get(keys[i]).chars;
    cache.delete(keys[i]);
    size--;
  }
}

// Returns { cells, number } for row `i` of the current view, or null if not loaded yet.
function getRow(i) {
  var page = Math.floor(i / pageSize);
  var entry = cache.get(cacheKey(viewId, page));
  if (!entry) return null;
  var k = i - page * pageSize;
  if (k >= entry.rows.length) return null; // page fetched while the index was shorter
  return { cells: entry.rows[k], number: entry.ids ? entry.ids[k] + 1 : i + 1 };
}

// Fetches the rows of `page` that are not cached yet (all of them, or the rest of a page
// that was cut short or fetched while the index was shorter).
function requestPage(page) {
  var view = viewId;
  var key = cacheKey(view, page);
  if (inFlight.has(key)) return;
  inFlight.add(key);
  var knownRows = fileRows;
  var had = cache.get(key);
  var have = had ? had.rows.length : 0;
  window.webkit.messageHandlers.csv.postMessage({
    op: 'rows', view: view, start: page * pageSize + have, count: pageSize - have
  }).then(function(reply) {
    inFlight.delete(key);
    if (!reply || reply.stale) return;
    var cur = cache.get(key);
    var rows = reply.rows, ids = reply.ids || null, chars;
    if (have > 0) {
      // Only extend the rows this request continued from; otherwise the next render asks again.
      if (!cur || cur.rows.length !== have) return;
      chars = cur.chars + pageChars(rows);
      rows = cur.rows.concat(rows);
      ids = cur.ids && ids ? cur.ids.concat(ids) : null;
    }
    storePage(reply.view, page, rows, ids, knownRows, !!reply.more, chars);
    if (reply.view === viewId) render();
  }, function() {
    inFlight.delete(key);
  });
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

  // Fetch any rows this window needs.
  var missing = false;
  windowPages = { view: viewId, first: Math.floor(start / pageSize), last: Math.floor(Math.max(start, end - 1) / pageSize) };
  for (var pg = Math.floor(start / pageSize); pg * pageSize < end; pg++) {
    var entry = cache.get(cacheKey(viewId, pg));
    if (entry) {
      storePage(viewId, pg, entry.rows, entry.ids, entry.fetchedAt, entry.partial, entry.chars); // mark as recently used
      if (entry.rows.length < Math.min(pageSize, end - pg * pageSize)) {
        missing = true;
        // The rest of a page cut short, or rows indexed since the page was fetched.
        if (entry.partial || (viewId === 0 && fileRows > entry.fetchedAt)) requestPage(pg);
      }
    } else {
      missing = true;
      requestPage(pg);
    }
  }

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
  var row = getRow(Number(tr.dataset.row));
  var col = td.cellIndex - 1;
  if (row && col >= 0 && row.cells[col]) td.title = row.cells[col];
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
