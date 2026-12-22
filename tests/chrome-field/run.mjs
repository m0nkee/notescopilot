import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdir, mkdtemp, readFile, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as delay } from 'node:timers/promises';

const [chromeBin, appBin, evidenceDir] = process.argv.slice(2).map((path) => resolve(path));
assert(chromeBin && appBin && evidenceDir, 'Pass Chrome binary, NotesCopilot fixture binary, and evidence directory.');
const profile = await mkdtemp(`${evidenceDir}/profile-`);
const logs = await mkdtemp(`${evidenceDir}/run-`);
const fixture = await readFile(new URL('./fixture.html', import.meta.url));
const extension = fileURLToPath(new URL('../../tools/chrome-field/extension', import.meta.url));
const quote = (value) => `'${value.replaceAll("'", "'\\''")}'`;

const writingRequests = [];
const server = createServer(async (request, response) => {
  if (request.method === 'POST' && request.url === '/v1/chat/completions') {
    try {
      assert(!request.headers.authorization);
      const chunks = [];
      for await (const chunk of request) chunks.push(chunk);
      const body = JSON.parse(Buffer.concat(chunks));
      assert.equal(body.model, 'deterministic-writing-fixture');
      assert.equal(body.stream, false);
      writingRequests.push(body.messages.slice(1));
      const prompt = body.messages.at(-1).content;
      if (prompt.includes('delayed fixture reply')) await delay(900);
      const content = prompt.includes('short follow-up') ? '追问后的第二稿。'
        : prompt.includes('standalone fixture') ? '从光标起草。\n第二行。' : '普通写作初稿。';
      response.writeHead(200, {'Content-Type': 'application/json'}).end(JSON.stringify({
        choices: [{message: {role: 'assistant', content}}],
      }));
    } catch {
      response.writeHead(400).end();
    }
    return;
  }
  if (!['/field', '/other-document'].includes(request.url)) { response.writeHead(404).end(); return; }
  response.writeHead(200, {'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store'}).end(fixture);
});
await new Promise((ready) => server.listen(0, '127.0.0.1', ready));
const origin = `http://127.0.0.1:${server.address().port}`;
const chrome = spawn(chromeBin, [
  '--headless', '--window-size=1100,900', '--remote-debugging-pipe', '--enable-unsafe-extension-debugging',
  '--disable-gpu', '--enable-logging=stderr',
  '--disable-background-timer-throttling', '--disable-renderer-backgrounding', '--disable-backgrounding-occluded-windows',
  '--no-first-run', '--no-default-browser-check', '--disable-background-networking', '--disable-component-update',
  '--proxy-server=http://127.0.0.1:9', '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
  `--user-data-dir=${profile}`, 'about:blank',
], {stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe']});

const log = [];
function record(event, data) {
  const entry = {event, observedMs: Date.now(), ...data};
  console.log(JSON.stringify(entry));
  log.push(entry);
}
let stderr = '';
chrome.stderr.setEncoding('utf8').on('data', (chunk) => { stderr += chunk; });
let sequence = 0;
let buffer = '';
const pending = new Map();
const notifications = [];
const exited = new Promise((done) => chrome.once('exit', (code, signal) => {
  for (const waiter of pending.values()) waiter.reject(new Error('Chrome exited'));
  done({code, signal});
}));
chrome.stdio[4].setEncoding('utf8').on('data', (chunk) => {
  buffer += chunk;
  let end;
  while ((end = buffer.indexOf('\0')) >= 0) {
    const reply = JSON.parse(buffer.slice(0, end));
    buffer = buffer.slice(end + 1);
    const waiter = pending.get(reply.id);
    if (waiter) reply.error ? waiter.reject(new Error(JSON.stringify(reply.error))) : waiter.resolve(reply.result);
    else if (reply.method?.startsWith('Runtime.')) notifications.push(reply);
  }
});
function send(method, params = {}, sessionId) {
  const id = ++sequence;
  return new Promise((resolveReply, rejectReply) => {
    const timer = setTimeout(() => rejectReply(new Error(`Timed out: ${method}`)), 8000);
    const end = (callback, value) => { clearTimeout(timer); pending.delete(id); callback(value); };
    pending.set(id, {resolve: (r) => end(resolveReply, r), reject: (e) => end(rejectReply, e)});
    chrome.stdio[3].write(`${JSON.stringify({id, method, params, sessionId})}\0`, (error) => {
      if (error) end(rejectReply, error);
    });
  });
}

async function until(check, label, duration = 9000) {
  const end = Date.now() + duration;
  do {
    const value = await check();
    if (value) return value;
    await delay(35);
  } while (Date.now() < end);
  throw new Error(`Timed out: ${label}`);
}

const sentence = '审批留成需要重新确认。';
const single = `前。${sentence}后。`;
const multi = `前。\n${sentence}\n后。`;
const firstDraft = '普通写作初稿。';
function nativeProcessRunning(pid) {
  try {
    const state = execFileSync('/bin/ps', ['-o', 'state=', '-p', String(pid)], {encoding: 'utf8'}).trim();
    return !!state && !state.startsWith('Z');
  } catch { return false; }
}

const cases = [];
async function check(name, body) {
  try {
    const details = await body();
    record('case', {name, passed: true, ...details});
    cases.push(true);
  } catch (error) {
    record('case', {name, passed: false, error: error.stack});
    cases.push(false);
    throw error;
  }
}

try {
  const browser = await send('Browser.getVersion');
  record('browser', {product: browser.product, pid: chrome.pid, profile, logs});
  const {id} = await send('Extensions.loadUnpacked', {path: extension});
  const extensionOrigin = `chrome-extension://${id}/`;
  await mkdir(`${profile}/NativeMessagingHosts`, {mode: 0o700, recursive: true});
  const host = `${logs}/native-host`;
  const privateHome = `${logs}/native-home`;
  await mkdir(privateHome, {mode: 0o700, recursive: true});
  await writeFile(host,
    `#!/bin/sh\n` +
    `export NC_CHROME_FIELD_FIXTURE=${quote(logs)} NC_CHROME_FIELD_LANE=writing\n` +
    `export CFFIXED_USER_HOME=${quote(privateHome)} HOME=${quote(privateHome)}\n` +
    `export NC_CHROME_WRITING_TEST_ENDPOINT=${quote(origin)}\n` +
    `exec ${quote(appBin)} --chrome-field-host ${quote(extensionOrigin)} "$@"\n`, {mode: 0o700});
  await writeFile(`${profile}/NativeMessagingHosts/com.notescopilot.chrome_field.json`, JSON.stringify({
    name: 'com.notescopilot.chrome_field', description: 'NotesCopilot isolated writing test bridge',
    path: host, type: 'stdio', allowed_origins: [extensionOrigin],
  }), {mode: 0o600});

  const {targetInfos} = await send('Target.getTargets');
  const targetId = targetInfos.find((target) => target.type === 'page').targetId;
  const {sessionId} = await send('Target.attachToTarget', {targetId, flatten: true});
  const page = (method, params) => send(method, params, sessionId);
  await page('Runtime.enable');
  const read = async (expression, contextId) => {
    const {result, exceptionDetails} = await page('Runtime.evaluate', {expression, contextId, returnByValue: true});
    assert(!exceptionDetails, result.description);
    return result.value;
  };
  await page('Page.navigate', {url: `${origin}/field`});
  await until(() => read('document.title === "NotesCopilot Chrome Field Fixture"'), 'fixture loaded');
  const {targetInfos: tabs} = await send('Target.getTargets', {filter: [{type: 'tab'}, {exclude: true}]});
  const toolbarTarget = tabs[0].targetId;

  const pressed = async (key, code, windowsVirtualKeyCode, modifiers = 0, commands, char) => {
    const params = {key, code, windowsVirtualKeyCode, modifiers};
    await page('Input.dispatchKeyEvent', {type: char ? 'keyDown' : 'rawKeyDown', ...params, commands, text: char});
    await page('Input.dispatchKeyEvent', {type: 'keyUp', ...params});
  };
  const chord = (key) => pressed(key, `Key${key}`, key.charCodeAt(0), 10);
  const tab = () => pressed('Tab', 'Tab', 9);
  const undo = () => pressed('z', 'KeyZ', 90, 4, ['undo']);
  const left = () => pressed('ArrowLeft', 'ArrowLeft', 37);
  const right = (shift = false) => pressed('ArrowRight', 'ArrowRight', 39, shift ? 8 : 0);
  const lineStart = () => pressed('Home', 'Home', 36, 0, ['moveToBeginningOfLine']);
  const status = (field) => read(`(() => {const el = document.getElementById(${JSON.stringify(field)}); return {
    value: el.value, start: el.selectionStart, end: el.selectionEnd, focus: document.activeElement.id,
    marker: !!document.querySelector('.notescopilot-chrome-suggestion'),
    underline: !!document.querySelector('.notescopilot-chrome-underline'),
    state: !!document.querySelector('.notescopilot-chrome-state'),
    activity: activity.slice()
  };})()`);
  const hover = async (selector, click = false) => {
    const [x, y] = await read(`(() => {const r = document.getElementById(${JSON.stringify(selector)}).getBoundingClientRect(); return [r.left + 8, r.top + 10];})()`);
    await page('Input.dispatchMouseEvent', {type: 'mouseMoved', x, y});
    if (click) {
      await page('Input.dispatchMouseEvent', {type: 'mousePressed', x, y, button: 'left', clickCount: 1});
      await page('Input.dispatchMouseEvent', {type: 'mouseReleased', x, y, button: 'left', clickCount: 1});
    }
  };
  const caret = async (field, start, end = start) => {
    await hover(field, true);
    await lineStart();
    if (field === 'multi' && start >= 3) {
      await pressed('ArrowDown', 'ArrowDown', 40);
      await lineStart();
      for (let i = 3; i < start; i++) await right();
    } else {
      for (let i = 0; i < start; i++) await right();
    }
    for (let i = start; i < end; i++) await right(true);
    const observed = await status(field);
    assert.deepEqual([observed.focus, observed.start, observed.end], [field, start, end]);
  };
  const trustedEdits = (before, after) => after.activity.slice(before.activity.length)
    .filter((event) => event.type === 'input' && event.trusted).map((event) => [event.target, event.inputType]);

  await until(async () => {
    const {targetInfos: all} = await send('Target.getTargets');
    return all.some((t) => t.type === 'service_worker' && t.url.startsWith(extensionOrigin));
  }, 'extension service worker ready', 10000);
  await caret('single', 2);
  await delay(150);
  await send('Target.activateTarget', {targetId: toolbarTarget});
  await send('Extensions.triggerAction', {id, targetId: toolbarTarget});
  const extensionContext = await until(async () => {
    for (const item of [...notifications].reverse()) {
      const context = item.params?.context;
      if (item.sessionId !== sessionId || item.method !== 'Runtime.executionContextCreated' ||
          context.origin !== extensionOrigin.slice(0, -1)) continue;
      if (await read('globalThis.notesCopilotFieldListener?.active', context.id).catch(() => false)) return context;
    }
  }, 'extension page authorization', 18000).catch((error) => {
    console.error('NOTIFICATIONS:', JSON.stringify(notifications.map((n) => ({m: n.method, s: n.sessionId, o: n.params?.context?.origin}))));
    console.error('CHROME STDERR TAIL:', stderr.slice(-1500));
    throw error;
  });

  const panels = async () => (await readFile(`${logs}/writing-panels.jsonl`, 'utf8').catch(() => ''))
    .trim().split('\n').filter(Boolean).map((entry) => JSON.parse(entry));
  const actions = async () => (await readFile(`${logs}/writing-actions.log`, 'utf8').catch(() => ''))
    .trim().split('\n').filter(Boolean);
  let authorized;
  let step = 0;
  const open = async (field, start, end = start) => {
    await caret(field, start, end);
    if (authorized !== field) { await chord('E'); authorized = field; }
    await until(() => read('globalThis.notesCopilotFieldListener?.fieldOwned', extensionContext.id), 'field lease');
    const seen = (await panels()).length;
    const beforeRequests = writingRequests.length;
    await chord('U');
    const menu = await until(async () => (await panels()).slice(seen).find((p) => p.phase === 'menu'), 'native writing menu');
    assert.equal(menu.visible, false);
    assert.equal(writingRequests.length, beforeRequests);
    return menu;
  };
  const act = async (panel, command) => {
    const seq = `s${++step}`;
    const before = (await actions()).length;
    await writeFile(`${logs}/${panel.id}.writing`, JSON.stringify({...command, sequence: seq}), {mode: 0o600});
    const line = await until(async () => (await actions()).slice(before).find((l) => l.includes(` ${seq} `)), `action ${seq}`);
    return {handled: line.endsWith(' true')};
  };
  const phase = (id, name, predicate = () => true) => until(async () =>
    (await panels()).findLast((p) => p.id === id && p.phase === name && predicate(p)), `panel ${name}`);
  const verify = async (panel, field, key, expected, original, segments = 1) => {
    const before = await status(field);
    assert.equal((await act(panel, {key})).handled, true);
    await until(async () => (await status(field)).value === expected, 'writeback reached field');
    await until(() => !nativeProcessRunning(panel.pid), 'native writing session exited');
    const after = await status(field);
    assert.deepEqual(trustedEdits(before, after), Array.from({length: segments}, () => [field, 'insertText']));
    await undo();
    const reverted = await status(field);
    assert.equal(reverted.value, original);
    assert.deepEqual(trustedEdits(after, reverted), [[field, 'historyUndo']]);
    return {after: after.value, reverted: reverted.value};
  };

  await check('typing and hover never auto-check, draw underlines, or intercept native Tab', async () => {
    await caret('single', 2);
    await chord('E');
    authorized = 'single';
    await until(() => read('globalThis.notesCopilotFieldListener?.fieldOwned', extensionContext.id), 'field lease');
    await delay(300);
    const before = await status('single');
    assert.equal(before.marker, false);
    assert.equal(before.underline, false);
    assert.equal(before.state, false);
    await tab();
    const after = await status('single');
    assert.equal(after.focus, 'multi');
    assert.equal(after.value, single);
    assert.deepEqual(trustedEdits(before, after), []);
  });

  await check('ordinary native quick action, edited review, exact R, and single native undo', async () => {
    const menu = await open('single', 2, 2 + sentence.length);
    assert.equal((await act(menu, {key: 'r'})).handled, true);
    const result = await phase(menu.id, 'review', (p) => p.result === firstDraft);
    assert(result.canReplace && result.canAppend);
    assert.equal((await act(menu, {edit: '手动修订后的普通结果。'})).handled, true);
    return verify(menu, 'single', 'r', '前。手动修订后的普通结果。后。', single);
  });

  await check('custom selection instruction, I selected-end append, and single native undo', async () => {
    const menu = await open('single', 2, 2 + sentence.length);
    assert.equal((await act(menu, {instruction: 'custom selection fixture'})).handled, true);
    await phase(menu.id, 'review', (p) => p.result === firstDraft);
    return verify(menu, 'single', 'i', `前。${sentence}${firstDraft}后。`, single);
  });

  await check('follow-up includes edited draft, A appends after textarea selection, and single native undo', async () => {
    const menu = await open('multi', 3, 3 + sentence.length);
    assert.equal((await act(menu, {key: 'r'})).handled, true);
    await phase(menu.id, 'review', (p) => p.result === firstDraft);
    assert.equal((await act(menu, {edit: '可供追问的手动修改稿。'})).handled, true);
    assert.equal((await act(menu, {key: 'f'})).handled, true);
    await phase(menu.id, 'menu', (p) => p.followUp);
    assert.equal((await act(menu, {instruction: 'short follow-up'})).handled, true);
    await phase(menu.id, 'review', (p) => p.result === '追问后的第二稿。');
    return verify(menu, 'multi', 'a', `前。\n${sentence}追问后的第二稿。\n后。`, multi);
  });

  await check('standalone caret drafting inserts multiline text at caret with single native undo', async () => {
    const menu = await open('multi', 3);
    assert.equal((await act(menu, {instruction: 'standalone fixture'})).handled, true);
    const result = await phase(menu.id, 'review', (p) => p.result === '从光标起草。\n第二行。');
    assert(result.canInsert && !result.canReplace && !result.canAppend);
    return verify(menu, 'multi', 'i', `前。\n从光标起草。\n第二行。${sentence}\n后。`, multi, 3);
  });

  await check('empty input supports standalone drafting and native undo', async () => {
    const menu = await open('draft', 0);
    assert.equal((await act(menu, {instruction: 'empty input fixture'})).handled, true);
    await phase(menu.id, 'review', (p) => p.result === firstDraft);
    return verify(menu, 'draft', 'i', firstDraft, '');
  });

  await check('reselection, IME composition, and silent page change cancel writing cleanly', async () => {
    const original = await open('single', 2, 2 + sentence.length);
    assert.equal((await act(original, {key: 'r'})).handled, true);
    await phase(original.id, 'review', (p) => p.result === firstDraft);
    await left();
    await until(() => !nativeProcessRunning(original.pid), 'reselection closed session');

    await caret('single', 2);
    const count = (await panels()).length;
    await page('Input.imeSetComposition', {text: 'x', selectionStart: 1, selectionEnd: 1});
    await chord('U');
    assert.equal((await panels()).length, count);
    await page('Input.imeSetComposition', {text: '', selectionStart: 0, selectionEnd: 0});

    const delayed = await open('single', 2, 2 + sentence.length);
    const beforeCount = writingRequests.length;
    assert.equal((await act(delayed, {instruction: 'delayed fixture reply'})).handled, true);
    await until(() => writingRequests.length > beforeCount, 'delayed request started');
    await read('document.querySelector("#single").value = "站点更新。"');
    await until(() => !nativeProcessRunning(delayed.pid), 'page mutation cancelled writing');
    await delay(950);
    assert.equal((await status('single')).value, '站点更新。');
  });

  record('summary', {passed: cases.filter(Boolean).length, total: cases.length});
  assert(cases.every(Boolean));
} finally {
  try { await send('Browser.close'); } catch {}
  await Promise.race([exited, delay(4000).then(() => chrome.kill('SIGKILL'))]);
  await new Promise((done) => server.close(done));
}
