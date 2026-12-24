const assert = require('node:assert/strict');
const { test, before, beforeEach, afterEach, after } = require('node:test');
const { mkdtempSync, rmSync } = require('node:fs');
const { tmpdir } = require('node:os');
const path = require('node:path');
const { build } = require('esbuild');
const { JSDOM } = require('jsdom');

const dom = new JSDOM('<!doctype html><html><body></body></html>', { url: 'http://localhost/menu-test' });
for (const key of ['window', 'document', 'navigator', 'HTMLElement', 'Element', 'Node', 'Event', 'KeyboardEvent', 'MouseEvent', 'localStorage']) {
  Object.defineProperty(globalThis, key, { configurable: true, value: dom.window[key] });
}
dom.window.HTMLElement.prototype.scrollIntoView = () => {};
globalThis.IS_REACT_ACT_ENVIRONMENT = true;
const React = require('react');
const { createRoot } = require('react-dom/client');
const { act } = React;
const directory = mkdtempSync(path.join(tmpdir(), 'ghostpen-menu-test-'));
let Menu, root, listeners, calls, running, answerRequest, visibility, selection;

before(async () => {
  const outfile = path.join(directory, 'Menu.cjs');
  await build({
    entryPoints: [path.join(__dirname, '../src/Menu.tsx')], outfile,
    bundle: true, platform: 'node', format: 'cjs', jsx: 'automatic',
    plugins: [{
      name: 'native-bridge',
      setup(b) {
        // As in summary.test.cjs: only the native shell is mocked.
        b.onResolve({ filter: /^\.\/oriel$/ }, () => ({ path: 'oriel', namespace: 'test' }));
        b.onLoad({ filter: /.*/, namespace: 'test' }, () => ({ contents: 'export const orielWindow = { current: () => ({ hide: () => window.hideMenu() }) };' }));
        b.onResolve({ filter: /^react(?:\/.*)?$/ }, ({ path: specifier }) => ({ path: require.resolve(specifier), external: true }));
      },
    }],
  });
  Menu = require(outfile).default;
});

const names = () => calls.map(({ name }) => name);
const count = (name) => names().filter((n) => n === name).length;
const settle = () => act(async () => { for (let i = 0; i < 5; i++) await new Promise((r) => setTimeout(r, 0)); });
const press = async (key) => {
  act(() => { window.dispatchEvent(new KeyboardEvent('keydown', { key, code: /\d/.test(key) ? `Digit${key}` : key, bubbles: true })); });
  await settle();
};
const trigger = async () => {
  visibility = 'visible';
  act(() => { for (const callback of listeners.get('ghostpen://show')) callback({ payload: {} }); });
  await settle();
};
// The window is hidden by the page, the backend (to paste) or the desktop.
const hide = async () => {
  visibility = 'hidden';
  act(() => { document.dispatchEvent(new Event('visibilitychange')); });
  await settle();
};
const text = () => document.body.textContent;

beforeEach(async () => {
  listeners = new Map();
  calls = [];
  running = [];
  answerRequest = async () => 7;
  selection = { kind: 'text', text: 'teh text', from_clipboard: false };
  visibility = 'visible';
  Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => visibility });
  window.hideMenu = async () => { calls.push({ name: 'hide' }); };
  window.oriel = {
    listen(name, callback) {
      if (!listeners.has(name)) listeners.set(name, new Set());
      listeners.get(name).add(callback);
      return () => listeners.get(name).delete(callback);
    },
    async invoke(name, args) {
      calls.push({ name, args });
      if (name === 'get_selection') return selection;
      if (name === 'get_settings') return { customActions: [] };
      if (name === 'tts_state') return { phase: 'idle', message: '', progress: 0, voice: '' };
      if (name === 'menu_request') return answerRequest();
      if (name === 'process_ai_action') return new Promise((resolve, reject) => running.push({ resolve, reject }));
      return null;
    },
  };
  const container = document.body.appendChild(document.createElement('div'));
  root = createRoot(container);
  await act(async () => root.render(React.createElement(Menu)));
  await settle();
});
afterEach(async () => {
  await act(async () => root.unmount());
  document.body.replaceChildren();
});
after(() => { dom.window.close(); rmSync(directory, { recursive: true, force: true }); });

test('the end of a cancelled request leaves the next one on screen, and Escape cancels that too', async () => {
  await press('1');
  await press('Escape');
  await trigger();
  await press('1');
  assert.equal(running.length, 2);
  await act(async () => running[0].reject(new Error('Request cancelled.')));
  await settle();
  assert.match(text(), /Proofread…/, 'the second request is still loading');
  assert.doesNotMatch(text(), /Request cancelled/);

  const cancels = count('cancel_ai');
  const dismissals = count('menu_dismissed');
  await press('Escape');
  assert.ok(count('cancel_ai') > cancels);
  assert.equal(count('menu_dismissed'), dismissals + 1);
});

test('text that was not selected is never called selected', async () => {
  assert.match(text(), /Selected text · 8 chars/);
  selection = { kind: 'text', text: 'copied before', from_clipboard: true };
  await trigger();
  assert.match(text(), /From clipboard · 13 chars · nothing selected/);
  assert.doesNotMatch(text(), /Selected text/);
});

test('a trigger while a request is loading cancels it', async () => {
  await press('1');
  await trigger();
  assert.match(text(), /Fix spelling/);
  assert.ok(names().indexOf('cancel_ai') > names().indexOf('process_ai_action'));
  await act(async () => running[0].reject(new Error('Request cancelled.')));
  await settle();
  assert.doesNotMatch(text(), /Request cancelled/);
});

test('a result that comes after its request was dismissed is not shown', async () => {
  await press('1');
  await press('Escape');
  await trigger();
  await act(async () => running[0].resolve({ output: 'too tardy', pasted: false, manual: true, shown: false }));
  await settle();
  assert.doesNotMatch(text(), /too tardy/);
  assert.match(text(), /Fix spelling/);
});

test('closing the menu always cancels, before the clipboard is restored', async () => {
  for (const close of [() => press('Escape'), hide]) {
    await trigger();
    calls.length = 0;
    await close();
    assert.ok(names().indexOf('cancel_ai') >= 0);
    assert.ok(names().indexOf('cancel_ai') < names().indexOf('menu_dismissed'));
  }
});

test('Escape before the request started keeps it from starting', async () => {
  let answer;
  answerRequest = () => new Promise((resolve) => { answer = resolve; });
  await press('1');
  await press('Escape');
  await act(async () => answer(7));
  await settle();
  assert.equal(count('process_ai_action'), 0);
});

test('Escape on a result goes back to the menu without closing it', async () => {
  await press('1');
  assert.equal(calls.find(({ name }) => name === 'process_ai_action').args.request, 7);
  await act(async () => running[0].resolve({ output: 'the text', pasted: false, manual: true, shown: true }));
  await settle();
  assert.match(text(), /the text/);
  await press('Escape');
  assert.match(text(), /Fix spelling/);
  assert.equal(count('menu_dismissed'), 0);
});
