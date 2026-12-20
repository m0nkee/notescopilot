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
    const terminators = /[。！？!?\r\n]/u;
    authorization.active = true;
    authorization.tabActive = tabActive === true;
    let field;
    let snapshot;
    let ready;
    let deadline;
    let marker;
    let version = 0;
    let docVersion = 0;
    let composing = false;
    let justEndedComposition = false;
    let consumedKeyCode;
    let writing = false;
    let trustedEdit = false;
    let lastSelection;
    let pointer;
    let hover;
    let hoverFrame;
    let hoverTimer;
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
      if (safari && field.id && field.id.length <= 128 && document.querySelectorAll('#' + CSS.escape(field.id)).length === 1) {
        lease.fieldID = field.id;
      }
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
        port.postMessage({type: 'ownership-hold', id: lease.id, ...(lease.fieldID && {fieldID: lease.fieldID})});
      };
      lease.heartbeat = setInterval(request, 800);
      request();
    }

    function ownershipReply(message) {
      const lease = ownership;
      if (!lease || lease.id !== message.id || lease.requested === undefined) return;
      const previous = ownsField();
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
        if (safari && ownership === lease && (!message.granted || expires <= performance.now())) {
          endOwnership();
        }
        return;
      }
      lease.expires = expires;
      lease.expiry = setTimeout(() => {
        if (ownership === lease) {
          invalidate();
          if (safari) endOwnership();
        }
      }, Math.max(0, expires - performance.now()));
      if (!previous && !desktop) analyze();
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

    function hideMarker() {
      clearTimeout(hoverTimer);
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
      finishDesktop(browserName + ' field changed');
      invalidateProofread();
    }

    function bumpDocVersion() {
      docVersion++;
    }

    function analyze() {
      invalidate();
      refreshOwnership();
      if (!canRead(field) || !ownsField() || incompatible.has(field)) return;
      lastSelection = selection(field);
      const value = field.value;
      const excerpt = sourceText(value, lastSelection);
      if (!excerpt || /[\u0000\r\n]/.test(excerpt.text) || !/\p{Script=Han}/u.test(excerpt.text)) return;
      const {start, text, explicit} = excerpt;
      const id = randomID();
      const source = {id, field, value, version, docVersion, selection: lastSelection, start, text, explicit};
      snapshot = source;
      deadline = setTimeout(() => {
        if (matches(source)) port.postMessage({id: source.id, text, live: !explicit});
      }, 180);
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

    function openDesktop(workflow) {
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
      const [start, end] = selectedRange;
      const excerpt = workflow === 'writing' && start === end
        ? value.length <= 12000 && validBoundary(value, start) && {start, text: '', explicit: false}
        : sourceText(value, selectedRange);
      if (!excerpt || workflow === 'writing' && excerpt.explicit && !excerpt.text.trim()) {
        showNotice('Choose a cursor or a nonblank selection of up to 640 UTF-16 units.');
        return true;
      }
      invalidateProofread();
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
      showNotice(workflow === 'writing' ? 'Choose a writing action in NotesCopilot.' :
        'Review local proofreading in NotesCopilot. I inserts, A appends, R replaces.');
      port.postMessage({type: 'desktop-open', id: source.id, text: source.text, selected: source.explicit, workflow});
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

    function editIsValid(edit, text) {
      return Number.isInteger(edit?.start) && Number.isInteger(edit.end) && edit.start >= 0 &&
        edit.end <= text.length && edit.start < edit.end && text.slice(edit.start, edit.end) === edit.original &&
        typeof edit.replacement === 'string' && edit.replacement.length > 0 && edit.replacement.length <= 24 &&
        edit.replacement !== edit.original && !/[\u0000\r\n]/.test(edit.replacement);
    }

    function layoutSignature(element) {
      const rect = element.getBoundingClientRect();
      const viewport = window.visualViewport;
      return [rect.x, rect.y, rect.width, rect.height, devicePixelRatio, innerWidth, innerHeight,
        viewport?.scale, viewport?.offsetLeft, viewport?.offsetTop];
    }

    function clearHover() {
      hover = undefined;
      cancelAnimationFrame(hoverFrame);
      hideMarker();
    }

    function hoverIsCurrent() {
      return hover?.stable && hover.element === field && field.matches(':hover') &&
        sameSelection(hover.layout, layoutSignature(field));
    }

    function confirmHover(candidate) {
      if (hover !== candidate) return;
      candidate.stable = true;
      if (!candidate.element.isConnected || !candidate.element.matches(':hover') ||
          !sameSelection(candidate.layout, layoutSignature(candidate.element))) clearHover();
      else updateMarker();
    }

    function monitorMarker() {
      if (!hoverIsCurrent()) clearHover();
      else hoverTimer = setTimeout(monitorMarker, 80);
    }

    function updateMarker() {
      if (desktop || !matches(ready?.source) || !hoverIsCurrent()) { hideMarker(); return; }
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
        hoverTimer = setTimeout(monitorMarker, 80);
      }
    }

    function endTypingBatch(element, length) {
      if (length === 0) return;
      const [start, end, direction] = selection(element);
      const other = end === 0 ? length : 0;
      element.setSelectionRange(other, other);
      element.setSelectionRange(start, end, direction);
    }

    function visibleMarker(element) {
      if (element.checkVisibility) return element.checkVisibility({opacityProperty: true, visibilityProperty: true});
      if (!element.getClientRects().length) return false;
      for (let node = element; node; node = node.parentElement) {
        const style = getComputedStyle(node);
        if (style.visibility !== 'visible' || Number(style.opacity) === 0 || style.contentVisibility === 'hidden') return false;
      }
      return true;
    }

    function apply(mode, event) {
      const candidate = ready;
      if (!matches(candidate?.source)) {
        lastSelection = canRead(field) ? selection(field) : undefined;
        invalidate();
        return false;
      }
      const {source, edit} = candidate;
      const {text} = source;
      let [start, end] = source.selection;
      let original = text;
      let replacement = text.slice(0, edit.start) + edit.replacement + text.slice(edit.end);
      if (mode === 'suggestion') {
        if (source.explicit || !marker?.isConnected || !visibleMarker(marker) ||
            !hoverIsCurrent()) return false;
        start = source.start + edit.start;
        end = source.start + edit.end;
        original = edit.original;
        replacement = edit.replacement;
      } else if (mode === 'insert') {
        start = end;
        original = '';
      } else if (!source.explicit) return false;

      return applyEdit(source, {start, end, original, replacement}, {event});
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

    function watchReadback(element, source, expectedText, caret, {event, receipt}) {
      const token = {receipt, deadline: performance.now() + 160};
      readback = token;
      function check(first = false) {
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
        // The trusted key's microtask checkpoint can still prevent its default
        // action on Chrome. A later timer cannot alter that past key event.
        if (first) event?.preventDefault();
        const remaining = token.deadline - performance.now();
        if (remaining <= 0) finishReadback('verified');
        else token.timer = setTimeout(check, Math.min(20, remaining));
      }
      queueMicrotask(() => check(true));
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
        // Moving within this same control closes Chrome's adjacent typing group.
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
          // A page that rewrites the result retains control. Never retry or synthesize undo.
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
        invalidateProofread();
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
      if (event.repeat && consumedKeyCode && event.code === consumedKeyCode) {
        event.preventDefault();
        return;
      }
      if (!event.repeat) consumedKeyCode = undefined;
      const chord = event.ctrlKey && event.shiftKey && !event.metaKey && !event.altKey;
      const target = document.activeElement;
      if (chord && event.code === 'KeyE' && !event.repeat && canRead(target)) {
        if (target === field) {
          endOwnership('ownership-revoke');
          field = undefined;
        } else {
          endOwnership();
          field = target;
        }
        analyze();
        const keys = safari ? 'Ctrl+Shift+U opens Writing Tools. Hover for local proofreading with Tab.' :
          'Ctrl+Shift+U opens Writing Tools. Ctrl+Shift+Y opens local proofreading.';
        showNotice(field ? 'NotesCopilot field enabled. ' + keys :
          (safari ? 'NotesCopilot Safari extension disabled for this field.' : 'NotesCopilot field disabled.'));
      } else if (chord && (event.code === 'KeyU' || !safari && event.code === 'KeyY') &&
                 (desktop || !event.repeat && openDesktop(event.code === 'KeyU' ? 'writing' : 'proofreading'))) {
        // The focused, explicitly enabled field opened the native panel.
      } else if (!desktop && chord && !event.repeat && (event.code === 'KeyI' || event.code === 'KeyR') && field &&
                 apply(event.code === 'KeyI' ? 'insert' : 'replace', event)) {
        consumedKeyCode = event.code;
        return;
      } else if (!desktop && event.key === 'Tab' && !event.repeat && !event.ctrlKey && !event.shiftKey && !event.metaKey && !event.altKey &&
                 field && apply('suggestion', event)) {
        consumedKeyCode = event.code;
        return;
      } else {
        const bareModifier = ['Control', 'Shift', 'Meta', 'Alt'].includes(event.key);
        if (!bareModifier && (desktop || target === field && (
            /^(Arrow|Home|End|Page)/.test(event.key) ||
            ['Escape', 'Backspace', 'Delete', 'Enter', 'CapsLock'].includes(event.key) ||
            event.code === 'Space' && event.ctrlKey ||
            ['KeyA', 'KeyV', 'KeyX', 'KeyZ', 'KeyY'].includes(event.code) && (event.ctrlKey || event.metaKey)))) {
          invalidate();
        }
        return;
      }
      event.preventDefault();
    }

    listen(window, 'keyup', (event) => {
      if (consumedKeyCode && event.code === consumedKeyCode) consumedKeyCode = undefined;
    });

    listen(window, 'keydown', (event) => {
      if (!event.isTrusted) return;
      finishReadback('interrupted');
      if (event.defaultPrevented) return;
      // Join this event's window bubble phase after the existing page listeners,
      // including listeners a single-page app registered after authorization.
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
      if (event.isComposing || isCompositionInputType(event.inputType)) {
        composing = true;
      }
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
      if (event.isComposing || isCompositionInputType(event.inputType)) {
        composing = true;
        invalidate();
        return;
      }
      analyze();
    });
    listen(document, 'selectionchange', () => {
      if (!writing && boundField(field) && !sameSelection(lastSelection, selection(field))) {
        bumpDocVersion();
        analyze();
      }
    });
    listen(document, 'pointerdown', (event) => {
      if (event.isTrusted) { finishReadback('interrupted'); if (field) invalidate(); }
    });
    listen(document, 'pointerup', (event) => { if (event.isTrusted && event.target === field) analyze(); });
    listen(document, 'pointermove', (event) => {
      if (!event.isTrusted || event.pointerType !== 'mouse' ||
          pointer && (pointer[0] === event.screenX && pointer[1] === event.screenY ||
                      event.movementX === 0 && event.movementY === 0)) return;
      pointer = [event.screenX, event.screenY];
      clearHover();
      const element = event.target;
      if (!(element instanceof HTMLInputElement || element instanceof HTMLTextAreaElement)) return;
      const candidate = {element, layout: layoutSignature(element), stable: false};
      hover = candidate;
      hoverFrame = requestAnimationFrame(() => confirmHover(candidate));
    });
    listen(document, 'pointerout', (event) => {
      if (event.target === hover?.element) clearHover();
    });
    listen(document, 'scroll', clearHover);
    listen(window, 'resize', clearHover);
    if (window.visualViewport) {
      listen(window.visualViewport, 'resize', clearHover);
      listen(window.visualViewport, 'scroll', clearHover);
    }
    listen(document, 'focusin', (event) => { if (event.target === field && !desktop) analyze(); });
    listen(document, 'focusout', (event) => {
      if (event.target === hover?.element) clearHover();
      finishReadback('interrupted');
      consumedKeyCode = undefined;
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
      clearHover();
      consumedKeyCode = undefined;
      composing = false;
      justEndedComposition = false;
      if (!desktop || desktop.phase !== 'working' || desktop.away) {
        bumpDocVersion();
        invalidate();
        endOwnership();
      } else { desktop.away = true; hideMarker(); }
    });
    listen(window, 'focus', (event) => {
      if (event.target !== window) return;
      if (desktop?.phase === 'commit') commitDesktop();
      else if (desktop && !['open', 'returning'].includes(desktop.phase)) { bumpDocVersion(); invalidate(); }
      else if (!desktop && field) analyze();
    });
    listen(document, 'visibilitychange', () => {
      finishReadback('interrupted');
      clearHover();
      consumedKeyCode = undefined;
      bumpDocVersion();
      invalidate();
      refreshOwnership();
    });
    const onNavigation = () => {
      finishReadback('interrupted');
      consumedKeyCode = undefined;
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
      consumedKeyCode = undefined;
      composing = false;
      justEndedComposition = false;
      if (ownership) { clearInterval(ownership.heartbeat); clearTimeout(ownership.expiry); ownership = undefined; }
      showNotice();
      clearHover();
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
        if (!composing && field && canRead(field)) analyze();
      });
    });

    port.onMessage.addListener((message) => {
      if (message?.type === 'tab-active') {
        authorization.tabActive = message.tabActive === true;
        clearHover();
        consumedKeyCode = undefined;
        bumpDocVersion();
        invalidate();
        refreshOwnership();
        return;
      }
      if (message?.type === 'ownership-held') { ownershipReply(message); return; }
      if (message?.type === 'model-invalidated') {
        if (ownership?.id === message.id) {
          ready = undefined;
          hideMarker();
        }
        return;
      }
      if (message?.type?.startsWith('desktop-')) { desktopMessage(message); return; }
      if (message?.id !== snapshot?.id || !matches(snapshot) || !editIsValid(message.edit, snapshot.text)) return;
      ready = {source: snapshot, edit: message.edit};
      updateMarker();
    });
    port.onDisconnect.addListener(stop);
  }
  return injected();
})();
