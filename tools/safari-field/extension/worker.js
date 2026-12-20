const pages = new Map();
const portName = 'notes-copilot-field';
const validID = (id) => typeof id === 'string' && /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i.test(id);
const native = (message) => browser.runtime.sendNativeMessage('com.notescopilot.safari-field', message);

browser.action.onClicked.addListener(async (tab) => {
  if (!Number.isInteger(tab.id) || !tab.active) return;
  const previous = pages.get(tab.id);
  previous?.close(true);
  const page = {windowId: tab.windowId, active: true, focused: true, close() {
    if (pages.get(tab.id) === page) pages.delete(tab.id);
  }};
  pages.set(tab.id, page);
  try {
    const [injection] = await browser.scripting.executeScript({
      target: {tabId: tab.id, frameIds: [0]},
      files: ['field.js'],
    });
    if (pages.get(tab.id) !== page) return;
    const document = injection?.result;
    if (!validID(document?.nonce) || typeof document.url !== 'string' || document.nonce === previous?.nonce) {
      page.close();
      return;
    }
    page.nonce = document.nonce;
    page.url = document.url;
    const port = browser.tabs.connect(tab.id, {name: portName, frameId: 0});
    connect(tab.id, page, port);
    port.postMessage({type: 'enable', url: document.url, nonce: document.nonce, tabActive: page.active});
  } catch {
    page.close();
  }
});

browser.tabs.onActivated.addListener(({tabId, windowId}) => {
  for (const [id, page] of pages) {
    if (page.windowId !== windowId || page.active === (id === tabId)) continue;
    page.active = id === tabId;
    if (!page.active) page.cancelDesktop?.();
    page.port?.postMessage({type: 'tab-active', tabActive: page.active && page.focused});
  }
});
browser.windows?.onFocusChanged?.addListener((windowId) => {
  if (windowId < 0) return; // The native panel can take focus outside Safari.
  for (const page of pages.values()) {
    const focused = page.windowId === windowId;
    if (page.focused === focused) continue;
    page.focused = focused;
    if (!focused) page.cancelDesktop?.();
    page.port?.postMessage({type: 'tab-active', tabActive: page.active && focused});
  }
});
browser.tabs.onUpdated?.addListener((id, change) => {
  if (change.status === 'loading' || change.url) pages.get(id)?.close();
});
browser.tabs.onRemoved.addListener((id) => pages.get(id)?.close());
browser.tabs.onDetached?.addListener((id) => pages.get(id)?.close());
function originRemoved(url, origins) {
  if (!Array.isArray(origins) || !origins.length) return true;
  let parsed;
  try { parsed = new URL(url); } catch { return true; }
  return origins.some((pattern) => {
    if (pattern === '<all_urls>') return true;
    const match = /^(\*|https?):\/\/([^/]+)(\/.*)?$/i.exec(pattern);
    if (!match) return false;
    const [, scheme, host] = match;
    if (scheme !== '*' && parsed.protocol !== scheme.toLowerCase() + ':') return false;
    if (host === '*') return true;
    if (host.startsWith('*.')) {
      const suffix = host.slice(2).toLowerCase();
      return parsed.hostname.toLowerCase() === suffix || parsed.hostname.toLowerCase().endsWith('.' + suffix);
    }
    return parsed.hostname.toLowerCase() === host.toLowerCase();
  });
}
browser.permissions?.onRemoved?.addListener((removed) => {
  const origins = removed?.origins;
  for (const page of pages.values()) {
    if (originRemoved(page.url, origins)) page.close(true);
  }
});

function connect(tabId, page, port) {
  let lease;
  let lastLease;
  let granted = false;
  let closed = false;
  let checking;
  let desktop;

  function cancelDesktop(notify = true) {
    if (!desktop) return;
    const {id, lease: fieldLease} = desktop;
    desktop = undefined;
    native({kind: 'desktop', id, document: page.nonce, lease: fieldLease,
      command: {type: 'desktop-cancel', id}}).catch(() => {});
    if (notify && !closed) port.postMessage({type: 'desktop-closed', id});
  }

  page.cancelDesktop = cancelDesktop;
  async function focusedSource() {
    try {
      const [tab, window] = await Promise.all([browser.tabs.get(tabId), browser.windows.get(page.windowId)]);
      if (!tab.active || tab.windowId !== page.windowId || window.id !== page.windowId || !window.focused) return false;
      // Recheck the browser's injection permission and that this exact
      // document still hosts the field before opening or releasing a result.
      const [injection] = await browser.scripting.executeScript({
        target: {tabId, frameIds: [0]}, files: ['field.js'],
      });
      return injection?.result?.nonce === page.nonce && injection.result.url === page.url;
    } catch {
      return false;
    }
  }

  async function pump(session) {
    const current = () => !closed && granted && page.active && page.focused && desktop === session && lease === session.lease;
    while (current() && Date.now() < session.until) {
      const command = session.queue.shift();
      if (command?.type === 'desktop-open' && !(await focusedSource())) break;
      if (!current()) return;
      const response = await native({
        kind: 'desktop', id: session.id, document: page.nonce, lease: session.lease, command,
      }).catch(() => null);
      if (!current()) return;
      const outgoing = response?.command;
      if (outgoing?.id === session.id) {
        if (outgoing.type === 'desktop-prepare') {
          if (!['i', 'r'].includes(outgoing.mode) || (outgoing.mode === 'r' && !session.selected) ||
              typeof outgoing.text !== 'string' || outgoing.text.length < 1 || outgoing.text.length > 4096 ||
              !outgoing.text.isWellFormed() || /[\u0000\r]/.test(outgoing.text)) break;
        }
        if (outgoing.type === 'desktop-commit' && !(await focusedSource())) break;
        if (!current()) return;
        port.postMessage(outgoing);
        if (outgoing.type === 'desktop-closed') { desktop = undefined; return; }
      }
      if (response?.pending !== true) break;
      if (!session.queue.length) await new Promise((resume) => setTimeout(resume, 180));
    }
    if (desktop === session) cancelDesktop();
  }

  function desktopMessage(message) {
    const {id, type} = message;
    if (type === 'desktop-open' && !desktop && message.workflow === 'writing' &&
        typeof message.selected === 'boolean' && typeof message.text === 'string' &&
        message.text.length <= 640 && !message.text.includes('\0') &&
        (message.selected ? message.text.trim() : message.text === '')) {
      const command = {type, id, workflow: 'writing', text: message.text, selected: message.selected};
      desktop = {id, lease, selected: message.selected, queue: [command], until: Date.now() + 90000};
      void pump(desktop);
    } else if (desktop?.id === id && type === 'desktop-cancel') {
      cancelDesktop(false);
    } else if (desktop?.id === id && desktop.queue.length < 3 &&
               ['desktop-handoff', 'desktop-prepared', 'desktop-returning', 'desktop-observed', 'desktop-receipt'].includes(type)) {
      const command = {type, id};
      if (type === 'desktop-receipt') {
        if (!['verified', 'refused', 'interrupted', 'changed'].includes(message.status)) return;
        command.status = message.status;
      }
      desktop.queue.push(command);
    } else if (type === 'desktop-open') {
      port.postMessage({type: 'desktop-closed', id});
    }
  }
  page.port = port;
  page.close = (revoke = false) => {
    if (closed) return;
    cancelDesktop(false);
    closed = true;
    if (pages.get(tabId) === page) pages.delete(tabId);
    if (lease || revoke && lastLease) native({
      kind: revoke ? 'revoke' : 'yield', id: lease ?? lastLease, document: page.nonce,
    }).catch(() => {});
    port.disconnect();
  };
  port.onDisconnect.addListener(() => page.close());

  port.onMessage.addListener(async (message) => {
    if (closed || !validID(message?.id)) return;
    if (['ownership-yield', 'ownership-revoke'].includes(message.type)) {
      const revoke = message.type === 'ownership-revoke';
      if (message.id !== lease && !(revoke && message.id === lastLease)) return;
      cancelDesktop(false);
      granted = false;
      lease = undefined;
      if (revoke) lastLease = undefined;
      await native({kind: revoke ? 'revoke' : 'yield', id: message.id, document: page.nonce}).catch(() => {});
      return;
    }
    if (!page.active || !page.focused) return;
    if (message.type === 'ownership-hold') {
      if (lease && lease !== message.id) {
        native({kind: 'yield', id: lease, document: page.nonce}).catch(() => {});
      }
      if (lease !== message.id) { cancelDesktop(); granted = false; }
      lease = lastLease = message.id;
      const field = typeof message.fieldID === 'string' && message.fieldID.length > 0 && message.fieldID.length <= 128 &&
        page.url.length <= 2048 ? {pageURL: page.url, id: message.fieldID} : undefined;
      const response = await native({kind: 'hold', id: lease, document: page.nonce, ...(field && {field})}).catch(() => null);
      if (closed || !page.active || !page.focused || lease !== message.id) return;
      granted = response?.granted === true;
      if (!granted) cancelDesktop();
      port.postMessage({type: 'ownership-held', id: message.id, granted});
      return;
    }
    if (granted && typeof message.type === 'string' && message.type.startsWith('desktop-')) {
      desktopMessage(message);
      return;
    }
    if (message.type !== undefined || !granted || typeof message.live !== 'boolean' || typeof message.text !== 'string' ||
        message.text.length < 1 || message.text.length > 640 || /[\u0000\r\n]/.test(message.text)) return;
    const expectedLease = lease;
    checking = message.id;
    const current = () => !closed && page.active && page.focused && granted && lease === expectedLease && checking === message.id;
    let result = await native({
      kind: 'check', id: message.id, document: page.nonce, lease, live: message.live, text: message.text,
    }).catch(() => null);
    const until = Date.now() + 75000;
    while (result?.pending === true && current() && Date.now() < until) {
      await new Promise((resume) => setTimeout(resume, 250));
      if (!current()) return;
      result = await native({kind: 'poll', id: message.id, document: page.nonce, lease: expectedLease}).catch(() => null);
    }
    if (current()) port.postMessage({id: message.id, edit: result?.edit});
  });
}
