import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createContext, runInContext} from 'node:vm';
import {test} from 'node:test';
import {setTimeout as delay} from 'node:timers/promises';

const fieldScript = await readFile(new URL('../../tools/chrome-field/extension/field.js', import.meta.url), 'utf8');

function mountField({safari = false} = {}) {
  const listeners = new Map();
  function add(target, type, fn, opts) {
    let byType = listeners.get(target);
    if (!byType) { byType = new Map(); listeners.set(target, byType); }
    let list = byType.get(type);
    if (!list) { list = []; byType.set(type, list); }
    const entry = {fn, capture: !!(opts === true || opts?.capture)};
    list.push(entry);
    opts?.signal?.addEventListener?.('abort', () => remove(target, type, fn));
  }
  function remove(target, type, fn) {
    const list = listeners.get(target)?.get(type);
    if (!list) return;
    const idx = list.findIndex((e) => e.fn === fn);
    if (idx >= 0) list.splice(idx, 1);
  }
  function dispatch(target, type, eventObj = {}) {
    let defaultPrevented = false;
    const ev = {
      type,
      target: eventObj.target ?? target,
      isTrusted: true,
      get defaultPrevented() { return defaultPrevented; },
      preventDefault() { defaultPrevented = true; },
      ...eventObj,
    };
    const path = target === win ? [win] : target === doc ? [win, doc] : [win, doc, target];
    for (const node of path) {
      for (const entry of [...(listeners.get(node)?.get(type) ?? [])]) {
        if (entry.capture) entry.fn(ev);
      }
    }
    for (const node of [...path].reverse()) {
      for (const entry of [...(listeners.get(node)?.get(type) ?? [])]) {
        if (!entry.capture) entry.fn(ev);
      }
    }
    return ev;
  }

  let doc;
  class MockElement {
    constructor(tag) {
      this.tagName = tag;
      this.isConnected = true;
      this.ownerDocument = doc;
      this.style = {};
      this.attrs = new Map();
      this.children = [];
      this.hovered = false;
      this.maxLength = -1;
      this._value = '';
      this.selectionStart = 0;
      this.selectionEnd = 0;
      this.selectionDirection = 'none';
    }
    get value() { return this._value; }
    set value(v) { this._value = String(v); }
    getRootNode() { return doc; }
    matches(sel) {
      if (sel === ':hover') return this.hovered;
      return false;
    }
    closest() { return null; }
    getAttribute(name) { return this.attrs.get(name) ?? null; }
    setAttribute(name, val) { this.attrs.set(name, val); }
    getBoundingClientRect() { return {x: 10, y: 40, left: 10, top: 40, width: 300, height: 60}; }
    checkVisibility() { return true; }
    getClientRects() { return [this.getBoundingClientRect()]; }
    setSelectionRange(start, end, dir = 'none') {
      this.selectionStart = start;
      this.selectionEnd = end;
      this.selectionDirection = dir;
    }
    dispatchEvent(ev) {
      const result = dispatch(this, ev.type, ev);
      return !result.defaultPrevented;
    }
    attachShadow() {
      const root = {children: [], append: (...nodes) => root.children.push(...nodes)};
      this.shadowRoot = root;
      return root;
    }
    append(...nodes) {
      for (const n of nodes) {
        n.isConnected = true;
        n.parentElement = this;
        this.children.push(n);
      }
    }
    remove() {
      this.isConnected = false;
      const idx = this.parentElement?.children.indexOf(this) ?? -1;
      if (idx >= 0) this.parentElement.children.splice(idx, 1);
    }
    contains(node) { return node === this || this.children.includes(node); }
    addEventListener(type, fn, opts) { add(this, type, fn, opts); }
    removeEventListener(type, fn) { remove(this, type, fn); }
  }
  class HTMLTextAreaElement extends MockElement { constructor() { super('TEXTAREA'); } }
  class HTMLInputElement extends MockElement { constructor() { super('INPUT'); this.type = 'text'; } }
  class InputEvent {
    constructor(type, init = {}) {
      this.type = type;
      this.isTrusted = false;
      this.inputType = init.inputType ?? '';
      this.data = init.data ?? null;
      this.bubbles = !!init.bubbles;
      this.cancelable = !!init.cancelable;
    }
  }
  class MutationObserver {
    constructor() {}
    observe() {}
    disconnect() {}
  }

  let hasFocus = true;
  let visibilityState = 'visible';
  const posted = [];
  let execCalls = 0;
  const docElement = new MockElement('HTML');
  const textarea = new HTMLTextAreaElement();
  textarea.attrs.set('id', 'draft');
  textarea.value = '审批留成 API v2 需要确认。';
  textarea.setSelectionRange(textarea.value.length, textarea.value.length);

  doc = {
    documentElement: docElement,
    activeElement: textarea,
    get visibilityState() { return visibilityState; },
    hasFocus: () => hasFocus,
    createElement: (tag) => new MockElement(tag.toUpperCase()),
    querySelectorAll: (sel) => sel === '#draft' ? [textarea] : [],
    queryCommandSupported: (cmd) => cmd === 'insertText',
    queryCommandEnabled: (cmd) => cmd === 'insertText',
    execCommand(cmd, _ui, text) {
      if (cmd !== 'insertText') return false;
      execCalls++;
      const el = doc.activeElement;
      const start = el.selectionStart;
      const end = el.selectionEnd;
      el.value = el.value.slice(0, start) + text + el.value.slice(end);
      const caret = start + text.length;
      el.setSelectionRange(caret, caret);
      dispatch(el, 'input', {target: el, isTrusted: true, inputType: 'insertText', data: text});
      return true;
    },
    addEventListener(type, fn, opts) { add(doc, type, fn, opts); },
    removeEventListener(type, fn) { remove(doc, type, fn); },
  };
  textarea.ownerDocument = doc;
  docElement.ownerDocument = doc;

  const win = {
    location: {protocol: 'https:', href: 'https://fixture.invalid/editor'},
    history: {length: 1, state: null},
    navigation: {currentEntry: {id: 'entry-1'}, addEventListener: (t, f, o) => add(win.navigation, t, f, o)},
    devicePixelRatio: 2,
    innerWidth: 1200,
    innerHeight: 800,
    visualViewport: {scale: 1, offsetLeft: 0, offsetTop: 0, addEventListener() {}},
    addEventListener(type, fn, opts) { add(win, type, fn, opts); },
    removeEventListener(type, fn) { remove(win, type, fn); },
  };
  win.top = win;
  win.window = win;

  let connectHandler;
  let portMessageHandler;
  let portDisconnectHandler;
  const runtime = {
    id: 'ext-fixture',
    onConnect: {addListener(fn) { connectHandler = fn; }},
  };

  const sandbox = {
    window: win,
    document: doc,
    location: win.location,
    history: win.history,
    devicePixelRatio: 2,
    innerWidth: 1200,
    innerHeight: 800,
    crypto: globalThis.crypto,
    performance: globalThis.performance,
    AbortController: globalThis.AbortController,
    CSS: {escape: (s) => s},
    HTMLTextAreaElement,
    HTMLInputElement,
    InputEvent,
    MutationObserver,
    setTimeout: globalThis.setTimeout,
    clearTimeout: globalThis.clearTimeout,
    setInterval: globalThis.setInterval,
    clearInterval: globalThis.clearInterval,
    queueMicrotask: globalThis.queueMicrotask,
    requestAnimationFrame: (cb) => { cb(); return 1; },
    cancelAnimationFrame: () => {},
    getComputedStyle: () => ({visibility: 'visible', opacity: '1', contentVisibility: 'visible'}),
    ...(safari ? {notesCopilotSafari: true, browser: {runtime}} : {chrome: {runtime}}),
  };
  sandbox.globalThis = sandbox;
  const result = runInContext(fieldScript, createContext(sandbox));

  const port = {
    name: 'notes-copilot-field',
    sender: {id: runtime.id},
    onMessage: {
      listeners: [],
      addListener(fn) { this.listeners.push(fn); portMessageHandler = fn; },
      removeListener(fn) { this.listeners = this.listeners.filter((f) => f !== fn); },
    },
    onDisconnect: {addListener(fn) { portDisconnectHandler = fn; }},
    postMessage(msg) { posted.push(msg); },
    disconnect() { portDisconnectHandler?.(); },
  };
  connectHandler(port);
  const enableMsg = safari
    ? {type: 'enable', url: result.url, nonce: result.nonce, tabActive: true}
    : {type: 'enable', url: result, tabActive: true};
  for (const fn of [...port.onMessage.listeners]) fn(enableMsg);

  function deliverFromWorker(msg) {
    for (const fn of [...port.onMessage.listeners]) fn(msg);
  }
  function keydown(props) {
    return dispatch(textarea, 'keydown', {
      target: textarea, key: '', code: '', keyCode: 0, repeat: false,
      ctrlKey: false, shiftKey: false, metaKey: false, altKey: false, isComposing: false, ...props,
    });
  }
  function keyup(code) {
    return dispatch(textarea, 'keyup', {target: textarea, code});
  }
  async function enableFieldAndLease() {
    keydown({key: 'E', code: 'KeyE', ctrlKey: true, shiftKey: true});
    const hold = posted.findLast((m) => m.type === 'ownership-hold');
    assert(hold, 'expected ownership-hold');
    deliverFromWorker({type: 'ownership-held', id: hold.id, granted: true});
    await delay(210);
    const req = posted.findLast((m) => m.text && m.live === true);
    assert(req, 'expected proofreading request');
    return req;
  }
  function hoverField() {
    textarea.hovered = true;
    dispatch(textarea, 'pointermove', {
      target: textarea, pointerType: 'mouse', screenX: 25, screenY: 55, movementX: 5, movementY: 5,
    });
  }

  return {
    win, doc, textarea, docElement, posted, dispatch, deliverFromWorker, keydown, keyup,
    enableFieldAndLease, hoverField,
    get execCalls() { return execCalls; },
    setFocus(v) { hasFocus = v; },
    setVisibility(v) { visibilityState = v; },
    hasMarker() { return docElement.children.some((n) => n.className === 'notescopilot-chrome-suggestion'); },
    cleanup() { port.disconnect(); },
  };
}

test('late async result is rejected after paste + undo back to identical text (docVersion guard)', async () => {
  const env = mountField();
  try {
    const req = await env.enableFieldAndLease();
    env.hoverField();
    // User pastes text then undoes back to exact same string before late reply arrives.
    env.dispatch(env.textarea, 'paste', {target: env.textarea});
    env.dispatch(env.textarea, 'beforeinput', {target: env.textarea, inputType: 'insertFromPaste'});
    env.textarea.value = '审批留成 API v2 需要确认。粘贴';
    env.dispatch(env.textarea, 'input', {target: env.textarea, inputType: 'insertFromPaste'});
    env.dispatch(env.textarea, 'beforeinput', {target: env.textarea, inputType: 'historyUndo'});
    env.textarea.value = '审批留成 API v2 需要确认。';
    env.dispatch(env.textarea, 'input', {target: env.textarea, inputType: 'historyUndo'});
    // Deliver stale result from BEFORE paste+undo.
    env.deliverFromWorker({id: req.id, edit: {start: 2, end: 4, original: '留成', replacement: '流程'}});
    assert.equal(env.hasMarker(), false);
    const tabEv = env.keydown({key: 'Tab', code: 'Tab', keyCode: 9});
    assert.equal(tabEv.defaultPrevented, false);
    assert.equal(env.execCalls, 0);
  } finally {
    env.cleanup();
  }
});

test('Simplified Pinyin composition, candidate cancel, mixed Chinese/English, and Safari same-turn Tab guard', async () => {
  const env = mountField({safari: true});
  try {
    const req = await env.enableFieldAndLease();
    env.hoverField();
    env.deliverFromWorker({id: req.id, edit: {start: 2, end: 4, original: '留成', replacement: '流程'}});
    assert.equal(env.hasMarker(), true);

    // Begin Simplified Pinyin composition -> immediately invalidates prior suggestion.
    env.dispatch(env.win, 'compositionstart', {target: env.textarea});
    env.dispatch(env.win, 'compositionupdate', {target: env.textarea, data: 'shenpi'});
    env.dispatch(env.textarea, 'beforeinput', {target: env.textarea, isComposing: true, inputType: 'insertCompositionText'});
    env.dispatch(env.textarea, 'input', {target: env.textarea, isComposing: true, inputType: 'insertCompositionText'});
    assert.equal(env.hasMarker(), false);

    // Tab during composition must NOT be intercepted.
    const composingTab = env.keydown({key: 'Tab', code: 'Tab', keyCode: 9, isComposing: true});
    assert.equal(composingTab.defaultPrevented, false);
    // Process keyCode 229 must NOT be intercepted.
    const imeKey = env.keydown({key: 'Process', code: 'Space', keyCode: 229});
    assert.equal(imeKey.defaultPrevented, false);

    // Cancel composition (compositionend reverting to baseline) + same-turn Tab (Safari quirk) must NOT trigger replacement.
    env.dispatch(env.win, 'compositionend', {target: env.textarea, data: ''});
    const sameTurnTab = env.keydown({key: 'Tab', code: 'Tab', keyCode: 9, isComposing: false});
    assert.equal(sameTurnTab.defaultPrevented, false);
    assert.equal(env.execCalls, 0);

    // After composition settles, fresh analysis on mixed Chinese/English succeeds and preserves "API v2".
    await delay(210);
    const freshReq = env.posted.findLast((m) => m.text && m.live === true && m.id !== req.id);
    assert(freshReq, 'expected fresh request after composition settled');
    assert.equal(freshReq.text, '审批留成 API v2 需要确认。');
    env.deliverFromWorker({id: freshReq.id, edit: {start: 2, end: 4, original: '留成', replacement: '流程'}});
    assert.equal(env.hasMarker(), true);

    // Held 1st Tab applies once and suppresses autorepeat; 2nd independent Tab passes natively!
    const firstTab = env.keydown({key: 'Tab', code: 'Tab', keyCode: 9, repeat: false});
    await Promise.resolve();
    assert.equal(firstTab.defaultPrevented, true);
    assert.equal(env.textarea.value, '审批流程 API v2 需要确认。');
    assert.equal(env.execCalls, 1);

    const repeatTab = env.keydown({key: 'Tab', code: 'Tab', keyCode: 9, repeat: true});
    assert.equal(repeatTab.defaultPrevented, true, 'autorepeat of consumed 1st Tab must not leak native Tab');
    assert.equal(env.execCalls, 1);

    env.keyup('Tab');
    const secondTab = env.keydown({key: 'Tab', code: 'Tab', keyCode: 9, repeat: false});
    assert.equal(secondTab.defaultPrevented, false, '2nd independent Tab must pass natively to the browser');
    assert.equal(env.execCalls, 1);
  } finally {
    env.cleanup();
  }
});

test('input method switch (CapsLock / Ctrl+Space) and delete/undo keys invalidate active suggestion', async () => {
  const env = mountField();
  try {
    const req = await env.enableFieldAndLease();
    env.hoverField();
    env.deliverFromWorker({id: req.id, edit: {start: 2, end: 4, original: '留成', replacement: '流程'}});
    assert.equal(env.hasMarker(), true);

    // CapsLock (macOS IME toggle) invalidates active suggestion.
    env.keydown({key: 'CapsLock', code: 'CapsLock', keyCode: 20});
    assert.equal(env.hasMarker(), false);
    const tabAfterSwitch = env.keydown({key: 'Tab', code: 'Tab', keyCode: 9});
    assert.equal(tabAfterSwitch.defaultPrevented, false);
    assert.equal(env.execCalls, 0);

    // Re-analyze and verify Ctrl+Space (macOS IME switch) also invalidates.
    env.textarea.setSelectionRange(0, 0);
    env.dispatch(env.doc, 'selectionchange');
    await delay(210);
    const req2 = env.posted.findLast((m) => m.text && m.live === true && m.id !== req.id);
    assert(req2);
    env.deliverFromWorker({id: req2.id, edit: {start: 2, end: 4, original: '留成', replacement: '流程'}});
    assert.equal(env.hasMarker(), true);
    env.keydown({key: ' ', code: 'Space', keyCode: 32, ctrlKey: true});
    assert.equal(env.hasMarker(), false);
    assert.equal(env.execCalls, 0);
  } finally {
    env.cleanup();
  }
});
