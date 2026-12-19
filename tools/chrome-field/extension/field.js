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

    function canRead(element) {
      return authorization.active && authorization.tabActive && !composing && location.href === url && document.visibilityState === 'visible' &&
        document.hasFocus() && document.activeElement === element && ordinary(element);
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

    function invalidate() {
      version++;
      snapshot = undefined;
      ready = undefined;
      clearTimeout(deadline);
      hideMarker();
    }

    function analyze() {
      invalidate();
      if (!canRead(field)) return;
      lastSelection = selection(field);
      let [start, end] = lastSelection;
      const value = field.value;
      if (value.length > 12000 || start === null || end === null) return;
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
      if (text.length > 640 || /[\u0000\r\n]/.test(text) || !/\p{Script=Han}/u.test(text)) return;
      const bytes = crypto.getRandomValues(new Uint8Array(16));
      bytes[6] = (bytes[6] & 0x0f) | 0x40;
      bytes[8] = (bytes[8] & 0x3f) | 0x80;
      const hex = Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0')).join('');
      const id = `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
      const source = {id, field, value, version, selection: lastSelection, start, text, explicit};
      snapshot = source;
      deadline = setTimeout(() => {
        if (matches(source)) port.postMessage({id: source.id, text, live: !explicit});
      }, 180);
    }

    function editIsValid(edit, text) {
      return Number.isInteger(edit?.start) && Number.isInteger(edit.end) && edit.start >= 0 &&
        edit.end <= text.length && edit.start < edit.end && text.slice(edit.start, edit.end) === edit.original &&
        typeof edit.replacement === 'string' && edit.replacement.length > 0 && edit.replacement.length <= 24 &&
        edit.replacement !== edit.original && !/[\u0000\r\n]/.test(edit.replacement);
    }

    function updateMarker() {
      if (!matches(ready?.source) || !field.matches(':hover')) { hideMarker(); return; }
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
            !field.matches(':hover')) return false;
        start = source.start + edit.start;
        end = source.start + edit.end;
        original = edit.original;
        replacement = edit.replacement;
      } else if (mode === 'insert') {
        start = end;
        original = '';
      } else if (!source.explicit) return false;

      const element = field;
      const expected = value.slice(0, start) + replacement + value.slice(end);
      if (value.slice(start, end) !== original || expected === value ||
          element.maxLength >= 0 && expected.length > element.maxLength ||
          !document.queryCommandSupported('insertText') || !document.queryCommandEnabled('insertText')) {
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
        if (!canRead(element)) return applied;
        if (!applied && element.value === value) element.setSelectionRange(...source.selection);
        if (applied && element.value === expected) endTypingBatch(element, expected.length);
        return applied;
      } finally {
        lastSelection = canRead(element) ? selection(element) : undefined;
        invalidate();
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
      } else if (chord && !event.repeat && (event.code === 'KeyI' || event.code === 'KeyR') && field &&
                 apply(event.code === 'KeyI' ? 'insert' : 'replace')) {
        // An available result consumes the shortcut for this field only.
      } else if (event.key === 'Tab' && !event.repeat && !event.ctrlKey && !event.shiftKey && !event.metaKey && !event.altKey &&
                 field && apply('suggestion')) {
        // The visible suggestion used this Tab.
      } else {
        if (target === field && (/^(Arrow|Home|End|Page)/.test(event.key) ||
            event.code === 'KeyA' && (event.ctrlKey || event.metaKey))) invalidate();
        return;
      }
      event.preventDefault();
      event.stopImmediatePropagation();
    });

    listen(document, 'input', (event) => { if (!writing && event.target === field) analyze(); });
    listen(document, 'selectionchange', () => {
      if (!writing && canRead(field) && !sameSelection(lastSelection, selection(field))) analyze();
    });
    listen(document, 'pointerdown', () => { if (field) invalidate(); });
    listen(document, 'pointerup', (event) => { if (event.isTrusted && event.target === field) analyze(); });
    listen(document, 'pointerover', updateMarker);
    listen(document, 'pointermove', (event) => { if (event.target === field && ready && !marker) updateMarker(); });
    listen(document, 'pointerout', (event) => { if (event.target === field) hideMarker(); });
    listen(document, 'scroll', hideMarker);
    listen(document, 'focusin', (event) => { if (event.target === field) analyze(); });
    listen(document, 'focusout', () => { composing = false; invalidate(); });
    listen(window, 'blur', () => { composing = false; invalidate(); });
    listen(document, 'visibilitychange', invalidate);
    function stop() {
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
      if (message?.id !== snapshot?.id || !matches(snapshot) || !editIsValid(message.edit, snapshot.text)) return;
      ready = {source: snapshot, edit: message.edit};
      updateMarker();
    });
    port.onDisconnect.addListener(stop);
  }
  return location.href;
})();
