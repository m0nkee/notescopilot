// Only renderer focus and input delivery are simulated. WKWebView implements actual DOM edit and undo.
(() => {
  const trace = [];
  const requests = [];
  let hovered;
  let pageFocus = true;
  let connected;
  let lease;
  let reverted = false;
  const keyListeners = [];
  const pointerListeners = [];
  const originalWindowAdd = window.addEventListener.bind(window);
  const originalWindowRemove = window.removeEventListener.bind(window);
  function track(list, handler, signal) {
    if (list.includes(handler)) return;
    list.push(handler);
    signal?.addEventListener('abort', () => {
      const index = list.indexOf(handler);
      if (index >= 0) list.splice(index, 1);
    }, {once: true});
  }
  window.addEventListener = (type, handler, options) => {
    if (type === 'keydown') track(keyListeners, handler, options?.signal);
    originalWindowAdd(type, handler, options);
  };
  window.removeEventListener = (type, handler, options) => {
    if (type === 'keydown' && keyListeners.includes(handler)) keyListeners.splice(keyListeners.indexOf(handler), 1);
    originalWindowRemove(type, handler, options);
  };
  const originalDocumentAdd = document.addEventListener.bind(document);
  document.addEventListener = (type, handler, options) => {
    if (type === 'pointermove') track(pointerListeners, handler, options?.signal);
    originalDocumentAdd(type, handler, options);
  };
  const matches = Element.prototype.matches;
  Element.prototype.matches = function (selector) {
    return selector === ':hover' ? this === hovered : matches.call(this, selector);
  };
  document.hasFocus = () => pageFocus;
  Object.defineProperty(document, "visibilityState", {value: "visible"});
  window.requestAnimationFrame = (handler) => setTimeout(handler, 17);
  window.cancelAnimationFrame = clearTimeout;
  globalThis.browser = {
    runtime: {id: 'webkit-fixture', onConnect: {addListener(callback) { connected = callback; }}},
  };
  function key(name, chord = false) {
    const event = {key: name, code: chord ? 'Key' + name : name, ctrlKey: chord, shiftKey: chord, isTrusted: true,
      defaultPrevented: false, preventDefault() { this.defaultPrevented = true; }};
    for (const handler of keyListeners.slice()) handler(event);
    for (const handler of keyListeners.slice(1)) handler(event);
    return event;
  }
  function hover(element, x) {
    hovered = element;
    for (const handler of pointerListeners) {
      handler({target: element, pointerType: 'mouse', isTrusted: true, screenX: x, screenY: 60, movementX: 2, movementY: 0});
    }
  }
  const element = (id) => document.getElementById(id);
  const timeout = (ms) => new Promise((done) => setTimeout(done, ms));
  const marker = () => document.querySelector('.notescopilot-chrome-suggestion');
  const limited = async (check, millis = 6400) => {
    const end = Date.now() + millis;
    while (Date.now() < end) {
      if (check()) return;
      await timeout(35);
    }
    throw Error('expected marker or event was absent');
  };
  function position(target, start, end = start) {
    target.focus();
    target.setSelectionRange(start, end);
  }
  function grant(nonce = globalThis.notesCopilotFieldListener.nonce) {
    const messageHandlers = new Set();
    const disconnect = () => (port.closed = true, port.onDisconnect.callback?.());
    const port = {
      name: 'notes-copilot-field', sender: {id: 'webkit-fixture'}, disconnect,
      onDisconnect: {addListener(callback) { this.callback = callback; }},
      onMessage: {addListener: (handler) => messageHandlers.add(handler), removeListener: (handler) => messageHandlers.delete(handler)},
      postMessage: async (message) => {
        let request;
        switch (message.type) {
          case 'ownership-hold': lease = message.id; request = {kind: 'hold', id: lease}; break;
          case 'ownership-yield': request = {kind: 'yield', id: message.id}; lease = undefined; break;
          case 'ownership-revoke': request = {kind: 'revoke', id: message.id}; lease = undefined; break;
          default:
            if (!message.text || !lease) return;
            request = {kind: 'check', id: message.id, lease, text: message.text, live: message.live};
        }
        requests.push(request);
        let result;
        if (request.kind === 'check' && globalThis.fixtureFixedProofread) {
          const start = request.text.indexOf('留成');
          result = start < 0 ? {} : {edit: {start, end: start + 2, original: '留成', replacement: '流程'}};
        } else {
          result = await window.webkit.messageHandlers.fixtureNative.postMessage(request);
        }
        if (request.kind === 'check') {
          const until = Date.now() + 75000;
          while (result.pending && !port.closed && lease === request.lease && Date.now() < until) {
            await timeout(250);
            result = await window.webkit.messageHandlers.fixtureNative.postMessage({
              kind: 'poll', lease: request.lease, id: request.id,
            });
          }
        }
        if (port.closed) return;
        if (request.kind === 'hold') tell({type: 'ownership-held', id: request.id, granted: result.granted});
        if (request.kind === 'check') tell({id: request.id, edit: result.edit});
      },
    };
    function tell(message) { for (const callback of [...messageHandlers]) callback(message); }
    connected(port);
    tell({type: 'enable', nonce, url: location.href, tabActive: true});
    return {port, tell};
  }
  document.addEventListener('input', (event) => {
    trace.push({type: event.inputType, trusted: event.isTrusted, field: event.target.id});
    if (reverted && event.inputType === 'insertText') queueMicrotask(() => {
      event.target.value = event.target.defaultValue;
    });
  });
  if (globalThis.fixtureWriting) {
    const hook = () => {
      let callback;
      return {addListener: (listen) => { callback = listen; }, fire: (...args) => callback?.(...args)};
    };
    const active = {tab: 17, window: 8};
    const traceMessages = [];
    const toolbar = {onClicked: hook()};
    const tabs = {onActivated: hook(), onRemoved: hook(), onUpdated: hook(), onDetached: hook(),
      get: async (id) => ({active: active.tab === id, windowId: 8}),
      connect() {
        const forContent = new Set();
        const forWorker = hook();
        const lost = hook();
        const ended = hook();
        let dead = false;
        const disconnect = () => {
          if (!dead) { dead = true; ended.fire(); lost.fire(); }
        };
        connected({
          name: 'notes-copilot-field', sender: {id: 'webkit-fixture'}, disconnect,
          onDisconnect: lost,
          onMessage: {addListener: (fn) => forContent.add(fn), removeListener: (fn) => forContent.delete(fn)},
          postMessage(message) {
            if (dead) return;
            if (message.type === 'desktop-handoff') pageFocus = false;
            void forWorker.fire(message);
            if (message.type === 'desktop-handoff') window.dispatchEvent(new Event('blur'));
          },
        });
        return {onMessage: forWorker, onDisconnect: ended, disconnect, postMessage(message) {
          if (!dead) for (const fn of [...forContent]) fn(message);
        }};
      },
    };
    const windows = {onFocusChanged: hook(), get: async (id) => ({id, focused: pageFocus && active.window === id})};
    const permissions = {onRemoved: hook()};
    Object.assign(browser, {action: toolbar, tabs, windows, permissions, scripting: {executeScript: async () => [{
      result: {url: location.href, nonce: globalThis.notesCopilotFieldListener.nonce},
    }]}});
    browser.runtime.sendNativeMessage = async (_, request) => {
      traceMessages.push({kind: request.kind, type: request.command?.type});
      const result = await window.webkit.messageHandlers.fixtureNative.postMessage(request);
      if (result.command?.type === 'desktop-commit' && active.tab === 17 && active.window === 8) {
        pageFocus = true;
        window.dispatchEvent(new Event('focus'));
      }
      return result;
    };
    globalThis.fixture = {key, position, element, trace, traceMessages, timeout, async click() {
      pageFocus = true;
      return toolbar.onClicked.fire({active: true, id: 17, windowId: 8});
    }, focus() {
      pageFocus = true;
      window.dispatchEvent(new Event('focus'));
    }, switchTab(id) {
      active.tab = id;
      tabs.onActivated.fire({tabId: id, windowId: 8});
    }, switchWindow(id) {
      active.window = id;
      windows.onFocusChanged.fire(id);
    }, removePermission() { permissions.onRemoved.fire(); }};
  }
  globalThis.runSafariFieldFixture = async () => {
    const results = [];
    const check = async (name, test) => {
      await window.webkit.messageHandlers.fixtureNative.postMessage({fixtureLog: name});
      try { results.push({name, passed: true, ...await test()}); }
      catch (error) {
        results.push({name, passed: false, error: String(error), trace: [...trace]});
        await window.webkit.messageHandlers.fixtureNative.postMessage({fixtureLog: String(error)});
      }
    };
    const require = (condition, message) => { if (!condition) throw Error(message); };
    const single = element('single');
    const multi = element('multi');
    const original = '审批留成需要重新确认。';
    const corrected = '审批流程需要重新确认。';
    let page;

    await check('without a connected extension there are no reads or edits', async () => {
      position(single, 2);
      key('E', true);
      key('Tab');
      await timeout(200);
      require(!requests.length && !trace.length, 'unexpected work outside authorization');
    });

    await check('wrong document, then explicit page and field authorization', async () => {
      require(grant('00000000-0000-4000-8000-000000000000').port.closed, 'wrong document accepted');
      page = grant();
      require(!page.port.closed, 'current document rejected');
      await timeout(50);
      require(!requests.length, 'page grant read before field grant');
      hover(single, 45);
      key('E', true);
      await limited(marker, 80000);
      require(requests.some((request) => request.text === original), 'real native request did not use exact sentence');
    });

    await check('caret insertion, native WebKit undo, and no repeated suggestion', async () => {
      const before = single.value;
      key('I', true);
      await limited(() => single.value !== before);
      require(single.value === '前。' + corrected + original + '后。', 'inserted at wrong cursor');
      require(trace.at(-1)?.trusted === true, 'WebKit did not emit trusted input');
      require(!marker(), 'applied marker still visible');
      require(document.execCommand('undo'), 'WebKit undo command failed');
      require(single.value === before, 'one undo did not restore the field');
      return {events: trace.slice(), restored: single.value};
    });

    await check('selected-end append and exact replacement in textarea', async () => {
      position(multi, 3, 3 + original.length);
      hover(multi, 55);
      key('E', true);
      await limited(marker);
      const before = multi.value;
      key('I', true);
      await limited(() => multi.value !== before);
      require(multi.value === '前。\n' + original + corrected + '\n后。', 'append did not use selected end');
      require(document.execCommand('undo') && multi.value === before, 'append could not undo');
      position(multi, 3, 3 + original.length);
      await limited(marker);
      key('R', true);
      await limited(() => multi.value !== before);
      require(multi.value === '前。\n' + corrected + '\n后。', 'replacement affected other text');
      require(document.execCommand('undo') && multi.value === before, 'replacement could not undo');
    });

    await check('stationary pointer after layout change cannot apply Tab', async () => {
      position(single, 2);
      hover(single, 67);
      key('E', true);
      await limited(marker);
      const before = single.value;
      single.style.marginTop = '120px';
      const displaced = key('Tab');
      await timeout(160);
      require(single.value === before && !displaced.defaultPrevented, 'stationary pointer took ownership');
      hover(single, 80);
      await limited(marker);
      const deliberate = key('Tab');
      await limited(() => single.value !== before);
      require(deliberate.defaultPrevented && single.value.includes(corrected), 'deliberate hover did not apply Tab');
      require(document.execCommand('undo') && single.value === before, 'Tab edit did not undo');
    });

    await check('focus, changed version, composition and authorization revocation clear edits', async () => {
      position(single, 2);
      hover(single, 95);
      await limited(marker);
      const previous = single.value;
      position(multi, 3);
      key('I', true);
      require(single.value === previous, 'focus switch did not fence write');
      position(single, 2);
      hover(single, 100);
      await limited(marker);
      single.value = '页面改变。';
      key('I', true);
      require(single.value === '页面改变。', 'changed value was overwritten');
      single.value = previous;
      position(single, 3);
      await limited(marker);
      window.dispatchEvent(new CompositionEvent('compositionstart'));
      key('I', true);
      require(single.value === previous && !marker(), 'composition did not fence write');
      window.dispatchEvent(new CompositionEvent('compositionend'));
      await limited(marker);
      key('E', true);
      key('I', true);
      require(single.value === previous && !marker(), 'revoked grant was reused');
    });

    await check('password, sensitive form, read-only, and site opt-out never activate', async () => {
      const count = requests.length;
      for (const id of ['secret', 'account', 'locked', 'excluded']) {
        position(element(id), 0);
        key('E', true);
        key('I', true);
      }
      await timeout(200);
      require(requests.length === count, 'protected field crossed the native boundary');
    });

    await check('microtask page rollback, then document invalidation', async () => {
      position(single, 2);
      hover(single, 113);
      key('E', true);
      await limited(marker);
      reverted = true;
      const before = single.value;
      const attempt = key('Tab');
      await timeout(210);
      require(single.value === before && !attempt.defaultPrevented, 'microtask rollback consumed Tab');
      require(!marker(), 'rollback preserved a stale suggestion');
      window.dispatchEvent(new PageTransitionEvent('pagehide'));
      require(page.port.closed && !globalThis.notesCopilotFieldListener.active, 'document authorization survived pagehide');
    });

    return results;
  };
})();
