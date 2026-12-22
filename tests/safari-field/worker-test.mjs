import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createContext, runInContext} from 'node:vm';
import {test} from 'node:test';
import {setTimeout as delay} from 'node:timers/promises';

const worker = await readFile(new URL('../../tools/safari-field/extension/worker.js', import.meta.url), 'utf8');
const pageNonce = '30000000-1111-4111-a111-222222222222';
const lease = '40000000-1111-4111-a111-222222222222';
const requestID = '50000000-1111-4111-a111-222222222222';
const pageURL = 'https://fixture.invalid/form';

function event() {
  let callback;
  return {addListener: (listener) => { callback = listener; }, fire: (...args) => callback?.(...args)};
}

function background({result, handler} = {}) {
  const action = {onClicked: event()};
  const tabs = {onActivated: event(), onRemoved: event(), onDetached: event(), onUpdated: event()};
  const windows = {onFocusChanged: event()};
  let focusing = 8;
  let injectionDenied = false;
  tabs.get = async () => ({active: true, windowId: 8});
  windows.get = async (id) => ({id, focused: focusing === id, left: 100, top: 120, width: 900, height: 680});
  const permissions = {onRemoved: event()};
  const fromField = event();
  const onDisconnect = event();
  const commands = [];
  const native = [];
  const connections = [];
  const injected = [];
  const port = {onMessage: fromField, onDisconnect, postMessage: (message) => commands.push(message),
    disconnect: () => onDisconnect.fire()};
  const browser = {
    action, tabs, windows, permissions,
    scripting: {async executeScript(script) {
      injected.push(script);
      if (injectionDenied) throw new Error('simulated denied site access');
      return result === undefined ? [{result: {nonce: pageNonce, url: pageURL}}] : result;
    }},
    runtime: {async sendNativeMessage(name, message) {
      native.push({name, ...message});
      return handler ? handler(message) : {granted: true};
    }},
  };
  tabs.connect = (id, options) => {
    connections.push({id, ...options});
    return port;
  };
  runInContext(worker, createContext({browser, setTimeout, URL}));
  return {
    click: (id = 17) => action.onClicked.fire({active: true, id, windowId: 8}),
    fromField: (message) => fromField.fire(message),
    deactivate: () => tabs.onActivated.fire({tabId: 18, windowId: 8}),
    navigate: () => tabs.onUpdated.fire(17, {status: 'loading'}),
    switchWindow: (id) => { focusing = id; windows.onFocusChanged.fire(id); },
    denyInjection: () => { injectionDenied = true; },
    removePermission: () => permissions.onRemoved.fire(),
    commands, connections, injected, native,
  };
}

const hold = {type: 'ownership-hold', id: lease};
const legacyCheck = {id: requestID, live: true, text: '审批留成需要重新确认。'};
const open = {type: 'desktop-open', id: requestID, workflow: 'writing', selected: true, text: '合成文稿。'};
const handoff = {type: 'desktop-handoff', id: requestID};

async function waitFor(check) {
  for (let i = 0; i < 50; i++) {
    if (check()) return;
    await delay(12);
  }
  assert.fail('No background event');
}

test('uses only the clicked tab, the main frame, and its injected document nonce', async () => {
  const fixture = background();
  await fixture.click();
  assert.equal(fixture.injected[0].target.tabId, 17);
  assert.equal(fixture.injected[0].target.frameIds.join(','), '0');
  assert.equal(fixture.connections[0].frameId, 0);
  assert.equal(fixture.commands[0].nonce, pageNonce);
  assert.equal(fixture.commands[0].url, pageURL);
  assert.equal(fixture.native.length, 0);
});

test('ignores legacy live proofreading check messages', async () => {
  const fixture = background();
  await fixture.click();
  await fixture.fromField(hold);
  assert.equal(fixture.native.length, 1);
  await fixture.fromField(legacyCheck);
  assert.equal(fixture.native.length, 1);
});

test('writing relays only the authorized excerpt using the same document and lease', async (context) => {
  const fixture = background({handler(message) {
    if (message.command?.type === 'desktop-open') {
      return {pending: true, command: {type: 'desktop-offer', id: requestID}};
    }
    if (message.command?.type === 'desktop-handoff') {
      return {command: {type: 'desktop-closed', id: requestID}};
    }
    return {granted: true, pending: true};
  }});
  context.after(() => fixture.removePermission());
  await fixture.click();
  await fixture.fromField(hold);
  await fixture.fromField({...open, tabId: 999, url: pageURL});
  await waitFor(() => fixture.commands.some(({type}) => type === 'desktop-offer'));
  const native = fixture.native.find(({kind}) => kind === 'desktop');
  assert.equal(native.document, pageNonce);
  assert.equal(native.lease, lease);
  assert.deepEqual(JSON.parse(JSON.stringify(native.command)), open);
  await fixture.fromField(handoff);
  await waitFor(() => fixture.commands.some(({type}) => type === 'desktop-closed'));
});

for (const [label, invalidate] of [
  ['site permission loss', (fixture) => fixture.denyInjection()],
  ['a different Safari window', (fixture) => fixture.switchWindow(19)],
]) {
  test('a late writing result is dropped after ' + label, async () => {
    let reply;
    const fixture = background({handler(message) {
      if (message.command?.type === 'desktop-open') {
        return new Promise((resolve) => { reply = resolve; });
      }
      return {granted: true};
    }});
    await fixture.click();
    await fixture.fromField(hold);
    await fixture.fromField(open);
    await waitFor(() => reply);
    invalidate(fixture);
    reply({pending: true, command: {type: 'desktop-commit', id: requestID}});
    await waitFor(() => fixture.commands.some(({type}) => type === 'desktop-closed'));
    assert(!fixture.commands.some(({type}) => type === 'desktop-commit'));
    assert(fixture.native.some(({command}) => command?.type === 'desktop-cancel'));
  });
}

test('does not use an injection without a document proof', async () => {
  const fixture = background({result: [{result: {url: pageURL}}]});
  await fixture.click();
  assert.equal(fixture.connections.length, 0);
  assert.equal(fixture.native.length, 0);
});

test('toolbar re-click revokes the same document and navigation ends the old document', async () => {
  const fixture = background();
  await fixture.click();
  await fixture.fromField(hold);
  fixture.deactivate();
  await fixture.fromField(open);
  assert.equal(fixture.native.length, 1);
  await fixture.click();
  assert.equal(fixture.commands.filter((command) => command.type === 'enable').length, 1);
  assert.equal(fixture.native.at(-1).kind, 'revoke');
});

test('an in-flight hold reply after revocation cannot grant browser control again', async () => {
  let release;
  const fixture = background({handler(message) {
    if (message.kind === 'hold') return new Promise((resolve) => { release = resolve; });
    return {};
  }});
  await fixture.click();
  const pending = fixture.fromField(hold);
  await waitFor(() => release);
  fixture.removePermission();
  release({granted: true});
  await pending;
  assert.equal(fixture.native.at(-1).kind, 'revoke');
  assert(!fixture.commands.some(({type}) => type === 'ownership-held'));
});

test('per-origin permission removal revokes only matching origin and keeps another window active', async () => {
  const action = {onClicked: event()};
  const tabs = {onActivated: event(), onRemoved: event(), onDetached: event(), onUpdated: event()};
  const windows = {onFocusChanged: event()};
  const permissions = {onRemoved: event()};
  const native = [];
  const pages = new Map([
    [17, {windowId: 8, nonce: pageNonce, url: 'https://site-a.invalid/form', fromField: event(), onDisconnect: event(), commands: []}],
    [29, {windowId: 9, nonce: '60000000-1111-4111-a111-222222222222', url: 'https://site-b.invalid/form', fromField: event(), onDisconnect: event(), commands: []}],
  ]);
  let focusedWindow = 8;
  tabs.get = async (tabId) => ({active: true, windowId: pages.get(tabId).windowId});
  windows.get = async (id) => ({id, focused: focusedWindow === id, left: id * 100, top: 80, width: 800, height: 600});
  const browser = {
    action, tabs, windows, permissions,
    scripting: {async executeScript({target: {tabId}}) {
      const entry = pages.get(tabId);
      return [{result: {nonce: entry.nonce, url: entry.url}}];
    }},
    runtime: {async sendNativeMessage(name, message) {
      native.push({name, ...message});
      return {granted: true};
    }},
  };
  tabs.connect = (id) => {
    const entry = pages.get(id);
    return {
      onMessage: entry.fromField,
      onDisconnect: entry.onDisconnect,
      postMessage: (message) => entry.commands.push(message),
      disconnect: () => { entry.disconnected = true; entry.onDisconnect.fire(); },
    };
  };
  runInContext(worker, createContext({browser, setTimeout, URL}));
  await action.onClicked.fire({active: true, id: 17, windowId: 8});
  await pages.get(17).fromField.fire({type: 'ownership-hold', id: lease});
  focusedWindow = 9;
  windows.onFocusChanged.fire(9);
  await action.onClicked.fire({active: true, id: 29, windowId: 9});
  const leaseB = '70000000-1111-4111-a111-222222222222';
  await pages.get(29).fromField.fire({type: 'ownership-hold', id: leaseB});
  permissions.onRemoved.fire({origins: ['https://site-a.invalid/*']});
  assert.equal(pages.get(17).disconnected, true);
  assert.equal(pages.get(29).disconnected, undefined);
  assert(native.some((m) => m.kind === 'revoke' && m.id === lease));
  assert(!native.some((m) => m.kind === 'revoke' && m.id === leaseB));
});

test('port-scoped origin revocation and API permission removal handle separate windows accurately', async () => {
  const action = {onClicked: event()};
  const tabs = {onActivated: event(), onRemoved: event(), onDetached: event(), onUpdated: event()};
  const windows = {onFocusChanged: event()};
  const permissions = {onRemoved: event()};
  const native = [];
  const pages = new Map([
    [17, {windowId: 8, nonce: pageNonce, url: 'http://127.0.0.1:8080/a', fromField: event(), onDisconnect: event(), commands: []}],
    [29, {windowId: 9, nonce: '60000000-1111-4111-a111-222222222222', url: 'http://127.0.0.1:9090/b', fromField: event(), onDisconnect: event(), commands: []}],
  ]);
  let focusedWindow = 8;
  tabs.get = async (tabId) => ({active: true, windowId: pages.get(tabId).windowId});
  windows.get = async (id) => ({id, focused: focusedWindow === id, left: id * 100, top: 80, width: 800, height: 600});
  const browser = {
    action, tabs, windows, permissions,
    scripting: {async executeScript({target: {tabId}}) {
      const entry = pages.get(tabId);
      return [{result: {nonce: entry.nonce, url: entry.url}}];
    }},
    runtime: {async sendNativeMessage(name, message) {
      native.push({name, ...message});
      return {granted: true};
    }},
  };
  tabs.connect = (id) => {
    const entry = pages.get(id);
    return {
      onMessage: entry.fromField,
      onDisconnect: entry.onDisconnect,
      postMessage: (message) => entry.commands.push(message),
      disconnect: () => { entry.disconnected = true; entry.onDisconnect.fire(); },
    };
  };
  runInContext(worker, createContext({browser, setTimeout, URL}));
  await action.onClicked.fire({active: true, id: 17, windowId: 8});
  await pages.get(17).fromField.fire({type: 'ownership-hold', id: lease});
  focusedWindow = 9;
  windows.onFocusChanged.fire(9);
  await action.onClicked.fire({active: true, id: 29, windowId: 9});
  const leaseB = '70000000-1111-4111-a111-222222222222';
  await pages.get(29).fromField.fire({type: 'ownership-hold', id: leaseB});
  permissions.onRemoved.fire({permissions: ['tabs']});
  assert.equal(pages.get(17).disconnected, undefined);
  assert.equal(pages.get(29).disconnected, undefined);
  permissions.onRemoved.fire({origins: ['http://127.0.0.1:8080/*']});
  assert.equal(pages.get(17).disconnected, true);
  assert.equal(pages.get(29).disconnected, undefined);
  permissions.onRemoved.fire({permissions: ['scripting']});
  assert.equal(pages.get(29).disconnected, true);
  assert(native.some((m) => m.kind === 'revoke' && m.id === leaseB));
});

test('late granted hold after window switch is immediately yielded on native bridge', async () => {
  let releaseHold;
  const fixture = background({handler(message) {
    if (message.kind === 'hold') return new Promise((resolve) => { releaseHold = resolve; });
    return {};
  }});
  await fixture.click();
  const pending = fixture.fromField(hold);
  await waitFor(() => releaseHold);
  fixture.switchWindow(19);
  releaseHold({granted: true});
  await pending;
  assert(!fixture.commands.some(({type}) => type === 'ownership-held'));
  assert(fixture.native.some((m) => m.kind === 'yield' && m.id === lease));
});

test('desktop-prepare with invalid mode for caret-only session is rejected', async () => {
  const caretOpen = {type: 'desktop-open', id: requestID, workflow: 'writing', selected: false, text: ''};
  const fixture = background({handler(message) {
    if (message.command?.type === 'desktop-open') {
      return {pending: true, command: {type: 'desktop-offer', id: requestID}};
    }
    if (message.command?.type === 'desktop-handoff') {
      return {pending: true, command: {type: 'desktop-prepare', id: requestID, mode: 'r', text: '不应该替换'}};
    }
    return {granted: true};
  }});
  await fixture.click();
  await fixture.fromField(hold);
  await fixture.fromField(caretOpen);
  await waitFor(() => fixture.commands.some(({type}) => type === 'desktop-offer'));
  await fixture.fromField(handoff);
  await waitFor(() => fixture.commands.some(({type}) => type === 'desktop-closed'));
  assert(!fixture.commands.some(({type}) => type === 'desktop-prepare'));
  assert(fixture.native.some(({command}) => command?.type === 'desktop-cancel'));
});
