const activePages = new Map();
const hostName = 'com.notescopilot.chrome_field';
const portName = 'notes-copilot-field';

chrome.action.onClicked.addListener(async (tab) => {
  if (tab.id === undefined) return;
  const previous = activePages.get(tab.id);
  activePages.delete(tab.id);
  previous?.close?.();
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
      page.port?.postMessage({type: 'tab-active', tabActive});
    }
  }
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
  let closed = false;
  page.close = () => {
    if (closed) return;
    closed = true;
    if (activePages.get(tabId) === page) activePages.delete(tabId);
    clearTimeout(timer);
    native?.disconnect();
    port.disconnect();
  };
  port.onDisconnect.addListener(() => {
    void chrome.runtime.lastError;
    page.close();
  });

  function dispatch(request) {
    if (!native) {
      native = chrome.runtime.connectNative(hostName);
      native.onDisconnect.addListener(() => {
        void chrome.runtime.lastError;
        page.close();
      });
      native.onMessage.addListener((reply) => {
        if (!pending || reply?.id !== pending.id) return;
        clearTimeout(timer);
        pending = undefined;
        if (page.tabActive) port.postMessage(reply);
        if (queued) {
          const next = queued;
          queued = undefined;
          if (page.tabActive) dispatch(next);
        }
      });
    }
    pending = request;
    timer = setTimeout(page.close, 12000);
    native.postMessage(request);
  }

  port.onMessage.addListener((message) => {
    if (activePages.get(tabId) !== page || !page.tabActive || typeof message?.id !== 'string' ||
        !/^[\da-f-]{36}$/i.test(message.id) || typeof message.live !== 'boolean' ||
        typeof message.text !== 'string' || message.text.length < 1 || message.text.length > 640 ||
        /[\u0000\r\n]/.test(message.text)) return;
    const request = {id: message.id, text: message.text, live: message.live};
    if (pending) queued = request;
    else dispatch(request);
  });
}
