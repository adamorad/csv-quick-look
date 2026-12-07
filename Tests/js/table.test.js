// Tests for the preview page's row fetching and cache (CSVQLExtension/Resources/table.js).
// Run: node Tests/js/table.test.js [path/to/table.js]
// The page runs against a stub DOM and a fake Swift side that answers row requests the
// way PreviewViewController does: at most `pageBytes` characters of rows per reply.
'use strict';
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const assert = require('assert');

const script = fs.readFileSync(process.argv[2] || path.join(__dirname, '../../CSVQLExtension/Resources/table.js'), 'utf8');

function makePage(opts) {
  const els = {};
  function el(id) {
    return {
      id, style: {}, dataset: {}, textContent: '', innerHTML: '', value: '', disabled: false,
      clientHeight: opts.viewportPx || 400, scrollTop: 0,
      classList: { add() {}, remove() {}, contains() { return false; } },
      addEventListener() {}, appendChild(c) { if (c.id) els[c.id] = c; }, remove() { delete els[this.id]; },
    };
  }
  const queue = []; // undelivered replies
  const requests = [];
  const cellRequests = [];
  const cssVars = {};
  let lastView = 0;
  const rowText = opts.rowText;
  const host = {
    postMessage(m) {
      return new Promise(resolve => {
        if (m.op === 'query') { resolve({ view: ++lastView, count: opts.total }); return; }
        if (m.op === 'cell') { cellRequests.push(m); resolve({ text: 'full text of ' + m.row + ':' + m.column }); return; }
        if (m.op !== 'rows') { resolve({}); return; }
        requests.push({ start: m.start, count: m.count });
        let rows = [];
        if (!(opts.empty && opts.empty(m.start))) {
          let chars = 0;
          for (let i = m.start; i < Math.min(opts.total, m.start + m.count); i++) {
            const r = [String(i), rowText(i)].concat(opts.padding ? new Array(opts.padding).fill('') : []);
            chars += r[1].length;
            if (rows.length && chars > opts.pageBytes) break;
            rows.push(r);
          }
        }
        // `more` is what the previous page protocol (1269d6a) used to ask for the rest.
        const more = rows.length > 0 && rows.length < Math.min(m.count, opts.total - m.start);
        const ids = m.view ? rows.map((_, k) => m.start + k) : undefined;
        const reply = () => resolve({ view: m.view, start: m.start, rows, more, ids });
        reply.start = m.start;
        queue.push(reply);
      });
    },
  };
  const ctx = {
    console, Math, JSON, Number, String, Array, Set, Map, Object, setTimeout, clearTimeout,
    document: {
      documentElement: { style: { setProperty(k, v) { cssVars[k] = v; } } },
      getElementById: id => (id === 'empty-message' || id === 'changed-message') ? (els[id] || null) : (els[id] || (els[id] = el(id))),
      createElement: () => el(''),
      body: { classList: { add() {}, remove() {} }, appendChild(c) { if (c.id) els[c.id] = c; } },
      querySelectorAll: () => [],
    },
    requestAnimationFrame: f => f(),
  };
  ctx.window = { addEventListener() {}, webkit: { messageHandlers: { csv: host } } };
  vm.createContext(ctx);
  vm.runInContext(script, ctx);
  const first = [];
  let firstPageCut = false;
  for (let i = 0; i < Math.min(opts.total, opts.pageSize); i++) {
    first.push([String(i), rowText(i)]);
    if (first.length > 1 && first.reduce((n, r) => n + r[1].length, 0) > opts.pageBytes) { first.pop(); firstPageCut = true; break; }
  }
  ctx.initTable({
    isDark: false, fileName: 't.csv', headers: ['n', 'text'], totalColumns: 2, rows: first, firstPageCut, // firstPageCut: used by 1269d6a only
    status: { rowCount: opts.total, fraction: 1, complete: true }, maxRows: 1e9, pageSize: opts.pageSize,
  });
  const container = els['table-container'];
  return {
    ctx, requests, cellRequests, cssVars,
    // Delivers replies (all, or the first `n`) and lets the page react.
    // At most 2,000 replies per call, so that a page that keeps asking cannot hang the test.
    async deliver(n) {
      let k = n === undefined ? 2000 : n;
      while (queue.length && k-- > 0) { queue.shift()(); await new Promise(r => setImmediate(r)); }
    },
    // Delivers only replies to requests starting in [lo, hi), until none is left.
    async deliverRange(lo, hi) {
      for (let round = 0; round < 500; round++) {
        const k = queue.findIndex(f => f.start >= lo && f.start < hi);
        if (k < 0) return;
        queue.splice(k, 1)[0]();
        await new Promise(r => setImmediate(r));
      }
    },
    queued() { return queue.length; },
    async settle() { for (let i = 0; i < 20 && queue.length; i++) await this.deliver(); },
    scrollToRow(i) { container.scrollTop = i * 28; ctx.render(); },
    row(i) { const r = ctx.getRow(i); return r && r.cells[0]; },
    // Cells kept for the current view's cached rows, and for any other view.
    cachedCells(n) { let c = 0; for (let i = 0; i < n; i++) { const r = ctx.getRow(i); if (r) c += r.cells.length; } return c; },
    cachedChars(n) { let c = 0; for (let i = 0; i < n; i++) { const r = ctx.getRow(i); if (r) c += r.cells[1].length; } return c; },
    windowRows() { const first = Math.floor(container.scrollTop / 28); return [Math.max(0, first - 10), first + 25]; },
  };
}

const tests = {
  // Review round 6, finding 1: a jump into dense rows must not cache a whole page of them.
  async 'dense rows keep the cache within its limit'() {
    const dense = 'd'.repeat(2_000_000);
    const p = makePage({ total: 400, pageSize: 200, pageBytes: 4_000_000, rowText: i => (i < 20 ? 'short' : dense) });
    p.scrollToRow(150);
    await p.settle();
    const [lo, hi] = p.windowRows();
    for (let i = lo; i < hi; i++) assert.strictEqual(p.row(i), String(i), `row ${i} shown`);
    const onScreen = (hi - lo) * dense.length;
    const cached = p.cachedChars(400);
    assert.ok(cached <= 32_000_000 + onScreen, `cached ${cached} chars, limit ${32_000_000} + ${onScreen} on screen`);
  },

  // Review round 6, finding 3: scroll away while the rest of the window's rows are being
  // fetched, let other rows evict what was cached there, and come back before the reply
  // arrives. The late reply must still lead to the window being filled.
  async 'a late reply after eviction still fills the window'() {
    const dense = 'd'.repeat(1_000_000);
    const p = makePage({ total: 2000, pageSize: 50, pageBytes: 4_000_000, rowText: () => dense });
    p.scrollToRow(100);
    await p.deliver(p.queued()); // first replies only; requests for the rest stay unanswered
    assert.ok(p.queued() > 0, 'the rest of the window is being fetched');
    p.scrollToRow(1500);
    await p.deliverRange(1000, 2000); // fills the rows near 1500, evicting those near 100
    p.scrollToRow(100);
    await p.settle();
    const [lo, hi] = p.windowRows();
    for (let i = lo; i < hi; i++) assert.strictEqual(p.row(i), String(i), `row ${i} shown`);
  },

  // A reply with no rows must not be asked for again and again.
  async 'an empty reply is not repeated'() {
    const p = makePage({ total: 1000, pageSize: 50, pageBytes: 1e9, rowText: () => 'x', empty: s => s >= 500 });
    p.scrollToRow(600);
    await p.deliver(100);
    p.ctx.render();
    await p.deliver(100);
    const repeats = p.requests.filter(r => r.start >= 500).length;
    assert.ok(repeats <= 2, `${repeats} requests for rows that come back empty`);
  },

  // Scrolling up a row or two at a time must not ask for a row or two at a time.
  async 'scrolling up asks for whole pages'() {
    const p = makePage({ total: 100000, pageSize: 200, pageBytes: 1e9, rowText: () => 'x' });
    p.scrollToRow(50000);
    await p.settle();
    const before = p.requests.length;
    for (let r = 50000; r > 49000; r -= 2) { p.scrollToRow(r); await p.settle(); }
    const made = p.requests.length - before;
    assert.ok(made <= 12, `${made} requests to scroll up 1,000 rows`);
    for (let i = 48990; i < 49020; i++) assert.strictEqual(p.row(i), String(i));
  },

  // Review round 7, finding 1: empty cells padding wide rows count against the cache too.
  async 'padded wide rows keep the cache within its limit'() {
    const p = makePage({ total: 200000, pageSize: 200, pageBytes: 1e9, rowText: () => 'x', padding: 998 });
    for (let r = 0; r < 200000; r += 571) { p.scrollToRow(r); await p.settle(); }
    const cells = p.cachedCells(200000);
    assert.ok(cells <= 3_000_000, `${cells} cells cached`);
  },

  // Review round 7, finding 2: scrolling up into long rows fills the rows on screen first.
  async 'scrolling up into long rows shows them first'() {
    const dense = 'd'.repeat(1_000_000);
    const p = makePage({ total: 2000, pageSize: 200, pageBytes: 4_000_000, rowText: i => (i < 300 ? 'short' : dense) });
    p.scrollToRow(500);
    await p.settle();
    p.scrollToRow(488);
    let replies = 0;
    while (p.row(488) !== '488' && replies < 100) { await p.deliver(1); replies++; }
    // 12 rows of 1 MB are missing on screen and a reply holds 4 of them: 3 replies, plus
    // one for the rows above, fetched alongside.
    assert.ok(replies <= 4, `${replies} replies before row 488 appeared`);
  },

  // Review round 7, finding 3: rows of a filter view that was cleared are not kept.
  async 'replies for a cleared view are dropped'() {
    const dense = 'd'.repeat(1_000_000);
    const p = makePage({ total: 2000, pageSize: 50, pageBytes: 4_000_000, rowText: () => dense });
    p.ctx.setFilter('d'); // view 1 is shown and its rows requested (queries answer at once)
    await p.deliver(1); // a reply for view 0, requested before
    p.ctx.setFilter(''); // view 2
    await p.deliver(1); // the late reply for view 1
    let other = 0;
    for (const c of p.ctx.chunks || []) if (c.view === 1) other += c.rows.length;
    assert.strictEqual(other, 0, `${other} rows of the cleared view kept`);
  },

  async 'a tooltip asks for the whole of a cut cell'() {
    const p = makePage({ total: 10, pageSize: 50, pageBytes: 1e9, rowText: i => (i === 3 ? 'start of a long cell…' : 'short') });
    function hover(row, col) {
      const td = { title: '', cellIndex: col + 1, classList: { contains: () => false } };
      td.parentElement = { dataset: { row: String(row) } };
      td.closest = () => td;
      p.ctx.onCellHover({ target: td });
      return td;
    }
    const shortCell = hover(2, 1);
    assert.strictEqual(shortCell.title, 'short');
    const cut = hover(3, 1);
    await new Promise(r => setImmediate(r));
    assert.strictEqual(p.cellRequests.length, 1);
    assert.strictEqual(cut.title, 'full text of 3:1');
  },

  // Hands-on test: row numbers of a large file were cut off ("163…").
  async 'the row-number column fits the largest row number'() {
    const small = makePage({ total: 900, pageSize: 50, pageBytes: 1e9, rowText: () => 'x' });
    assert.strictEqual(small.cssVars['--rownum-width'], '48px');
    const big = makePage({ total: 2_106_885, pageSize: 50, pageBytes: 1e9, rowText: () => 'x' });
    assert.ok(parseInt(big.cssVars['--rownum-width'], 10) >= 7 * 7 + 20, big.cssVars['--rownum-width']);
  },

  async 'rows arrive in order with long rows cut into several replies'() {
    const p = makePage({ total: 300, pageSize: 200, pageBytes: 3_000, rowText: i => 'y'.repeat(1000 + i) });
    for (let r = 0; r < 300; r += 20) { p.scrollToRow(r); await p.settle(); }
    for (let i = 270; i < 300; i++) assert.strictEqual(p.row(i), String(i));
  },
};

(async () => {
  let failed = 0;
  for (const [name, fn] of Object.entries(tests)) {
    try { await fn(); console.log('ok   ', name); }
    catch (e) { failed++; console.log('FAIL ', name, '\n      ', e.message); }
  }
  process.exit(failed ? 1 : 0);
})();
