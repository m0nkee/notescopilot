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
const check = {id: requestID, live: true, text: '审批留成需要重新确认。'};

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

const open = {type: 'desktop-open', id: requestID, workflow: 'writing', selected: true, text: '合成文稿。'};
const handoff = {type: 'desktop-handoff', id: requestID};

async function waitFor(check) {
  for (let i = 0; i < 50; i++) {
    if (check()) return;
    await delay(12);
  }
  assert.fail('No background event');
}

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

test('requires a native lease, sends only bounded excerpts, and excludes other message kinds', async () => {
  const fixture = background();
  await fixture.click();
  await fixture.fromField(check);
  assert.equal(fixture.native.length, 0);
  await fixture.fromField(hold);
  await fixture.fromField({...check, text: '字'.repeat(641)});
  await fixture.fromField({...check, text: '文\n字'});
  await fixture.fromField({...check, type: 'desktop-open'});
  await fixture.fromField({...check, url: pageURL, profile: 'untrusted'});
  assert.deepEqual(Object.keys(fixture.native[1]).sort(), ['document', 'id', 'kind', 'lease', 'live', 'name', 'text']);
  assert.equal(fixture.native[1].document, pageNonce);
  assert.equal(fixture.native[1].lease, lease);
  assert.equal(fixture.native.length, 2);
});

test('toolbar re-click revokes the same document; inactive tabs cannot analyze', async () => {
  const fixture = background();
  await fixture.click();
  await fixture.fromField(hold);
  fixture.deactivate();
  await fixture.fromField(check);
  assert.equal(fixture.native.length, 1);
  await fixture.click();
  assert.equal(fixture.commands.filter((command) => command.type === 'enable').length, 1);
  assert.equal(fixture.native.at(-1).kind, 'revoke');
});

test('permission removal drops a pending reply and revokes the exact lease', async () => {
  let release;
  const fixture = background({
    handler(message) {
      if (message.kind === 'check') return new Promise((resolve) => { release = resolve; });
      return {granted: true};
    },
  });
  await fixture.click();
  await fixture.fromField(hold);
  const pending = fixture.fromField(check);
  fixture.removePermission();
  release({edit: {start: 2, end: 3, original: '留', replacement: '流'}});
  await pending;
  assert.equal(fixture.commands.some(({id}) => id === requestID), false);
  assert.equal(fixture.native.at(-1).kind, 'revoke');
  assert.equal(fixture.native.at(-1).id, lease);
});

test('polls only the current document and lease without sending text again', async () => {
  const fixture = background({handler(message) {
    if (message.kind === 'check') return {pending: true};
    if (message.kind === 'poll') return {edit: {start: 2, end: 4, original: '留成', replacement: '流程'}};
    return {granted: true};
  }});
  await fixture.click();
  await fixture.fromField(hold);
  await fixture.fromField(check);
  const poll = fixture.native.at(-1);
  assert.equal(poll.kind, 'poll');
  assert.equal(poll.id, requestID);
  assert.equal(poll.lease, lease);
  assert.equal(poll.document, pageNonce);
  assert.equal(poll.text, undefined);
  assert.equal(fixture.commands.at(-1).edit.replacement, '流程');
});

test('field attribution goes only to the native lease, and navigation ends the old document', async () => {
  const fixture = background();
  await fixture.click();
  await fixture.fromField({...hold, fieldID: 'draft', pageURL: 'https://untrusted.invalid'});
  const field = fixture.native[0].field;
  assert.equal(field.pageURL, pageURL);
  assert.equal(field.id, 'draft');
  assert.deepEqual(JSON.parse(JSON.stringify(field.windowFrame)), {x: 100, y: 120, width: 900, height: 680});
  fixture.navigate();
  assert.equal(fixture.native.at(-1).kind, 'yield');
  assert.equal(fixture.native.at(-1).document, pageNonce);
  await fixture.fromField(check);
  assert.equal(fixture.native.filter(({kind}) => kind === 'check').length, 0);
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
  const pending = fixture.fromField({...hold, fieldID: 'draft'});
  await waitFor(() => releaseHold);
  fixture.switchWindow(19);
  releaseHold({granted: true});
  await pending;
  assert(!fixture.commands.some(({type}) => type === 'ownership-held'));
  assert(fixture.native.some((m) => m.kind === 'yield' && m.id === lease));
});

test('desktop-prepare with invalid mode for caret-only session is rejected', async () => {
  const caretOpen = {type: 'desktop-open', id: requestID, workflow: 'writing', selected: false, text: ''};
  let phase = 0;
  const fixture = background({handler(message) {
    if (message.command?.type === 'desktop-open') {
      phase = 1;
      return {pending: true, command: {type: 'desktop-offer', id: requestID}};
    }
    if (message.command?.type === 'desktop-handoff') {
      phase = 2;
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
