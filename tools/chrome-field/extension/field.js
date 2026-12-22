(() => {
  if (window !== window.top || !/^https?:$/.test(location.protocol)) return;
  const safari = globalThis.notesCopilotSafari === true;
  const injected = () => safari ? {url: location.href, nonce: globalThis.notesCopilotFieldListener.nonce} : location.href;
  if (globalThis.notesCopilotFieldListener) return injected();
  const randomID = () => {
    const bytes = crypto.getRandomValues(new Uint8Array(16));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0')).join('');
    return [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16), hex.slice(16, 20), hex.slice(20)].join('-');
  };
  const authorization = {active: false, tabActive: false, ...(safari && {nonce: randomID()})};
  globalThis.notesCopilotFieldListener = authorization;
  const runtime = safari ? browser.runtime : chrome.runtime;
  runtime.onConnect.addListener((port) => {
    const sender = port.sender?.id;
    if (port.name !== 'notes-copilot-field' || sender !== runtime.id && !(safari && !sender)) return;
    function start(message) {
      port.onMessage.removeListener(start);
      if (message?.type === 'enable' && message.url === location.href && !authorization.active &&
          (!safari || message.nonce === authorization.nonce)) {
        enable(port, message.url, message.tabActive);
      } else port.disconnect();
    }
    port.onMessage.addListener(start);
  });

  function enable(port, url, tabActive) {
    const listeners = new AbortController();
    const browserName = safari ? 'Safari' : 'Chrome';
    const entryStamp = () => safari ? [window.navigation?.currentEntry?.id, history.length, history.state] :
      [window.navigation?.currentEntry?.id];
    const sensitive = /pass(?:word|code)?|secret|api[\s_-]*key|credential|auth|login|sign[\s_-]*in|otp|one[\s_-]*time|verification|credit|debit|card[\s_-]*(?:no|num)|payment|bank|cvv|cvc|csc|social[\s_-]*security|ssn|pin[\s_-]*code|e[\s_-]*mail|phone|birth[\s_-]*date|postal|地址|手机号|邮箱|密码|验证码|银行卡|身份证/iu;
    const excludedForm = 'input[type="password" i], input[autocomplete*="one-time-code" i], input[autocomplete*="cc-" i]';
    authorization.active = true;
    authorization.tabActive = tabActive === true;
    let field;
    let version = 0;
    let docVersion = 0;
    let composing = false;
    let justEndedComposition = false;
    let writing = false;
    let trustedEdit = false;
    let lastSelection;
    let desktop;
    let notice;
    let noticeTimer;
    let ownership;
    let previousOwnership;
    let readback;
    const incompatible = new WeakSet();

    function listen(target, event, handler) {
      target.addEventListener(event, handler, {capture: true, signal: listeners.signal});
    }

    function ordinary(element) {
      if (!(element instanceof HTMLTextAreaElement || element instanceof HTMLInputElement && (element.type === 'text' || element.type === 'search')) ||
          !element.isConnected || element.ownerDocument !== document || element.getRootNode() !== document ||
          element.matches(':disabled, [readonly], [hidden], [spellcheck="false" i], [inputmode="numeric" i], [inputmode="decimal" i], [inputmode="tel" i], [inputmode="email" i]') ||
          element.closest('[hidden], [inert], [aria-hidden="true" i], [role="dialog"], [contenteditable="true"]') ||
          element.form?.querySelector(excludedForm)) return false;
      const autocomplete = (element.getAttribute('autocomplete') || element.form?.getAttribute('autocomplete') || '').trim().toLowerCase();
      if (autocomplete && autocomplete !== 'off' && autocomplete !== 'on') return false;
      const hints = ['id', 'name', 'placeholder', 'aria-label'].map((a) => element.getAttribute(a) ?? '');
      for (const label of element.labels ?? []) hints.push(label.textContent);
      return !sensitive.test(hints.join(' '));
    }

    function ineligibleReason(element) {
      if (!element || !element.isConnected || element.ownerDocument !== document || element.getRootNode() !== document) {
        return '当前控件不支持网页字段写作工具';
      }
      if (element instanceof HTMLInputElement && element.type === 'password') {
        return '密码输入框已跳过写作工具';
      }
      if (!(element instanceof HTMLTextAreaElement || element instanceof HTMLInputElement && (element.type === 'text' || element.type === 'search'))) {
        return '当前控件不支持网页字段写作工具';
      }
      if (element.matches(':disabled, [readonly]')) return '只读或禁用输入框无法使用写作工具';
      if (element.matches('[spellcheck="false" i]')) return '该输入框已跳过写作工具';
      if (element.matches('[hidden], [inputmode="numeric" i], [inputmode="decimal" i], [inputmode="tel" i], [inputmode="email" i]') ||
          element.closest('[hidden], [inert], [aria-hidden="true" i], [role="dialog"], [contenteditable="true"]') ||
          element.form?.querySelector(excludedForm)) {
        return '受保护或敏感输入框已跳过写作工具';
      }
      const autocomplete = (element.getAttribute('autocomplete') || element.form?.getAttribute('autocomplete') || '').trim().toLowerCase();
      if (autocomplete && autocomplete !== 'off' && autocomplete !== 'on') {
        return '敏感自动填充字段已跳过写作工具';
      }
      return '敏感信息字段已跳过写作工具';
    }

    function boundField(element) {
      return authorization.active && authorization.tabActive && !composing && location.href === url &&
        document.visibilityState === 'visible' && document.activeElement === element && ordinary(element);
    }

    function canRead(element) {
      return document.hasFocus() && boundField(element);
    }

    function ownsField() {
      return !!ownership && ownership.field === field && performance.now() < ownership.expires;
    }
    Object.defineProperty(authorization, 'fieldOwned', {get: ownsField, configurable: true});

    function endOwnership(type = 'ownership-yield') {
      if (!ownership) {
        if (type === 'ownership-revoke' && previousOwnership && previousOwnership.field === field) {
          port.postMessage({type, id: previousOwnership.id});
          previousOwnership = undefined;
        }
        return;
      }
      const {id, heartbeat, expiry} = ownership;
      previousOwnership = type === 'ownership-revoke' ? undefined : {id, field: ownership.field};
      ownership = undefined;
      clearInterval(heartbeat);
      clearTimeout(expiry);
      port.postMessage({type, id});
    }

    function refreshOwnership() {
      if (!canRead(field) && !(desktop && boundField(field)) || incompatible.has(field)) {
        endOwnership();
        return;
      }
      if (ownership?.field === field) return;
      endOwnership();
      const lease = {id: randomID(), field, expires: 0};
      ownership = lease;
      const request = () => {
        if (ownership !== lease) return;
        if (!canRead(field) && !(desktop && boundField(field)) || incompatible.has(field)) {
          invalidate();
          endOwnership();
          return;
        }
        if (lease.requested !== undefined) return;
        lease.requested = performance.now();
        port.postMessage({type: 'ownership-hold', id: lease.id});
      };
      lease.heartbeat = setInterval(request, 800);
      request();
    }

    function ownershipReply(message) {
      const lease = ownership;
      if (!lease || lease.id !== message.id || lease.requested === undefined) return;
      const expires = lease.requested + 3300;
      lease.requested = undefined;
      clearTimeout(lease.expiry);
      if (!message.granted || expires <= performance.now()) {
        if (safari && !lease.reported && !message.granted) {
          lease.reported = true;
          showNotice('NotesCopilot has not connected to this Safari field. Open the containing app and check authorization.');
        }
        lease.expires = 0;
        invalidate();
        if (safari && ownership === lease) endOwnership();
        return;
      }
      lease.expires = expires;
      lease.expiry = setTimeout(() => {
        if (ownership === lease) {
          invalidate();
          if (safari) endOwnership();
        }
      }, Math.max(0, expires - performance.now()));
    }

    function selection(element) {
      return [element.selectionStart, element.selectionEnd, element.selectionDirection];
    }

    function sameSelection(a, b) {
      return a && b && a.every((value, index) => value === b[index]);
    }

    function matches(source) {
      return !!source && source.field === field && source.version === version && source.docVersion === docVersion &&
        canRead(field) && ownsField() && sameSelection(source.selection, selection(field)) && field.value === source.value;
    }

    function invalidate() {
      version++;
      finishDesktop(browserName + ' field changed');
    }

    function bumpDocVersion() {
      docVersion++;
    }

    function validBoundary(value, offset) {
      return Number.isInteger(offset) && offset >= 0 && offset <= value.length &&
        !/[\uDC00-\uDFFF]/.test(value[offset] ?? '');
    }

    function selectedExcerpt(value, [start, end]) {
      if (value.length > 12000 || !validBoundary(value, start) || !validBoundary(value, end) || end < start) return;
      if (start === end) return {start, text: '', explicit: false};
      const text = value.slice(start, end);
      if (text.length > 0 && text.length <= 640 && text.isWellFormed() && !text.includes('\0')) {
        return {start, text, explicit: true};
      }
    }

    function showNotice(text) {
      notice?.remove();
      clearTimeout(noticeTimer);
      if (!text) return;
      notice = document.createElement('span');
      notice.style.cssText = 'all:initial;position:fixed;right:16px;bottom:16px;z-index:2147483647;pointer-events:none';
      const hint = document.createElement('span');
      hint.style.cssText = 'background:#202124;color:white;border-radius:4px;padding:8px 12px;font:13px system-ui';
      hint.setAttribute('role', 'status');
      hint.textContent = text;
      notice.attachShadow({mode: 'closed'}).append(hint);
      notice.className = 'notescopilot-chrome-status';
      document.documentElement.append(notice);
      noticeTimer = setTimeout(() => notice?.remove(), 5500);
    }

    function finishDesktop(reason, tellWorker = true) {
      if (!desktop) return;
      const {id, timer, sourceMonitor, observer} = desktop;
      desktop = undefined;
      clearTimeout(timer);
      clearInterval(sourceMonitor);
      observer.disconnect();
      if (tellWorker) port.postMessage({type: 'desktop-cancel', id});
      if (reason) showNotice(reason);
    }

    function desktopMatches(source) {
      return source?.field === field && source.version === version && source.docVersion === docVersion &&
        performance.now() < source.expires &&
        ownsField() && boundField(field) && field.value === source.value && sameSelection(source.selection, selection(field)) &&
        sameSelection(source.entry, entryStamp());
    }

    function openWritingTools() {
      if (desktop || readback || !canRead(field)) return false;
      if (!ownsField()) {
        showNotice('The browser is waiting for permission to use this field.');
        return true;
      }
      if (incompatible.has(field)) {
        showNotice('Use normal editing in this field. ' + browserName + ' could not verify the previous NotesCopilot edit.');
        return true;
      }
      const selectedRange = selection(field);
      const value = field.value;
      const excerpt = selectedExcerpt(value, selectedRange);
      if (!excerpt || excerpt.explicit && !excerpt.text.trim()) {
        showNotice('Choose a cursor or a nonblank selection of up to 640 UTF-16 units.');
        return true;
      }
      lastSelection = selectedRange;
      const source = {id: randomID(), field, value, version, docVersion, selection: selectedRange, ...excerpt,
        entry: entryStamp(), expires: performance.now() + 90000};
      const observer = new MutationObserver((changes) => {
        if (desktop !== session) return;
        if (!desktopMatches(source) || changes.some((change) =>
          Array.from(change.removedNodes).some((node) => node.contains(source.field)))) {
          invalidate();
        }
      });
      const session = {id: source.id, source, phase: 'open', observer, away: false,
        timer: setTimeout(() => finishDesktop('NotesCopilot session expired'), 90000),
        sourceMonitor: setInterval(() => { if (!desktopMatches(source)) invalidate(); }, 150)};
      desktop = session;
      observer.observe(document, {subtree: true, childList: true, characterData: true, attributes: true});
      showNotice('Choose a writing action in NotesCopilot.');
      port.postMessage({type: 'desktop-open', id: source.id, text: source.text, selected: source.explicit, workflow: 'writing'});
      return true;
    }

    function desktopMessage(message) {
      const session = desktop;
      if (!session || message.id !== session.id) return;
      if (message.type === 'desktop-closed') { finishDesktop('NotesCopilot session ended', false); return; }
      const {source, id, phase} = session;
      if (!desktopMatches(source)) { invalidate(); return; }
      if (message.type === 'desktop-offer' && phase === 'open' && document.hasFocus()) {
        session.phase = 'working';
        port.postMessage({type: 'desktop-handoff', id});
      } else if (message.type === 'desktop-prepare' && phase === 'working') {
        const replacement = message.text;
        const replace = message.mode === 'r';
        const [from, end] = source.selection;
        const start = replace ? from : end;
        const original = replace ? source.text : '';
        if (!(message.mode === 'i' || replace && source.explicit) ||
            typeof replacement !== 'string' || replacement.length < 1 || replacement.length > 4096 ||
            !replacement.isWellFormed() || /[\u0000\r]/.test(replacement) ||
            field instanceof HTMLInputElement && replacement.includes('\n') ||
            !expectedValue(source, start, end, original, replacement)) { invalidate(); return; }
        session.edit = {start, end, original, replacement};
        session.phase = 'prepared';
        port.postMessage({type: 'desktop-prepared', id});
      } else if (message.type === 'desktop-return' && phase === 'prepared') {
        session.phase = 'returning';
        port.postMessage({type: 'desktop-returning', id});
      } else if (message.type === 'desktop-commit' && phase === 'returning') {
        session.phase = 'commit';
        commitDesktop();
      } else {
        invalidate();
      }
    }

    function commitDesktop() {
      const session = desktop;
      if (session?.phase !== 'commit' || !document.hasFocus()) return;
      const {id, source, edit} = session;
      const current = desktopMatches(source);
      finishDesktop(null, false);
      const receipt = (status) => {
        if (status === 'verified') showNotice('NotesCopilot checked the result after writing. Use ' + browserName + ' Undo to revert.');
        else if (status === 'interrupted') showNotice('The edit reached ' + browserName + '. The field changed before NotesCopilot could finish checking it.');
        else if (status === 'refused') showNotice(browserName + ' could not verify the NotesCopilot write.');
        port.postMessage({type: 'desktop-receipt', id, status});
      };
      if (!current) receipt('refused');
      else if (applyEdit(source, edit, {receipt})) port.postMessage({type: 'desktop-observed', id});
      else receipt('refused');
    }

    function endTypingBatch(element, length) {
      if (length === 0) return;
      const [start, end, direction] = selection(element);
      const other = end === 0 ? length : 0;
      element.setSelectionRange(other, other);
      element.setSelectionRange(start, end, direction);
    }

    function expectedValue(source, start, end, original, replacement) {
      const {value, field: element} = source;
      if (!validBoundary(value, start) || !validBoundary(value, end) || start > end ||
          value.slice(start, end) !== original) return;
      const expected = value.slice(0, start) + replacement + value.slice(end);
      if (expected !== value && (element.maxLength < 0 || expected.length <= element.maxLength)) return expected;
    }

    function finishReadback(status, notify = true) {
      if (!readback) return;
      const settled = readback;
      readback = undefined;
      clearTimeout(settled.timer);
      if (notify) settled.receipt?.(status);
    }

    function watchReadback(element, source, expectedText, caret, {receipt}) {
      const token = {receipt, deadline: performance.now() + 160};
      readback = token;
      function check() {
        if (readback !== token) return;
        if (!canRead(element) || field !== element || !ownsField()) {
          finishReadback('interrupted');
          return;
        }
        if (element.value !== expectedText) {
          incompatible.add(element);
          if (safari) endOwnership('ownership-revoke');
          if (element.value === source.value) element.setSelectionRange(...source.selection);
          showNotice('The page changed the NotesCopilot edit. Automatic writeback is disabled for this field.');
          finishReadback('changed');
          return;
        }
        if (element.selectionStart !== caret || element.selectionEnd !== caret) {
          finishReadback('interrupted');
          return;
        }
        const remaining = token.deadline - performance.now();
        if (remaining <= 0) finishReadback('verified');
        else token.timer = setTimeout(check, Math.min(20, remaining));
      }
      queueMicrotask(() => check());
    }

    function applyEdit(source, {start, end, original, replacement}, readbackOptions) {
      const element = field;
      const {value} = source;
      const expected = expectedValue(source, start, end, original, replacement);
      if (!expected || incompatible.has(element) || !document.queryCommandSupported('insertText') || !document.queryCommandEnabled('insertText')) {
        invalidate();
        return false;
      }

      try {
        // Chrome's execCommand emits input without beforeinput for script calls.
        // Give the page a cancelable advisory event with its untrusted flag intact.
        const advisory = new InputEvent('beforeinput', {bubbles: true, composed: true, cancelable: true,
          inputType: 'insertText', data: replacement});
        if (!element.dispatchEvent(advisory) || !matches(source) ||
            expectedValue(source, start, end, original, replacement) !== expected) return false;

        writing = true;
        trustedEdit = false;
        endTypingBatch(element, value.length);
        if (!matches(source)) return false;
        element.setSelectionRange(start, end);
        if (!canRead(element) || field !== element || source.version !== version || element.value !== value ||
            element.selectionStart !== start || element.selectionEnd !== end ||
            element.value.slice(start, end) !== original) return false;

        const applied = document.execCommand('insertText', false, replacement);
        if (!canRead(element)) {
          if (applied) incompatible.add(element);
          return false;
        }
        const caret = start + replacement.length;
        const verified = applied && trustedEdit && element.value === expected &&
          element.selectionStart === caret && element.selectionEnd === caret;
        if (verified) {
          endTypingBatch(element, expected.length);
          watchReadback(element, source, expected, caret, readbackOptions);
        } else {
          if (element.value === value) element.setSelectionRange(...source.selection);
          if (applied) {
            incompatible.add(element);
            if (safari) endOwnership('ownership-revoke');
            showNotice('The page changed the NotesCopilot edit. Automatic writeback is disabled for this field.');
          }
        }
        return verified;
      } finally {
        bumpDocVersion();
        lastSelection = canRead(element) ? selection(element) : undefined;
        version++;
        writing = false;
      }
    }

    function isCompositionInputType(type) {
      return type === 'insertCompositionText' || type === 'deleteCompositionText';
    }

    function handleKey(event) {
      if (!authorization.active || !event.isTrusted || event.defaultPrevented || event.isComposing ||
          event.keyCode === 229 || event.key === 'Process' || event.key === 'Dead' ||
          composing || justEndedComposition) return;
      const chord = event.ctrlKey && event.shiftKey && !event.metaKey && !event.altKey;
      const target = document.activeElement;
      if (chord && event.code === 'KeyE' && !event.repeat) {
        if (canRead(target)) {
          if (target === field) {
            invalidate();
            endOwnership('ownership-revoke');
            field = undefined;
          } else {
            invalidate();
            endOwnership();
            field = target;
            refreshOwnership();
          }
          showNotice(field
            ? 'NotesCopilot field enabled. Ctrl+Shift+U opens Writing Tools.'
            : (safari ? 'NotesCopilot Safari extension disabled for this field.' : 'NotesCopilot field disabled.'));
        } else if (authorization.active && authorization.tabActive && document.hasFocus() &&
                   location.href === url && document.visibilityState === 'visible' &&
                   target && target !== document.body && target !== document.documentElement) {
          showNotice(ineligibleReason(target));
          return;
        } else {
          return;
        }
      } else if (chord && event.code === 'KeyU' && (desktop || !event.repeat && openWritingTools())) {
        // The focused, explicitly enabled field opened the native Writing Tools panel.
      } else {
        const bareModifier = ['Control', 'Shift', 'Meta', 'Alt'].includes(event.key);
        if (!bareModifier && desktop) invalidate();
        return;
      }
      event.preventDefault();
    }

    listen(window, 'keydown', (event) => {
      if (!event.isTrusted) return;
      finishReadback('interrupted');
      if (event.defaultPrevented) return;
      const afterPage = (observed) => {
        if (observed !== event) return;
        clearTimeout(expiry);
        window.removeEventListener('keydown', afterPage);
        handleKey(event);
      };
      const expiry = setTimeout(() => window.removeEventListener('keydown', afterPage), 0);
      window.addEventListener('keydown', afterPage, {signal: listeners.signal});
    });

    listen(document, 'beforeinput', (event) => {
      if (!event.isTrusted || event.target !== field) return;
      if (writing) return;
      finishReadback('interrupted');
      bumpDocVersion();
      if (event.isComposing || isCompositionInputType(event.inputType)) composing = true;
      invalidate();
    });
    for (const type of ['paste', 'cut', 'drop']) {
      listen(document, type, (event) => {
        if (!event.isTrusted || event.target !== field) return;
        finishReadback('interrupted');
        bumpDocVersion();
        invalidate();
      });
    }
    listen(document, 'input', (event) => {
      if (event.target !== field) return;
      if (writing) {
        trustedEdit ||= event.isTrusted && event.inputType === 'insertText';
        return;
      }
      if (event.isTrusted) finishReadback('interrupted');
      bumpDocVersion();
      if (event.isComposing || isCompositionInputType(event.inputType)) composing = true;
      invalidate();
    });
    listen(document, 'selectionchange', () => {
      if (!writing && boundField(field) && !sameSelection(lastSelection, selection(field))) {
        lastSelection = selection(field);
        bumpDocVersion();
        invalidate();
      }
    });
    listen(document, 'pointerdown', (event) => {
      if (event.isTrusted) { finishReadback('interrupted'); if (desktop) invalidate(); }
    });
    listen(document, 'focusin', (event) => {
      if (event.target === field && !desktop) refreshOwnership();
    });
    listen(document, 'focusout', (event) => {
      finishReadback('interrupted');
      composing = false;
      justEndedComposition = false;
      if (!desktop || event.relatedTarget) {
        bumpDocVersion();
        invalidate();
        endOwnership();
      }
    });
    listen(window, 'blur', (event) => {
      if (event.target !== window) return;
      finishReadback('interrupted');
      composing = false;
      justEndedComposition = false;
      if (!desktop || desktop.phase !== 'working' || desktop.away) {
        bumpDocVersion();
        invalidate();
        endOwnership();
      } else {
        desktop.away = true;
      }
    });
    listen(window, 'focus', (event) => {
      if (event.target !== window) return;
      if (desktop?.phase === 'commit') commitDesktop();
      else if (desktop && !['open', 'returning'].includes(desktop.phase)) { bumpDocVersion(); invalidate(); }
      else if (!desktop && field) refreshOwnership();
    });
    listen(document, 'visibilitychange', () => {
      finishReadback('interrupted');
      bumpDocVersion();
      invalidate();
      refreshOwnership();
    });
    const onNavigation = () => {
      finishReadback('interrupted');
      bumpDocVersion();
      invalidate();
      endOwnership();
      field = undefined;
    };
    if (window.navigation) listen(window.navigation, 'currententrychange', onNavigation);
    if (safari) {
      listen(window, 'popstate', onNavigation);
      listen(window, 'hashchange', onNavigation);
    }
    function stop() {
      finishDesktop(null, false);
      finishReadback('interrupted', false);
      composing = false;
      justEndedComposition = false;
      if (ownership) { clearInterval(ownership.heartbeat); clearTimeout(ownership.expiry); ownership = undefined; }
      showNotice();
      authorization.active = false;
      authorization.tabActive = false;
      field = undefined;
      bumpDocVersion();
      invalidate();
      listeners.abort();
    }
    listen(window, 'pagehide', () => { stop(); port.disconnect(); });
    listen(window, 'compositionstart', () => {
      composing = true;
      justEndedComposition = false;
      bumpDocVersion();
      invalidate();
    });
    listen(window, 'compositionupdate', () => {
      composing = true;
      justEndedComposition = false;
      bumpDocVersion();
      invalidate();
    });
    listen(window, 'compositionend', () => {
      composing = false;
      justEndedComposition = true;
      bumpDocVersion();
      invalidate();
      queueMicrotask(() => {
        justEndedComposition = false;
      });
    });

    port.onMessage.addListener((message) => {
      if (message?.type === 'tab-active') {
        authorization.tabActive = message.tabActive === true;
        bumpDocVersion();
        invalidate();
        refreshOwnership();
        return;
      }
      if (message?.type === 'host-disconnected') {
        showNotice('扩展连接已断开，请检查 NotesCopilot 连接状态后重新启用');
        return;
      }
      if (message?.type === 'ownership-held') { ownershipReply(message); return; }
      if (message?.type?.startsWith('desktop-')) { desktopMessage(message); }
    });
    port.onDisconnect.addListener(() => stop());
  }
  return injected();
})();
