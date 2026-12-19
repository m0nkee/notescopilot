(() => {
  if (window !== window.top || !/^https?:$/.test(location.protocol)) return;
  if (globalThis.notesCopilotFieldListener) return location.href;
  const authorization = {active: false, tabActive: false};
  globalThis.notesCopilotFieldListener = authorization;
  chrome.runtime.onConnect.addListener((port) => {
    if (port.name !== 'notes-copilot-field' || port.sender?.id !== chrome.runtime.id) return;
    function start(message) {
      port.onMessage.removeListener(start);
      if (message?.type === 'enable' && message.url === location.href && !authorization.active) {
        enable(port, message.url, message.tabActive);
      } else port.disconnect();
    }
    port.onMessage.addListener(start);
  });
  function enable(port, url, tabActive) {
    const listeners = new AbortController();
    const sensitive = /pass(?:word|code)?|secret|api[\s_-]*key|credential|auth|login|sign[\s_-]*in|otp|one[\s_-]*time|verification|credit|debit|card[\s_-]*(?:no|num)|payment|bank|cvv|cvc|csc|social[\s_-]*security|ssn|pin[\s_-]*code|e[\s_-]*mail|phone|birth[\s_-]*date|postal|地址|手机号|邮箱|密码|验证码|银行卡|身份证/iu;
    const excludedForm = 'input[type="password" i], input[autocomplete*="one-time-code" i], input[autocomplete*="cc-" i]';
    const terminators = /[。！？!?\r\n]/u;
    authorization.active = true;
    authorization.tabActive = tabActive === true;
    let field;
    let snapshot;
    let ready;
    let deadline;
    let marker;
    let version = 0;
    let composing = false;
    let writing = false;
    let lastSelection;
    let pointer;
    let hovered;
    let desktop;
    let notice;
    let noticeTimer;

    function listen(target, event, handler) {
      target.addEventListener(event, handler, {capture: true, signal: listeners.signal});
    }

    function ordinary(element) {
      if (!(element instanceof HTMLTextAreaElement || element instanceof HTMLInputElement && element.type === 'text') ||
          !element.isConnected || element.ownerDocument !== document || element.getRootNode() !== document ||
          element.matches(':disabled, [readonly], [hidden], [spellcheck="false" i], [inputmode="numeric" i], [inputmode="decimal" i], [inputmode="tel" i], [inputmode="email" i]') ||
          element.closest('[hidden], [inert], [aria-hidden="true" i], [role="dialog"], [contenteditable="true"]') ||
          element.form?.querySelector(excludedForm)) return false;
      const autocomplete = element.getAttribute('autocomplete') || element.form?.getAttribute('autocomplete') || '';
      if (autocomplete && autocomplete.toLowerCase() !== 'off') return false;
      const hints = ['id', 'name', 'placeholder', 'aria-label'].map((a) => element.getAttribute(a) ?? '');
      for (const label of element.labels ?? []) hints.push(label.textContent);
      return !sensitive.test(hints.join(' '));
    }

    function boundField(element) {
      return authorization.active && authorization.tabActive && !composing && location.href === url &&
        document.visibilityState === 'visible' && document.activeElement === element && ordinary(element);
    }

    function canRead(element) {
      return document.hasFocus() && boundField(element);
    }

    function selection(element) {
      return [element.selectionStart, element.selectionEnd, element.selectionDirection];
    }

    function sameSelection(a, b) {
      return a && b && a.every((value, index) => value === b[index]);
    }

    function matches(source) {
      return !!source && source.field === field && source.version === version && canRead(field) &&
        sameSelection(source.selection, selection(field)) && field.value === source.value;
    }

    function hideMarker() {
      marker?.remove();
      marker = undefined;
    }

    function invalidateProofread() {
      version++;
      snapshot = undefined;
      ready = undefined;
      clearTimeout(deadline);
      hideMarker();
    }

    function invalidate() {
      finishDesktop('Chrome field changed');
      invalidateProofread();
    }

    function analyze() {
      invalidate();
      if (!canRead(field)) return;
      lastSelection = selection(field);
      const value = field.value;
      const excerpt = sourceText(value, lastSelection);
      if (!excerpt || /[\u0000\r\n]/.test(excerpt.text) || !/\p{Script=Han}/u.test(excerpt.text)) return;
      const {start, text, explicit} = excerpt;
      const id = requestID();
      const source = {id, field, value, version, selection: lastSelection, start, text, explicit};
      snapshot = source;
      deadline = setTimeout(() => {
        if (matches(source)) port.postMessage({id: source.id, text, live: !explicit});
      }, 180);
    }

    function requestID() {
      const bytes = crypto.getRandomValues(new Uint8Array(16));
      bytes[6] = (bytes[6] & 0x0f) | 0x40;
      bytes[8] = (bytes[8] & 0x3f) | 0x80;
      const hex = Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0')).join('');
      return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
    }

    function validBoundary(value, offset) {
      return Number.isInteger(offset) && offset >= 0 && offset <= value.length &&
        !/[\uDC00-\uDFFF]/.test(value[offset] ?? '');
    }

    function sourceText(value, [start, end]) {
      if (value.length > 12000 || !validBoundary(value, start) || !validBoundary(value, end) || end < start) return;
      const explicit = start !== end;
      if (!explicit) {
        // At a line ending, include the sentence just before the caret.
        if (/[。！？!?]/u.test(value[start - 1] ?? '') && /^(?:[\r\n]|$)/.test(value[start] ?? '')) start--;
        end = start;
        while (start > 0 && !terminators.test(value[start - 1])) start--;
        while (end < value.length && !terminators.test(value[end])) end++;
        if (/[。！？!?]/u.test(value[end] ?? '')) end++;
      }
      const text = value.slice(start, end);
      if (text.length > 0 && text.length <= 640 && text.isWellFormed() && !text.includes('\0')) return {start, text, explicit};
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
      const {id, timer, observer} = desktop;
      desktop = undefined;
      clearTimeout(timer);
      observer.disconnect();
      if (tellWorker) port.postMessage({type: 'desktop-cancel', id});
      if (reason) showNotice(reason);
    }

    function desktopMatches(source) {
      return source?.field === field && source.version === version && Date.now() < source.expires &&
        boundField(field) && field.value === source.value && sameSelection(source.selection, selection(field)) &&
        source.entry === navigation.currentEntry?.id;
    }

    function openDesktop() {
      if (desktop || !canRead(field)) return false;
      const selectedRange = selection(field);
      const value = field.value;
      const excerpt = sourceText(value, selectedRange);
      if (!excerpt) { showNotice('Choose a sentence or select up to 640 characters to open NotesCopilot.'); return true; }
      invalidateProofread();
      lastSelection = selectedRange;
      const source = {id: requestID(), field, value, version, selection: selectedRange, ...excerpt,
        entry: navigation.currentEntry?.id, expires: Date.now() + 90000};
      const observer = new MutationObserver((changes) => {
        if (desktop !== session) return;
        if (!desktopMatches(source) || changes.some((change) =>
          Array.from(change.removedNodes).some((node) => node.contains(source.field)))) {
          invalidate();
        }
      });
      const session = {id: source.id, source, phase: 'open', observer, away: false,
        timer: setTimeout(() => finishDesktop('NotesCopilot session expired'), 90000)};
      desktop = session;
      observer.observe(document, {subtree: true, childList: true, characterData: true, attributes: true});
      showNotice('Review the result in NotesCopilot. I inserts, A appends, R replaces.');
      port.postMessage({type: 'desktop-open', id: source.id, text: source.text, selected: source.explicit});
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
      const verified = current && applyEdit(source, edit, true);
      showNotice(verified ? 'NotesCopilot wrote the result. Use Chrome Undo to revert.' : 'Chrome could not verify the NotesCopilot write.');
      port.postMessage({type: 'desktop-receipt', id, status: verified ? 'verified' : 'refused'});
    }

    function editIsValid(edit, text) {
      return Number.isInteger(edit?.start) && Number.isInteger(edit.end) && edit.start >= 0 &&
        edit.end <= text.length && edit.start < edit.end && text.slice(edit.start, edit.end) === edit.original &&
        typeof edit.replacement === 'string' && edit.replacement.length > 0 && edit.replacement.length <= 24 &&
        edit.replacement !== edit.original && !/[\u0000\r\n]/.test(edit.replacement);
    }

    function updateMarker() {
      if (desktop || !matches(ready?.source) || hovered !== field || !field.matches(':hover')) { hideMarker(); return; }
      if (!marker) {
        const rect = field.getBoundingClientRect();
        marker = document.createElement('span');
        marker.className = 'notescopilot-chrome-suggestion';
        marker.style.cssText = `all:initial;position:fixed;left:${Math.max(0, rect.left)}px;top:${Math.max(0, rect.top - 28)}px;z-index:2147483647;pointer-events:none`;
        const hint = document.createElement('span');
        hint.style.cssText = 'background:#202124;color:white;border-radius:4px;padding:4px 8px;font:13px system-ui';
        hint.setAttribute('role', 'status');
        const keys = ready.source.explicit ? 'Ctrl+Shift+I / R' : 'Tab / Ctrl+Shift+I';
        hint.textContent = `${ready.edit.original} → ${ready.edit.replacement} · ${keys}`;
        marker.attachShadow({mode: 'closed'}).append(hint);
        document.documentElement.append(marker);
      }
    }

    function endTypingBatch(element, length) {
      if (length === 0) return;
      const [start, end, direction] = selection(element);
      const other = end === 0 ? length : 0;
      element.setSelectionRange(other, other);
      element.setSelectionRange(start, end, direction);
    }

    function apply(mode) {
      const candidate = ready;
      if (!matches(candidate?.source)) {
        lastSelection = canRead(field) ? selection(field) : undefined;
        invalidate();
        return false;
      }
      const {source, edit} = candidate;
      const {value, text} = source;
      let [start, end] = source.selection;
      let original = text;
      let replacement = text.slice(0, edit.start) + edit.replacement + text.slice(edit.end);
      if (mode === 'suggestion') {
        if (source.explicit || !marker?.isConnected || !marker.checkVisibility({opacityProperty: true, visibilityProperty: true}) ||
            hovered !== field || !field.matches(':hover')) return false;
        start = source.start + edit.start;
        end = source.start + edit.end;
        original = edit.original;
        replacement = edit.replacement;
      } else if (mode === 'insert') {
        start = end;
        original = '';
      } else if (!source.explicit) return false;

      return applyEdit(source, {start, end, original, replacement});
    }

    function expectedValue(source, start, end, original, replacement) {
      const {value, field: element} = source;
      if (!validBoundary(value, start) || !validBoundary(value, end) || start > end ||
          value.slice(start, end) !== original) return;
      const expected = value.slice(0, start) + replacement + value.slice(end);
      if (expected !== value && (element.maxLength < 0 || expected.length <= element.maxLength)) return expected;
    }

    function applyEdit(source, {start, end, original, replacement}, verify = false) {
      const element = field;
      const {value} = source;
      const expected = expectedValue(source, start, end, original, replacement);
      if (!expected || !document.queryCommandSupported('insertText') || !document.queryCommandEnabled('insertText')) {
        invalidate();
        return false;
      }

      writing = true;
      try {
        // Moving within this same control closes Chrome's adjacent typing group.
        endTypingBatch(element, value.length);
        if (!matches(source)) return false;
        element.setSelectionRange(start, end);
        if (!canRead(element) || field !== element || source.version !== version || element.value !== value ||
            element.selectionStart !== start || element.selectionEnd !== end ||
            element.value.slice(start, end) !== original) return false;

        const applied = document.execCommand('insertText', false, replacement);
        if (!canRead(element)) return !verify && applied;
        if (!applied && element.value === value) element.setSelectionRange(...source.selection);
        const caret = start + replacement.length;
        const verified = applied && element.value === expected &&
          element.selectionStart === caret && element.selectionEnd === caret;
        if (verified) endTypingBatch(element, expected.length);
        return verify ? verified : applied;
      } finally {
        lastSelection = canRead(element) ? selection(element) : undefined;
        invalidateProofread();
        writing = false;
      }
    }

    listen(window, 'keydown', (event) => {
      if (!authorization.active || !event.isTrusted || event.defaultPrevented || event.isComposing || event.keyCode === 229 || composing) return;
      const chord = event.ctrlKey && event.shiftKey && !event.metaKey && !event.altKey;
      const target = document.activeElement;
      if (chord && event.code === 'KeyE' && !event.repeat && canRead(target)) {
        field = target === field ? undefined : target;
        analyze();
        showNotice(field ? 'NotesCopilot field enabled. Ctrl+Shift+Y opens the desktop writing panel.' : 'NotesCopilot field disabled.');
      } else if (chord && event.code === 'KeyY' && (desktop || !event.repeat && openDesktop())) {
        // The focused, explicitly enabled field opened the native panel.
      } else if (!desktop && chord && !event.repeat && (event.code === 'KeyI' || event.code === 'KeyR') && field &&
                 apply(event.code === 'KeyI' ? 'insert' : 'replace')) {
        // An available result consumes the shortcut for this field only.
      } else if (!desktop && event.key === 'Tab' && !event.repeat && !event.ctrlKey && !event.shiftKey && !event.metaKey && !event.altKey &&
                 field && apply('suggestion')) {
        // The visible suggestion used this Tab.
      } else {
        if (desktop || target === field && (/^(Arrow|Home|End|Page)/.test(event.key) ||
            event.code === 'KeyA' && (event.ctrlKey || event.metaKey))) invalidate();
        return;
      }
      event.preventDefault();
      event.stopImmediatePropagation();
    });

    listen(document, 'input', (event) => { if (!writing && event.target === field) analyze(); });
    listen(document, 'selectionchange', () => {
      if (!writing && boundField(field) && !sameSelection(lastSelection, selection(field))) analyze();
    });
    listen(document, 'pointerdown', (event) => {
      if (!event.isTrusted) return;
      hovered = event.target;
      if (field) invalidate();
    });
    listen(document, 'pointerup', (event) => { if (event.isTrusted && event.target === field) analyze(); });
    listen(document, 'pointermove', (event) => {
      if (!event.isTrusted || event.pointerType === 'touch' ||
          pointer?.[0] === event.clientX && pointer?.[1] === event.clientY) return;
      pointer = [event.clientX, event.clientY];
      hovered = event.target;
      updateMarker();
    });
    listen(document, 'pointerout', (event) => {
      if (event.target === hovered) { hovered = undefined; hideMarker(); }
    });
    listen(document, 'scroll', () => { hovered = undefined; hideMarker(); });
    listen(document, 'focusin', (event) => { if (event.target === field && !desktop) analyze(); });
    listen(document, 'focusout', (event) => {
      composing = false;
      if (!desktop || event.relatedTarget) invalidate();
    });
    listen(window, 'blur', (event) => {
      if (event.target !== window) return;
      composing = false;
      if (!desktop || desktop.phase !== 'working' || desktop.away) invalidate();
      else { desktop.away = true; hideMarker(); }
    });
    listen(window, 'focus', (event) => {
      if (event.target !== window) return;
      if (desktop?.phase === 'commit') commitDesktop();
      else if (desktop && !['open', 'returning'].includes(desktop.phase)) invalidate();
    });
    listen(document, 'visibilitychange', invalidate);
    listen(navigation, 'currententrychange', invalidate);
    function stop() {
      finishDesktop(null, false);
      showNotice();
      authorization.active = false;
      authorization.tabActive = false;
      field = undefined;
      invalidate();
      listeners.abort();
    }
    listen(window, 'pagehide', () => { stop(); port.disconnect(); });
    listen(window, 'compositionstart', () => { composing = true; invalidate(); });
    listen(window, 'compositionend', () => { composing = false; if (field) analyze(); });

    port.onMessage.addListener((message) => {
      if (message?.type === 'tab-active') {
        authorization.tabActive = message.tabActive === true;
        invalidate();
        return;
      }
      if (message?.type?.startsWith('desktop-')) { desktopMessage(message); return; }
      if (message?.id !== snapshot?.id || !matches(snapshot) || !editIsValid(message.edit, snapshot.text)) return;
      ready = {source: snapshot, edit: message.edit};
      updateMarker();
    });
    port.onDisconnect.addListener(stop);
  }
  return location.href;
})();
