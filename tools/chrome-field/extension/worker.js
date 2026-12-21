const activePages = new Map();
const hostName = 'com.notescopilot.chrome_field';
const portName = 'notes-copilot-field';
let desktop;
const validID = (id) => typeof id === 'string' && /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i.test(id);

chrome.action.onClicked.addListener(async (tab) => {
  if (tab.id === undefined) return;
  const previous = activePages.get(tab.id);
  activePages.delete(tab.id);
  previous?.close?.(true);
  if (previous && !previous.documentId) return;
  const page = {windowId: tab.windowId, tabActive: tab.active};
  activePages.set(tab.id, page);

  try {
    const [injection] = await chrome.scripting.executeScript({target: {tabId: tab.id}, files: ['field.js']});
    if (activePages.get(tab.id) !== page) return;
    if (typeof injection.result !== 'string' ||
        injection.documentId === previous?.documentId && injection.result === previous.url) {
      activePages.delete(tab.id);
      return;
    }
    page.documentId = injection.documentId;
    page.url = injection.result;
    const port = chrome.tabs.connect(tab.id, {name: portName, documentId: page.documentId});
    page.port = port;
    connect(tab.id, page, port);
    port.postMessage({type: 'enable', url: page.url, tabActive: page.tabActive});
  } catch {
    // Tab or its activeTab grant disappeared during injection.
    if (activePages.get(tab.id) === page) activePages.delete(tab.id);
    page.close?.();
  }
});

chrome.tabs.onActivated.addListener(({tabId, windowId}) => {
  for (const [id, page] of activePages) {
    const tabActive = id === tabId;
    if (page.windowId === windowId && page.tabActive !== tabActive) {
      page.tabActive = tabActive;
      if (!tabActive && desktop?.page === page) desktop.close();
      page.port?.postMessage({type: 'tab-active', tabActive});
    }
  }
});

chrome.windows.onFocusChanged.addListener((windowId) => {
  if (desktop && windowId !== chrome.windows.WINDOW_ID_NONE && windowId !== desktop.page.windowId) desktop.close();
});

chrome.tabs.onDetached.addListener((tabId) => {
  activePages.get(tabId)?.close?.();
  activePages.delete(tabId);
});

function connect(tabId, page, port) {
  let native;
  let pending;
  let queued;
  let timer;
  let leaseTimer;
  let closingLease;
  let closingIntentionally = false;
  let closed = false;

  page.close = (revoke = false) => {
    if (closed) return;
    closed = true;
    closingIntentionally = true;
    if (activePages.get(tabId) === page) activePages.delete(tabId);
    clearTimeout(timer);
    clearTimeout(leaseTimer);
    if (desktop?.page === page) desktop.close(false);
    if (revoke && native && page.lastLease) {
      // The content port can close immediately, but give the host time to
      // acknowledge the user's explicit opt-out before closing its stdio.
      closingLease = page.lastLease;
      native.postMessage({type: 'ownership-revoke', id: closingLease});
      timer = setTimeout(() => native.disconnect(), 5000);
    } else native?.disconnect();
    page.lease = undefined;
    page.leaseGranted = false;
    port.disconnect();
  };
  port.onDisconnect.addListener(() => {
    void chrome.runtime.lastError;
    page.close();
  });

  function ensureNative() {
    if (native) return;
    native = chrome.runtime.connectNative(hostName);
    native.onDisconnect.addListener(() => {
      const reason = chrome.runtime.lastError?.message || '';
      clearTimeout(timer);
      if (!closed && !closingIntentionally) {
        try { port.postMessage({type: 'host-disconnected', reason}); } catch {}
      }
      page.close();
    });
    native.onMessage.addListener((reply) => {
      const leaseId = String(reply?.id ?? '').toLowerCase();
      if (reply?.type === 'ownership-ended' && leaseId === closingLease) {
        clearTimeout(timer);
        native.disconnect();
        return;
      }
      if (closed) return;
      if (reply?.type === 'ownership-held' && leaseId === page.lease) {
        clearTimeout(leaseTimer);
        page.leaseGranted = reply.granted === true;
        if (!page.leaseGranted && desktop?.page === page) desktop.close();
        port.postMessage({type: reply.type, id: leaseId, granted: page.leaseGranted, ...(reply.reason && {reason: reply.reason})});
        return;
      }
      if (reply?.type === 'model-invalidated' && leaseId === page.lease) {
        port.postMessage({type: reply.type, id: leaseId});
        return;
      }
      if (!pending || reply?.id !== pending.id) return;
      if (pending.lease === page.lease && page.tabActive && page.leaseGranted) port.postMessage(reply);
      finishRequest();
    });
  }

  function finishRequest() {
    clearTimeout(timer);
    pending = undefined;
    const next = queued;
    queued = undefined;
    if (next && next.lease === page.lease && page.tabActive && page.leaseGranted) dispatch(next);
  }

  function dispatch(request) {
    pending = request;
    timer = setTimeout(() => {
      if (pending !== request) return;
      // The host cancels its current analysis on the next request. An empty
      // check does that without running inference or closing the lease port.
      native.postMessage({id: request.id, text: '', live: false});
      if (pending.lease === page.lease && page.tabActive && page.leaseGranted) {
        try { port.postMessage({id: request.id, edit: null, status: 'timeout'}); } catch {}
      }
      finishRequest();
    }, 12000);
    native.postMessage({id: request.id, text: request.text, live: request.live});
  }

  port.onMessage.addListener((message) => {
    if (closed || activePages.get(tabId) !== page || !validID(message?.id)) return;
    if (message.type === 'ownership-yield' || message.type === 'ownership-revoke') {
      if (page.lease !== message.id && !(message.type === 'ownership-revoke' && page.lastLease === message.id)) return;
      native.postMessage({type: message.type, id: message.id});
      clearTimeout(leaseTimer);
      page.lease = undefined;
      page.leaseGranted = false;
      if (message.type === 'ownership-revoke') page.lastLease = undefined;
      clearTimeout(timer);
      pending = undefined;
      queued = undefined;
      return;
    }
    if (!page.tabActive) return;
    if (message.type === 'ownership-hold') {
      ensureNative();
      if (page.lease && page.lease !== message.id) native.postMessage({type: 'ownership-yield', id: page.lease});
      if (page.lease !== message.id) page.leaseGranted = false;
      page.lease = message.id;
      page.lastLease = message.id;
      clearTimeout(leaseTimer);
      leaseTimer = setTimeout(page.close, 4000);
      native.postMessage({type: message.type, id: message.id});
      return;
    }
    if (message.type?.startsWith('desktop-')) {
      if (message.type === 'desktop-open') {
        if (page.leaseGranted) openDesktop(page, port, message);
      }
      else if (desktop?.page === page && desktop.id === message.id) desktop.receive(message);
      return;
    }
    if (!page.leaseGranted || typeof message.live !== 'boolean' ||
        typeof message.text !== 'string' || message.text.length < 1 || message.text.length > 640 ||
        /[\u0000\r\n]/.test(message.text)) return;
    const request = {id: message.id, text: message.text, live: message.live, lease: page.lease};
    if (pending) queued = request;
    else dispatch(request);
  });
}

function openDesktop(page, port, {id, text, selected, workflow = 'proofreading'}) {
  if (desktop || !['writing', 'proofreading'].includes(workflow) || typeof selected !== 'boolean' ||
      typeof text !== 'string' || text.length > 640 || !text.isWellFormed() || text.includes('\0')) {
    port.postMessage({type: 'desktop-closed', id});
    return;
  }
  const validSource = workflow === 'proofreading' ? text.length > 0
    : selected ? text.trim().length > 0 : text.length === 0;
  if (!validSource) {
    port.postMessage({type: 'desktop-closed', id});
    return;
  }
  const native = chrome.runtime.connectNative(hostName);
  let phase = 'open';
  const timer = setTimeout(() => session.close(), 90000);
  const session = {page, id, close, receive};
  desktop = session;

  function close(notify = true) {
    if (desktop !== session) return;
    desktop = undefined;
    clearTimeout(timer);
    native.disconnect();
    if (notify) port.postMessage({type: 'desktop-closed', id});
  }

  function receive(message) {
    if (message.type === 'desktop-cancel') { close(false); return; }
    const next = {
      'desktop-handoff': ['offer', 'working'],
      'desktop-prepared': ['prepare', 'prepared'],
      'desktop-returning': ['return', 'returning'],
      'desktop-observed': ['commit', 'observed'],
      'desktop-receipt': [phase === 'observed' ? 'observed' : 'commit', 'done'],
    }[message.type];
    if (!next || next[0] !== phase) return;
    phase = next[1];
    const status = phase === 'done'
      ? ['verified', 'interrupted', 'changed'].includes(message.status) ? message.status : 'refused'
      : undefined;
    native.postMessage({type: message.type, id, status});
  }

  native.onMessage.addListener((message) => {
    if (desktop !== session || message?.id !== id) return;
    if (message.type === 'desktop-closed') { close(); return; }
    const next = {
      'desktop-offer': ['open', 'offer'],
      'desktop-prepare': ['working', 'prepare'],
      'desktop-return': ['prepared', 'return'],
      'desktop-commit': ['returning', 'commit'],
    }[message.type];
    if (!next || next[0] !== phase || !page.tabActive) { close(); return; }
    const data = {type: message.type, id};
    if (message.type === 'desktop-prepare') {
      if (!['i', 'r'].includes(message.mode) || (message.mode === 'r' && !selected) ||
          typeof message.text !== 'string' || message.text.length < 1 || message.text.length > 4096 ||
          !message.text.isWellFormed() || /[\u0000\r]/.test(message.text)) { close(); return; }
      data.mode = message.mode;
      data.text = message.text;
    }
    phase = next[1];
    port.postMessage(data);
  });
  native.onDisconnect.addListener(() => {
    void chrome.runtime.lastError;
    close();
  });
  native.postMessage({type: 'desktop-open', id, text, selected, workflow, lease: page.lease});
}
