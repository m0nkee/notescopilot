import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdir, mkdtemp, readFile, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as delay } from 'node:timers/promises';

const [chromeBin, appBin, modelDir, evidenceDir] = process.argv.slice(2).map((path) => resolve(path));
assert(chromeBin && appBin && modelDir && evidenceDir, 'Pass Chrome binary, NotesCopilot binary, model directory and evidence directory.');
const profile = await mkdtemp(`${evidenceDir}/profile-`);
const logs = await mkdtemp(`${evidenceDir}/run-`);
const fixture = await readFile(new URL('./fixture.html', import.meta.url));
const extension = fileURLToPath(new URL('../../tools/chrome-field/extension', import.meta.url));
const quote = (value) => `'${value.replaceAll("'", "'\\''")}'`;

const served = [];
const server = createServer((request, response) => {
  served.push(request.url);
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
  const entry = {event, ...data};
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

const pages = new Map();
async function attach(targetId, path) {
  const {sessionId} = await send('Target.attachToTarget', {targetId, flatten: true});
  const {windowId} = await send('Browser.getWindowForTarget', {targetId});
  const url = `${origin}${path}`;
  pages.set(targetId, {windowId, url});
  record('document', {targetId, sessionId, windowId, url, fixtureTitle: 'NotesCopilot Chrome Field Fixture'});
  const page = (method, params) => send(method, params, sessionId);
  await page('Runtime.enable');
  const read = async (expression, contextId) => {
    const {result, exceptionDetails} = await page('Runtime.evaluate', {expression, contextId, returnByValue: true});
    assert(!exceptionDetails, result.description);
    return result.value;
  };
  await page('Page.navigate', {url});
  await until(() => read('document.title === "NotesCopilot Chrome Field Fixture"'), 'fixture loaded');
  return {targetId, page, read, sessionId};
}

const cases = [];
async function check(name, body, required = false) {
  try {
    const details = await body();
    record('case', {name, passed: true, ...details});
    cases.push(true);
  } catch (error) {
    record('case', {name, passed: false, error: error.stack});
    cases.push(false);
    if (required) throw error;
  }
}

const sentence = '审批留成需要重新确认。';
const corrected = '审批流程需要重新确认。';
const single = `前。${sentence}后。`;
const multi = `前。\n${sentence}\n后。`;
const nativePID = async () => Number(await readFile(`${logs}/native.pid`, 'utf8').catch(() => ''));
const modelCalls = async () => (await readFile(`${logs}/model.trace`, 'utf8').catch(() => '')).split('\n')
  .filter((line) => line.includes('\tmodel-predict\tfinished count=')).length;
let pausedNative;
let pageClosed;

try {
  const browser = await send('Browser.getVersion');
  record('browser', {product: browser.product, pid: chrome.pid, profile, logs});
  const {id} = await send('Extensions.loadUnpacked', {path: extension});
  const extensionOrigin = `chrome-extension://${id}/`;
  await mkdir(`${profile}/NativeMessagingHosts`, {mode: 0o700, recursive: true});
  const host = `${logs}/native-host`;
  await writeFile(host,
    `#!/bin/sh\nprintf '%s' "$$" > ${quote(`${logs}/native.pid`)}\n` +
    `printf '%s\\n' "$#" "$1" > ${quote(`${logs}/native.argv`)}\n` +
    `export NC_INLINE_PROOFREAD_TRACE=1 NC_INLINE_PROOFREAD_TRACE_FILE=${quote(`${logs}/model.trace`)}\n` +
    `exec ${quote(appBin)} --chrome-field-host ${quote(extensionOrigin)} ${quote(modelDir)} "$@"\n`, {mode: 0o700});
  await writeFile(`${profile}/NativeMessagingHosts/com.notescopilot.chrome_field.json`, JSON.stringify({
    name: 'com.notescopilot.chrome_field', description: 'NotesCopilot isolated test bridge',
    path: host, type: 'stdio', allowed_origins: [extensionOrigin],
  }), {mode: 0o600});
  record('extension', {id, permissions: ['activeTab', 'scripting', 'nativeMessaging'], nativeRegistration: `${profile}/NativeMessagingHosts`});

  const {targetInfos} = await send('Target.getTargets');
  const {page, read, targetId, sessionId} = await attach(targetInfos.find((target) => target.type === 'page').targetId, '/field');
  const {targetInfos: tabs} = await send('Target.getTargets', {filter: [{type: 'tab'}, {exclude: true}]});
  assert.equal(tabs.length, 1);
  const toolbarTarget = tabs[0].targetId;
  record('toolbar tab', {targetId: toolbarTarget, pageTargetId: targetId});
  const pressed = async (key, code, windowsVirtualKeyCode, modifiers = 0, commands, char) => {
    const params = {key, code, windowsVirtualKeyCode, modifiers};
    await page('Input.dispatchKeyEvent', {type: char ? 'keyDown' : 'rawKeyDown', ...params, commands, text: char});
    await page('Input.dispatchKeyEvent', {type: 'keyUp', ...params});
  };
  const chord = (key) => pressed(key, `Key${key}`, key.charCodeAt(0), 10);
  const tab = () => pressed('Tab', 'Tab', 9);
  const undo = () => pressed('z', 'KeyZ', 90, 4, ['undo']);
  const left = (shift = false) => pressed('ArrowLeft', 'ArrowLeft', 37, shift ? 8 : 0);
  const right = (shift = false) => pressed('ArrowRight', 'ArrowRight', 39, shift ? 8 : 0);
  const lineStart = () => pressed('Home', 'Home', 36, 0, ['moveToBeginningOfLine']);
  const type = (key) => pressed(key, `Key${key.toUpperCase()}`, key.toUpperCase().charCodeAt(0), 0, undefined, key);
  const status = (field) => read(`(() => {const el = document.getElementById(${JSON.stringify(field)}); return {
    value: el.value, start: el.selectionStart, end: el.selectionEnd, focus: document.activeElement.id,
    marker: !!document.querySelector('.notescopilot-chrome-suggestion'), activity: activity.slice()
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
    // moveToBeginningOfLine starts at the first fixture row due to the click above.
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
  const ready = (field) => until(async () => (await status(field)).marker, `${field} real suggestion`, 12000);
  const trustedEdits = (before, after) => after.activity.slice(before.activity.length)
    .filter((event) => event.type === 'input' && event.trusted).map((event) => [event.target, event.inputType]);
  const edited = async (field, trigger, expected, original) => {
    const before = await status(field);
    await trigger();
    const written = await status(field);
    assert.equal(written.value, expected);
    assert.equal(written.focus, field);
    assert.deepEqual(trustedEdits(before, written), [[field, 'insertText']]);
    assert.equal(written.activity.filter((event) => event.type === 'submit').length, 0);
    await undo();
    const restored = await status(field);
    assert.equal(restored.value, original);
    assert.equal(restored.focus, field);
    assert.deepEqual(trustedEdits(written, restored), [[field, 'historyUndo']]);
    return {before: before.value, written: written.value, undo: restored.value, focus: field,
      selectionBefore: [before.start, before.end], selectionAfter: [written.start, written.end],
      selectionAfterUndo: [restored.start, restored.end]};
  };
  let extensionContext;
  const tabActive = () => read('globalThis.notesCopilotFieldListener?.tabActive', extensionContext.id);

  await check('page and individual field require distinct user opt-ins', async () => {
    await caret('single', 2);
    await chord('E');
    await delay(250);
    assert.equal(await nativePID(), 0);
    await send('Target.activateTarget', {targetId: toolbarTarget});
    await send('Extensions.triggerAction', {id, targetId: toolbarTarget});
    await until(async () => {
      extensionContext = notifications.find((event) => event.sessionId === sessionId && event.method === 'Runtime.executionContextCreated' &&
        event.params.context.origin === extensionOrigin.slice(0, -1))?.params.context;
      return extensionContext && await tabActive();
    }, 'page authorization handshake', 18000);
    await hover('single');
    assert.equal(await nativePID(), 0);
    assert.equal((await status('single')).value, single);
    await chord('E');
    try { await ready('single'); } catch (error) {
      record('suggestion diagnostics', {nativePID: await nativePID(), modelCalls: await modelCalls(),
        field: await read('({hover: document.querySelector("#single").matches(":hover"), focus: document.hasFocus(), visible: document.visibilityState})'),
        authorization: await read('globalThis.notesCopilotFieldListener', extensionContext.id), state: await status('single')});
      throw error;
    }
    assert(await nativePID() > 0);
    return {nativePID: await nativePID(), verifiedModelCalls: await modelCalls()};
  }, true);

  await check('input caret insert and one native undo', async () => {
    await ready('single');
    return edited('single', () => chord('I'), `前。${corrected}${sentence}后。`, single);
  });

  await check('input selected-end append and one native undo', async () => {
    await caret('single', 2, 2 + sentence.length);
    await ready('single');
    return edited('single', () => chord('I'), `前。${sentence}${corrected}后。`, single);
  });

  await check('input exact selection replacement and one native undo', async () => {
    await caret('single', 2, 2 + sentence.length);
    await ready('single');
    return edited('single', () => chord('R'), `前。${corrected}后。`, single);
  });

  await check('textarea caret insert with surrounding lines and one native undo', async () => {
    await caret('multi', 3);
    await chord('E');
    await ready('multi');
    return edited('multi', () => chord('I'), `前。\n${corrected}${sentence}\n后。`, multi);
  });

  await check('textarea selected-end append and one native undo', async () => {
    await caret('multi', 3, 3 + sentence.length);
    await ready('multi');
    return edited('multi', () => chord('I'), `前。\n${sentence}${corrected}\n后。`, multi);
  });

  await check('textarea exact selection replacement and one native undo', async () => {
    await caret('multi', 3, 3 + sentence.length);
    await ready('multi');
    return edited('multi', () => chord('R'), `前。\n${corrected}\n后。`, multi);
  });

  await check('hovered suggestion Tab is one edit, next Tab navigates', async () => {
    await caret('single', 3);
    await chord('E');
    await ready('single');
    const before = await status('single');
    await tab();
    const after = await status('single');
    assert.equal(after.value, `前。${corrected}后。`);
    assert.equal(after.focus, 'single');
    assert.deepEqual(trustedEdits(before, after), [['single', 'insertText']]);
    await tab();
    const next = await status('single');
    assert.equal(next.focus, 'multi');
    assert.deepEqual(trustedEdits(after, next), []);
    // Return without disturbing the edited field's native history.
    await pressed('Tab', 'Tab', 9, 8);
    await undo();
    assert.equal((await status('single')).value, single);
  });

  await check('textarea Tab native undo preserves prior typing and supports continued typing', async () => {
    await caret('multi', 3);
    await chord('E');
    await type('x');
    await ready('multi');
    const outcome = await edited('multi', tab, `前。\nx${corrected}\n后。`, `前。\nx${sentence}\n后。`);
    const before = await status('multi');
    await type('t');
    const after = await status('multi');
    assert.equal(after.value, before.value.slice(0, before.start) + 't' + before.value.slice(before.end));
    assert.deepEqual(trustedEdits(before, after), [['multi', 'insertText']]);
    return outcome;
  });

  await check('typing directly after a correction gets its own native undo step', async () => {
    await caret('single', 2);
    await chord('E');
    await ready('single');
    await tab();
    const correctedValue = `前。${corrected}后。`;
    const applied = await status('single');
    assert.equal(applied.value, correctedValue);
    await type('t');
    assert.equal((await status('single')).value, correctedValue.slice(0, applied.start) + 't' + correctedValue.slice(applied.end));
    await undo();
    assert.equal((await status('single')).value, correctedValue);
    await undo();
    assert.equal((await status('single')).value, single);
  });

  await check('UTF-16 spans preserve emoji and surrounding text', async () => {
    await caret('emoji', 2);
    await chord('E');
    await ready('emoji');
    return edited('emoji', tab, '前。👩🏽‍💻今天心情很好。后。', '前。👩🏽‍💻今天新情很好。后。');
  });

  await check('absent suggestion and protected fields leave native navigation and model untouched', async () => {
    await caret('clean', 0);
    await chord('E');
    const before = await status('clean');
    const calls = await modelCalls();
    await delay(280);
    await tab();
    const after = await status('clean');
    assert.equal(after.focus, 'other');
    assert.equal(after.value, before.value);
    assert.deepEqual(trustedEdits(before, after), []);
    for (const field of ['read-only', 'blocked', 'account']) {
      await hover(field, true);
      await chord('E');
      await chord('I');
      await chord('R');
      assert.equal(await read('document.activeElement.id'), field);
    }
    await delay(280);
    assert.equal(await modelCalls(), calls);
  });

  await check('under maxlength insertion refusal keeps value and selection', async () => {
    await caret('limited', 2, 2 + sentence.length);
    await chord('E');
    await ready('limited');
    const before = await status('limited');
    await chord('I');
    const after = await status('limited');
    assert.deepEqual(after, {...before, marker: false});
  });

  await check('Chrome composition permits Tab and discards earlier suggestion', async () => {
    await caret('single', 2);
    await chord('E');
    await ready('single');
    await page('Input.imeSetComposition', {text: 'x', selectionStart: 1, selectionEnd: 1});
    const before = await status('single');
    assert(before.activity.some((event) => event.type === 'compositionstart' && event.trusted));
    await tab();
    const after = await status('single');
    assert(!after.value.includes('流程'));
    assert(!after.marker);
    assert.equal(after.focus, 'multi');
    return {focus: after.focus, inputDuringTab: trustedEdits(before, after)};
  });

  await check('real pending model reply after field change is discarded', async () => {
    await caret('emoji', 2);
    const pid = await nativePID();
    assert(pid > 0);
    const calls = await modelCalls();
    process.kill(pid, 'SIGSTOP');
    pausedNative = pid;
    try {
      await chord('E');
      await delay(400);
      await hover('other', true);
      await chord('R');
    } finally {
      process.kill(pid, 'SIGCONT');
      pausedNative = undefined;
    }
    await until(async () => await modelCalls() > calls, 'native response after field switch');
    await delay(200);
    assert.equal((await status('other')).value, '其他字段。');
    assert.equal((await status('emoji')).value, '前。👩🏽‍💻今天新情很好。后。');
    assert.equal((await status('emoji')).marker, false);
  });

  await check('user reselection invalidates a real pending replacement even after restoring the same range', async () => {
    await caret('limited', 2, 2 + sentence.length);
    const pid = await nativePID();
    assert(pid > 0);
    const calls = await modelCalls();
    const before = await status('limited');
    process.kill(pid, 'SIGSTOP');
    pausedNative = pid;
    try {
      await chord('E');
      await delay(400);
      await left();
      await pressed('End', 'End', 35, 8, ['moveToEndOfLineAndModifySelection']);
      await left(true);
      await left(true);
      assert.deepEqual([(await status('limited')).start, (await status('limited')).end], [before.start, before.end]);
      await chord('R');
    } finally {
      process.kill(pid, 'SIGCONT');
      pausedNative = undefined;
    }
    await until(async () => await modelCalls() > calls, 'real reply after reselection');
    await delay(280);
    const after = await status('limited');
    assert.equal(after.value, before.value);
    assert.equal(after.marker, false);
    assert.deepEqual(trustedEdits(before, after), []);
    return {modelRequestsCompleted: await modelCalls() - calls, restoredSelection: [after.start, after.end]};
  });

  await check('another tab and another document require their own activation', async () => {
    await caret('emoji', 2);
    await chord('E');
    await ready('emoji');
    const before = await status('emoji');
    const {targetId: otherId} = await send('Target.createTarget', {url: 'about:blank'});
    const other = await attach(otherId, '/other-document');
    await send('Target.activateTarget', {targetId: otherId});
    await until(async () => await tabActive() === false, 'Chrome deactivated the original tab');
    assert.equal((await status('emoji')).marker, false);
    assert.equal(await other.read('document.querySelector(".notescopilot-chrome-suggestion")'), null);
    assert.equal(await other.read('document.querySelector("#single").value'), single);
    await send('Target.closeTarget', {targetId: otherId});
    await until(tabActive, 'Chrome reactivated the original tab');
    await chord('I');
    const reactivated = await status('emoji');
    assert.equal(reactivated.value, before.value);
    assert.deepEqual(trustedEdits(before, reactivated), []);
    await page('Page.navigate', {url: `${origin}/other-document`});
    await until(() => read('location.pathname === "/other-document" && document.title === "NotesCopilot Chrome Field Fixture"'), 'different document');
    const scope = {windowId: pages.get(targetId).windowId, url: `${origin}/other-document`};
    pages.set(targetId, scope);
    record('document navigation', {targetId, ...scope});
    await caret('single', 2);
    await chord('E');
    await chord('I');
    assert.equal((await status('single')).value, single);
    assert.deepEqual((await status('single')).activity, []);
  });

  await send('Extensions.uninstall', {id});
  process.exitCode = cases.every(Boolean) ? 0 : 1;
} catch (error) {
  process.exitCode = 1;
  record('fatal', {error: error.stack});
} finally {
  if (pausedNative) process.kill(pausedNative, 'SIGCONT');
  try {
    const open = (await send('Target.getTargets')).targetInfos.filter((t) => t.type === 'page');
    for (const {targetId} of open) await send('Target.closeTarget', {targetId});
    await until(async () => !(await send('Target.getTargets')).targetInfos.some((t) => t.type === 'page'), 'all fixture targets closed', 2500);
    pageClosed = true;
  } catch (error) {
    record('target close error', {error: error.message});
  }
  send('Browser.close').catch(() => {});
  const force = setTimeout(() => chrome.kill('SIGKILL'), 12000);
  const exit = await exited;
  clearTimeout(force);
  server.close();
  await writeFile(`${logs}/chrome.stderr`, stderr);
  let hostAlive = false;
  const pid = await nativePID();
  if (pid) { try { process.kill(pid, 0); hostAlive = true; } catch {} }
  record('cleanup', {pageClosed, browserExit: exit, nativePID: pid, nativeHostExited: !hostAlive, served, fixtureWindows: [...pages]});
  if (!pageClosed || hostAlive) process.exitCode = 1;
  await writeFile(`${logs}/report.json`, JSON.stringify(log, null, 2));
}
