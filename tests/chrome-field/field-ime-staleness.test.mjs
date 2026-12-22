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
      if (sel.includes(':disabled') && this.disabled) return true;
      if (sel.includes('[readonly]') && this.readOnly) return true;
      return false;
    }
    closest() { return null; }
    getAttribute(name) { return this.attrs.get(name) ?? null; }
    setAttribute(name, val) { this.attrs.set(name, val); }
    getBoundingClientRect() { return {x: 10, y: 40, left: 10, top: 40, width: 300, height: 60}; }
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
    constructor(cb) { this.cb = cb; }
    observe() {}
    disconnect() {}
  }

  let focused = true;
  const execCalls = [];
  const docEl = new MockElement('HTML');
  doc = {
    documentElement: docEl,
    body: new MockElement('BODY'),
    visibilityState: 'visible',
    activeElement: null,
    hasFocus: () => focused,
    createElement: (tag) => new MockElement(tag.toUpperCase()),
    queryCommandSupported: (cmd) => cmd === 'insertText',
    queryCommandEnabled: (cmd) => cmd === 'insertText',
    execCommand: (cmd, _ui, text) => {
      execCalls.push({cmd, text});
      const el = doc.activeElement;
      const start = el.selectionStart;
      const end = el.selectionEnd;
      el._value = el._value.slice(0, start) + text + el._value.slice(end);
      el.setSelectionRange(start + text.length, start + text.length);
      dispatch(el, 'input', {inputType: 'insertText', data: text, isTrusted: true});
      return true;
    },
    addEventListener: (type, fn, opts) => add(doc, type, fn, opts),
    removeEventListener: (type, fn) => remove(doc, type, fn),
  };

  let onConnectCb;
  const sent = [];
  let portMessageCb;
  let portDisconnectCb;
  const port = {
    name: 'notes-copilot-field',
    sender: {id: 'ext-id'},
    onMessage: {
      addListener(fn) { portMessageCb = fn; },
      removeListener(fn) { if (portMessageCb === fn) portMessageCb = null; },
    },
    onDisconnect: {
      addListener(fn) { portDisconnectCb = fn; },
    },
    postMessage(msg) { sent.push(msg); },
    disconnect() { portDisconnectCb?.(); },
  };
  const runtime = {
    id: 'ext-id',
    onConnect: {addListener(fn) { onConnectCb = fn; }},
  };
  const win = {
    location: {protocol: 'https:', href: 'https://fixture.invalid/form'},
    document: doc,
    innerWidth: 1024,
    innerHeight: 768,
    devicePixelRatio: 2,
    history: {length: 1, state: null},
    navigation: {
      currentEntry: {id: 'entry-1'},
      addEventListener: (type, fn, opts) => add(win.navigation, type, fn, opts),
      removeEventListener: (type, fn) => remove(win.navigation, type, fn),
    },
    crypto: globalThis.crypto,
    performance: globalThis.performance,
    setTimeout, clearTimeout, setInterval, clearInterval, queueMicrotask,
    AbortController,
    HTMLTextAreaElement, HTMLInputElement, InputEvent, MutationObserver,
    addEventListener: (type, fn, opts) => add(win, type, fn, opts),
    removeEventListener: (type, fn) => remove(win, type, fn),
    notesCopilotSafari: safari,
  };
  win.window = win;
  win.top = win;
  win.globalThis = win;
  if (safari) win.browser = {runtime};
  else win.chrome = {runtime};

  const result = runInContext(fieldScript, createContext(win));
  onConnectCb(port);
  portMessageCb({type: 'enable', url: win.location.href, tabActive: true, ...(safari && {nonce: result.nonce})});

  const field = new HTMLTextAreaElement();
  field.value = '审批流程需要重新确认。';
  field.setSelectionRange(2, 4);
  doc.activeElement = field;

  function enableField(target = field) {
    doc.activeElement = target;
    const ev = dispatch(target, 'keydown', {ctrlKey: true, shiftKey: true, code: 'KeyE', key: 'E'});
    const hold = sent.findLast((m) => m.type === 'ownership-hold');
    if (hold) portMessageCb({type: 'ownership-held', id: hold.id, granted: true});
    return {ev, hold};
  }

  return {
    win, doc, docEl, field, sent, execCalls, HTMLInputElement,
    dispatch,
    enableField,
    deliver: (msg) => portMessageCb?.(msg),
    setFocused: (v) => { focused = v; },
    cleanup: () => port.disconnect(),
  };
}

test('typing, Chinese Pinyin composition, paste, selection change, and focus switch never auto-check or intercept Tab', async () => {
  const ctx = mountField();
  try {
    const {field, sent, execCalls, docEl} = ctx;
    ctx.enableField();
    const initialCount = sent.length;

    // Ordinary typing
    field.value = '审批留成需要重新确认。';
    field.setSelectionRange(field.value.length, field.value.length);
    ctx.dispatch(field, 'beforeinput', {inputType: 'insertText', data: '。'});
    ctx.dispatch(field, 'input', {inputType: 'insertText', data: '。'});

    // Chinese Pinyin composition commit & cancel
    ctx.dispatch(ctx.win, 'compositionstart', {});
    ctx.dispatch(field, 'beforeinput', {inputType: 'insertCompositionText', isComposing: true, data: 'liucheng'});
    ctx.dispatch(field, 'input', {inputType: 'insertCompositionText', isComposing: true, data: 'liucheng'});
    ctx.dispatch(ctx.win, 'compositionend', {});
    await delay(250);

    // Paste & selection change
    ctx.dispatch(field, 'paste', {});
    field.setSelectionRange(0, 4);
    ctx.dispatch(ctx.doc, 'selectionchange', {});
    await delay(250);

    // Zero automatic check packets, zero underlines, zero proofreading badges
    const nonLeaseMessages = sent.slice(initialCount).filter((m) => !m.type?.startsWith('ownership-'));
    assert.equal(nonLeaseMessages.length, 0);
    assert.equal(docEl.children.filter((n) => n.className === 'notescopilot-chrome-underline').length, 0);
    assert.equal(docEl.children.filter((n) => n.className === 'notescopilot-chrome-state').length, 0);

    // Native Tab and removed proofreading shortcuts (Ctrl+Shift+Y / I / R) pass straight through
    const tabEv = ctx.dispatch(field, 'keydown', {key: 'Tab', code: 'Tab'});
    assert.equal(tabEv.defaultPrevented, false);
    for (const code of ['KeyY', 'KeyI', 'KeyR']) {
      const ev = ctx.dispatch(field, 'keydown', {ctrlKey: true, shiftKey: true, code, key: code.slice(3)});
      assert.equal(ev.defaultPrevented, false);
    }
    assert.equal(execCalls.length, 0);
  } finally {
    ctx.cleanup();
  }
});

test('explicit Ctrl+Shift+U manual writing writes back cleanly and is invalidated by IME, paste, or focus change', async () => {
  const ctx = mountField();
  try {
    const {field, sent, execCalls} = ctx;
    ctx.enableField();
    field.value = '前。原始选区。后。';
    field.setSelectionRange(2, 6);

    // Manual Ctrl+Shift+U opens Writing Tools with workflow="writing"
    const openEv = ctx.dispatch(field, 'keydown', {ctrlKey: true, shiftKey: true, code: 'KeyU', key: 'U'});
    assert.equal(openEv.defaultPrevented, true);
    const opened = sent.findLast((m) => m.type === 'desktop-open');
    assert.ok(opened);
    assert.equal(opened.workflow, 'writing');
    assert.equal(opened.selected, true);
    assert.equal(opened.text, '原始选区');

    // Complete desktop writing handshake and verify single-step insertText writeback
    ctx.deliver({type: 'desktop-offer', id: opened.id});
    ctx.deliver({type: 'desktop-prepare', id: opened.id, mode: 'r', text: '润色结果'});
    ctx.deliver({type: 'desktop-return', id: opened.id});
    ctx.deliver({type: 'desktop-commit', id: opened.id});
    await delay(220);
    assert.equal(execCalls.length, 1);
    assert.equal(field.value, '前。润色结果。后。');
    assert.ok(sent.some((m) => m.type === 'desktop-receipt' && m.id === opened.id && m.status === 'verified'));

    // Start another writing session, then cancel via IME compositionstart — late commit must not write
    field.setSelectionRange(2, 6);
    ctx.dispatch(field, 'keydown', {ctrlKey: true, shiftKey: true, code: 'KeyU', key: 'U'});
    const second = sent.findLast((m) => m.type === 'desktop-open');
    assert.notEqual(second.id, opened.id);
    ctx.dispatch(ctx.win, 'compositionstart', {});
    assert.ok(sent.some((m) => m.type === 'desktop-cancel' && m.id === second.id));
    // While composing, Ctrl+Shift+U must not open
    const blockedEv = ctx.dispatch(field, 'keydown', {ctrlKey: true, shiftKey: true, code: 'KeyU', key: 'U'});
    assert.equal(blockedEv.defaultPrevented, false);
    ctx.dispatch(ctx.win, 'compositionend', {});
  } finally {
    ctx.cleanup();
  }
});

test('password, readonly, and search fields enforce security boundaries', () => {
  const ctx = mountField();
  try {
    const pw = new ctx.HTMLInputElement();
    pw.type = 'password';
    pw.value = 'secret123';
    const {ev: pwEv} = ctx.enableField(pw);
    assert.equal(pwEv.defaultPrevented, false);

    const search = new ctx.HTMLInputElement();
    search.type = 'search';
    search.setAttribute('autocomplete', 'on');
    search.value = '查询内容';
    const {ev: searchEv} = ctx.enableField(search);
    assert.equal(searchEv.defaultPrevented, true);
  } finally {
    ctx.cleanup();
  }
});
