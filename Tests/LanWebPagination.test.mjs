import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { runInNewContext } from 'node:vm';

const assets = new URL('../DeskFuseApp/Resources/LanWeb/', import.meta.url);
const html = readFileSync(new URL('index.html', assets), 'utf8');
const app = readFileSync(new URL('app.js', assets), 'utf8');
const flush = () => new Promise((resolve) => setImmediate(resolve));

function fixture(itemHeights = {}) {
  const changes = [];
  let scrollY = 0;
  let revision = 1;
  let stateStatus = 200;
  const intervals = new Set();
  const timers = new Map();
  let nextTimer = 0;
  const eventTarget = () => ({
    listeners: new Map(),
    addEventListener(name, fn) { this.listeners.set(name, fn); },
    fire(name) { this.listeners.get(name)?.({ target: this }); },
  });
  const height = (card) => itemHeights[card.dataset.itemId] ?? 100;
  function element(tag = '') {
    const entry = {
      ...eventTarget(), tag, children: [], dataset: {}, value: '', textContent: '',
      classList: { toggle() {}, contains: (name) => entry.className?.split(' ').includes(name) },
      setAttribute() {},
      append(...children) { this.children.push(...children); },
      replaceChildren(...children) { this.children = children; },
      getBoundingClientRect() {
        const items = elements.get('items');
        const index = items.children.indexOf(this);
        const half = Math.ceil(items.children.length / 2);
        const columnStart = items.classList.contains('masonry') && index >= half ? half : 0;
        const top = items.children.slice(columnStart, index).reduce((top, card) => top + height(card), 300 - scrollY);
        return { top, bottom: top + height(this) };
      },
    };
    return entry;
  }
  const elements = new Map([...html.matchAll(/<([\w-]+)[^>]*\bid="([^"]+)"([^>]*)>/g)].map(([, tag, id, tail]) => [
    id, Object.assign(element(tag), { hidden: /\bhidden\b/.test(tail) }),
  ]));
  const document = {
    ...eventTarget(), hidden: false, createElement: element, createElementNS: (_, tag) => element(tag),
    getElementById: (id) => elements.get(id),
  };
  const window = { ...eventTarget(), innerHeight: 500, scrollBy: (_, delta) => { scrollY += delta; changes.push(delta); } };
  const response = (data, status = 200) => ({ ok: status === 200, status, json: async () => data });
  const requests = [];
  const observers = [];
  class Observer {
    constructor(callback) { this.callback = callback; observers.push(this); }
    observe(target) { assert.equal(target, elements.get('page-sentinel')); }
    disconnect() { this.disconnected = true; }
    emit(isIntersecting = true) { this.callback([{ isIntersecting }]); }
  }
  runInNewContext(app, {
    document, window, localStorage: { getItem: () => null, setItem() {} }, IntersectionObserver: Observer,
    AbortController, URLSearchParams,
    setTimeout(fn, ms) { timers.set(++nextTimer, { fn, ms }); return nextTimer; },
    clearTimeout(id) { timers.delete(id); },
    setInterval(fn) { intervals.add(fn); return fn; }, clearInterval(fn) { intervals.delete(fn); },
    fetch(path, { signal }) {
      const url = new URL(path, 'http://test.invalid');
      if (url.pathname === '/api/state') return Promise.resolve(response({ revision }, stateStatus));
      assert.equal(url.pathname, '/api/items');
      return new Promise((resolve) => requests.push({
        signal, query: url.searchParams.get('query'), offset: Number(url.searchParams.get('offset')),
        limit: Number(url.searchParams.get('limit')),
        finish(ids, nextOffset = null) { resolve(response({ items: ids.map((id) => ({ id, available: true })), next_offset: nextOffset })); },
        fail(status = 500) { resolve(response({ error: '请求失败' }, status)); },
      }));
    },
  });
  return {
    requests, observers, elements, changes,
    cards: () => elements.get('items').children.map((card) => card.dataset.itemId),
    async browse() { await flush(); elements.get('tab-browse').fire('click'); await flush(); },
    async poll(nextRevision = revision, status = stateStatus) {
      revision = nextRevision;
      stateStatus = status;
      for (const tick of intervals) void tick();
      await flush();
    },
    debounce() {
      for (const [id, timer] of timers) if (timer.ms === 250) { timers.delete(id); timer.fn(); }
    },
    scrollTo(y) { scrollY = y; },
  };
}

test('a sentinel that stays visible loads consecutive pages, once each', async () => {
  assert.doesNotMatch(html, /load-more|加载更多/);
  const page = fixture();
  await page.browse();
  page.requests[0].finish(['a'], 1);
  await flush();
  const first = page.observers[0];
  first.emit(false);
  assert.equal(page.requests.length, 1);
  first.emit();
  first.emit();
  assert.equal(page.requests.length, 2);
  page.requests[1].finish(['a', 'b'], 3);
  await flush();
  assert.equal(first.disconnected, true);
  first.emit();
  assert.equal(page.requests.length, 2);
  page.observers[1].emit();
  page.requests[2].finish(['c']);
  await flush();
  assert.deepEqual(page.requests.map(({ offset }) => offset), [0, 1, 3]);
  assert.deepEqual(page.cards(), ['a', 'b', 'c']);
  assert.deepEqual(page.changes, []);
  assert.equal(page.observers.length, 2);
});

test('a failed continuation stays paused across polling and retries the failed offset once', async () => {
  const page = fixture();
  await page.browse();
  page.requests[0].finish(['a'], 1);
  await flush();
  page.observers[0].emit();
  page.requests[1].finish(['unexpected'], 1);
  await flush();
  assert.deepEqual(page.cards(), ['a']);
  assert.match(page.elements.get('page-error').textContent, /分页游标无效/);
  const retry = page.elements.get('retry-list');
  assert.equal(retry.hidden, false);
  await page.poll(2);
  await page.poll();
  assert.equal(page.requests.length, 2);
  retry.fire('click');
  retry.fire('click');
  assert.equal(page.requests.length, 3);
  assert.equal(page.requests[2].offset, 1);
  page.requests[2].fail();
  await flush();
  await page.poll();
  assert.equal(page.requests.length, 3);
  retry.fire('click');
  page.requests[3].finish(['b']);
  await flush();
  assert.deepEqual(page.cards(), ['a', 'b']);
  assert.equal(retry.hidden, true);
});

test('search invalidates outstanding pages and does not let polling bypass debounce', async () => {
  const page = fixture();
  await page.browse();
  page.requests[0].finish(['a'], 1);
  await flush();
  page.observers[0].emit();
  const search = page.elements.get('search');
  search.value = 'needle';
  search.fire('input');
  assert.equal(page.requests[1].signal.aborted, true);
  await page.poll(2);
  assert.equal(page.requests.length, 2);
  page.debounce();
  assert.equal(page.requests[2].query, 'needle');
  assert.equal(page.requests[2].offset, 0);
  assert.deepEqual(page.cards(), ['a']);
  page.requests[2].finish(['needle']);
  page.requests[1].fail(401);
  await flush();
  assert.deepEqual(page.cards(), ['needle']);
});

test('expired access stops polling and ignores a late continuation', async () => {
  const page = fixture();
  await page.browse();
  page.requests[0].finish(['a'], 1);
  await flush();
  page.observers[0].emit();
  await page.poll(1, 401);
  assert.equal(page.requests[1].signal.aborted, true);
  page.requests[1].finish(['stale']);
  await flush();
  assert.deepEqual(page.cards(), []);
  assert.match(page.elements.get('list-message').textContent, /重新扫码/);
  page.observers[0].emit();
  page.elements.get('retry-list').fire('click');
  page.elements.get('search').fire('input');
  page.debounce();
  await page.poll();
  assert.equal(page.requests.length, 2);
});

test('refresh keeps the loaded range and the visible card instead of returning to page one', async () => {
  const page = fixture();
  const first = Array.from({ length: 40 }, (_, index) => String(index));
  await page.browse();
  page.requests[0].finish(first, 40);
  await flush();
  page.observers[0].emit();
  page.requests[1].finish(['40', '41']);
  await flush();
  page.scrollTo(4300);
  await page.poll(2);
  assert.equal(page.requests[2].limit, 42);
  assert.equal(page.cards().length, 42);
  const before = page.elements.get('items').children[40].getBoundingClientRect().top;
  page.requests[2].finish(['new', ...first, '40'], 42);
  await flush();
  assert.equal(page.elements.get('items').children[41].getBoundingClientRect().top, before);
  assert.deepEqual(page.changes, [100]);
});

test('appending in masonry compensates for the columns being rebalanced', async () => {
  const page = fixture({ c: 200 });
  await page.browse();
  page.elements.get('view-masonry').fire('click');
  page.requests[0].finish(['a', 'b', 'c', 'd'], 4);
  await flush();
  page.scrollTo(500);
  const card = page.elements.get('items').children[3];
  const before = card.getBoundingClientRect().top;
  page.observers[0].emit();
  page.requests[1].finish(['e', 'f']);
  await flush();
  assert.equal(card.getBoundingClientRect().top, before);
  assert.deepEqual(page.changes, [-200]);
  assert.deepEqual(page.cards(), ['a', 'b', 'c', 'd', 'e', 'f']);
});
