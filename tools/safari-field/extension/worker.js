const pages = new Map();
const portName = 'notes-copilot-field';
const validID = (id) => typeof id === 'string' && /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i.test(id);
const native = (message) => browser.runtime.sendNativeMessage('com.notescopilot.safari-field', message);

browser.action.onClicked.addListener(async (tab) => {
  if (!Number.isInteger(tab.id) || !tab.active) return;
  const previous = pages.get(tab.id);
  previous?.close(true);
  const page = {windowId: tab.windowId, active: true, close() {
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
    page.port?.postMessage({type: 'tab-active', tabActive: page.active});
  }
});
browser.tabs.onRemoved.addListener((id) => pages.get(id)?.close());
browser.tabs.onDetached?.addListener((id) => pages.get(id)?.close());
browser.permissions?.onRemoved?.addListener(() => {
  for (const page of pages.values()) page.close(true);
});

function connect(tabId, page, port) {
  let lease;
  let lastLease;
  let granted = false;
  let closed = false;
  let checking;
  page.port = port;
  page.close = (revoke = false) => {
    if (closed) return;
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
      granted = false;
      lease = undefined;
      if (revoke) lastLease = undefined;
      await native({kind: revoke ? 'revoke' : 'yield', id: message.id, document: page.nonce}).catch(() => {});
      return;
    }
    if (!page.active) return;
    if (message.type === 'ownership-hold') {
      if (lease && lease !== message.id) {
        native({kind: 'yield', id: lease, document: page.nonce}).catch(() => {});
      }
      if (lease !== message.id) granted = false;
      lease = lastLease = message.id;
      const response = await native({kind: 'hold', id: lease, document: page.nonce}).catch(() => null);
      if (closed || lease !== message.id) return;
      granted = response?.granted === true;
      port.postMessage({type: 'ownership-held', id: message.id, granted});
      return;
    }
    if (message.type !== undefined || !granted || typeof message.live !== 'boolean' || typeof message.text !== 'string' ||
        message.text.length < 1 || message.text.length > 640 || /[\u0000\r\n]/.test(message.text)) return;
    const expectedLease = lease;
    checking = message.id;
    const current = () => !closed && page.active && granted && lease === expectedLease && checking === message.id;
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
