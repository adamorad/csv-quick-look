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
  const rowText = opts.rowText;
  const host = {
    postMessage(m) {
      return new Promise(resolve => {
        if (m.op !== 'rows') { resolve({}); return; }
        requests.push({ start: m.start, count: m.count });
        let rows = [];
        if (!(opts.empty && opts.empty(m.start))) {
          let chars = 0;
          for (let i = m.start; i < Math.min(opts.total, m.start + m.count); i++) {
            const r = [String(i), rowText(i)];
            chars += r[1].length;
            if (rows.length && chars > opts.pageBytes) break;
            rows.push(r);
          }
        }
        // `more` is what the previous page protocol (1269d6a) used to ask for the rest.
        const more = rows.length > 0 && rows.length < Math.min(m.count, opts.total - m.start);
        const reply = () => resolve({ view: m.view, start: m.start, rows, more });
        reply.start = m.start;
        queue.push(reply);
      });
    },
  };
  const ctx = {
    console, Math, JSON, Number, String, Array, Set, Map, Object, setTimeout, clearTimeout,
    document: {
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
    ctx, requests,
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
    assert.ok(made <= 8, `${made} requests to scroll up 1,000 rows`);
    for (let i = 48990; i < 49020; i++) assert.strictEqual(p.row(i), String(i));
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
