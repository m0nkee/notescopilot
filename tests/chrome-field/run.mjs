import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdir, mkdtemp, readFile, unlink, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as delay } from 'node:timers/promises';

const [chromeBin, appBin, modelDir, evidenceDir] = process.argv.slice(2).map((path) => resolve(path));
assert(chromeBin && appBin && modelDir && evidenceDir, 'Pass Chrome binary, NotesCopilot binary, model directory and evidence directory.');
const lane = process.argv[6] ?? 'legacy';
assert(['legacy', 'real', 'simulated', 'wire', 'ownership', 'edge'].includes(lane));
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
const nativeTrace = async (pid) => readFile(lane === 'legacy'
  ? `${logs}/model.trace` : `${logs}/model-${pid}.trace`, 'utf8').catch(() => '');
const modelCalls = async () => (await nativeTrace(await nativePID())).split('\n')
  .filter((line) => line.includes('\tmodel-predict\tfinished count=')).length;

let pageClosed;
let remainingTabs;
let fallbackProcess;
let fallbackExit;

try {
  const browser = await send('Browser.getVersion');
  record('browser', {product: browser.product, pid: chrome.pid, profile, logs, lane});
  const {id} = lane === 'ownership' ? {} : await send('Extensions.loadUnpacked', {path: extension});
  let extensionID = id;
  let extensionOrigin = `chrome-extension://${extensionID}/`;
  async function register() {
    extensionOrigin = `chrome-extension://${extensionID}/`;
    await mkdir(`${profile}/NativeMessagingHosts`, {mode: 0o700, recursive: true});
    const host = `${logs}/native-host`;
    const privateHome = `${logs}/native-home`;
    await mkdir(privateHome, {mode: 0o700, recursive: true});
    await writeFile(host,
      `#!/bin/sh\nprintf '%s' "$$" > ${quote(`${logs}/native.pid`)}\n` +
      `printf '%s %s\\n' "$$" "$PPID" >> ${quote(`${logs}/native-processes`)}\n` +
      `export NC_CHROME_FIELD_FIXTURE=${quote(logs)} NC_CHROME_FIELD_LANE=${quote(lane)}\n` +
      `export CFFIXED_USER_HOME=${quote(privateHome)} HOME=${quote(privateHome)}\n` +
      `printf '%s\\n' "$#" "$1" > ${quote(`${logs}/native.argv`)}\n` +
      `export NC_INLINE_PROOFREAD_TRACE=1 NC_INLINE_PROOFREAD_TRACE_FILE=${quote(`${logs}/model`)}${lane === 'legacy' ? '' : '-$$'}.trace\n` +
      (['wire', 'legacy'].includes(lane)
        ? `exec ${quote(process.execPath)} ${quote(fileURLToPath(new URL(lane === 'wire' ? './WireFixture.mjs' : './ReplyRelay.mjs', import.meta.url)))} `
        : 'exec ') +
      `${quote(appBin)} --chrome-field-host ${quote(extensionOrigin)} ${quote(modelDir)} "$@"\n`, {mode: 0o700});
    await writeFile(`${profile}/NativeMessagingHosts/com.notescopilot.chrome_field.json`, JSON.stringify({
      name: 'com.notescopilot.chrome_field', description: 'NotesCopilot isolated test bridge',
      path: host, type: 'stdio', allowed_origins: [extensionOrigin],
    }), {mode: 0o600});
  }
  if (extensionID) await register();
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

  if (lane === 'ownership') await ownershipChecks();
  else await check('page and individual field require distinct user opt-ins', async () => {
    await caret('single', 2);
    await chord('E');
    if (lane !== 'legacy') await chord('Y');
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
    if (lane !== 'legacy') {
      await chord('Y');
      await delay(250);
    }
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

  async function ownershipChecks() {
    const fixtureBin = process.env.NC_CHROME_OWNERSHIP_DESKTOP;
    assert(fixtureBin, 'Set NC_CHROME_OWNERSHIP_DESKTOP to the isolated DesktopFixture executable.');
    const privateHome = `${logs}/native-home`;
    await mkdir(privateHome, {mode: 0o700, recursive: true});
    const fixtureLog = `${logs}/desktop-in`;
    const setFocus = (key, text = '', permit = 'allow') => writeFile(fixtureLog, [key, text, permit].join('\t'));
    const readFocus = async () => JSON.parse(await readFile(`${logs}/desktop-out`, 'utf8').catch(() => '{}'));
    const waitFocus = async (key, allowed, result) => until(async () => {
      const state = await readFocus();
      return state.focus === key && state.allowed === allowed && (result === undefined || result === state.draft) && state;
    }, `desktop ${key} allowed=${allowed}`, 15000);
    const launchDesktop = () => {
      fallbackProcess = spawn(fixtureBin, ['--ownership-desktop', String(chrome.pid), logs, modelDir], {
        env: {...process.env, CFFIXED_USER_HOME: privateHome, HOME: privateHome}, stdio: 'ignore',
      });
      fallbackExit = new Promise((done) => fallbackProcess.once('exit', (code, signal) => done({code, signal})));
      record('desktop process', {pid: fallbackProcess.pid, focusProvider: 'synthetic AX identity'});
    };
    launchDesktop();
    const nudge = async () => {
      const [x, y] = await read(`(() => {
        const r = document.querySelector('#single').getBoundingClientRect();
        return [r.left + 18, r.top + 10];
      })()`);
      await page('Input.dispatchMouseEvent', {type: 'mouseMoved', x, y});
    };
    const activate = async () => {
      await send('Target.activateTarget', {targetId: toolbarTarget});
      await send('Extensions.triggerAction', {id: extensionID, targetId: toolbarTarget});
    };
    const currentlyActive = async () => {
      const context = notifications.findLast((e) => e.sessionId === sessionId && e.method === 'Runtime.executionContextCreated' &&
        e.params.context.origin === extensionOrigin.slice(0, -1))?.params.context;
      return context && await read('globalThis.notesCopilotFieldListener?.active', context.id).catch(() => false);
    };
    await check('no extension and an allowed focused editor retain desktop inference', async () => {
      await caret('single', 2);
      const probe = process.env.NC_CHROME_AX_PROBE;
      if (probe) record('real AX probe', {output: execFileSync(probe, [String(chrome.pid)], {encoding: 'utf8'})});
      await setFocus('doc1.single', sentence);
      const state = await waitFocus('doc1.single', true, corrected);
      assert.equal(await nativePID(), 0);
      return state;
    }, true);
    await check('installed extension without field opt-in leaves desktop suggestions available', async () => {
      ({id: extensionID} = await send('Extensions.loadUnpacked', {path: extension}));
      await register();
      await page('Page.navigate', {url: `${origin}/other-document`});
      await until(() => read('location.pathname === "/other-document"'), 'first document after extension load');
      await caret('single', 2);
      await delay(350);
      await activate();
      await until(currentlyActive, 'extension page authorized', 18000);
      assert.equal(await nativePID(), 0);
      assert.equal((await readFocus()).draft, corrected);
    }, true);
    await check('field opt-in hands ownership to the real browser host before showing its suggestion', async () => {
      await chord('E');
      await nudge();
      await ready('single');
      const state = await waitFocus('doc1.single', false, '');
      assert.equal(state.extension, true);
      return edited('single', tab, `前。${corrected}后。`, single);
    }, true);
    await check('blur to another field restores the desktop without reusing the browser result', async () => {
      await caret('multi', 3);
      await setFocus('doc1.multi', sentence);
      const state = await waitFocus('doc1.multi', true, corrected);
      assert.equal((await status('multi')).marker, false);
      return state;
    });
    await check('explicit browser field revocation does not fall back on that field; another field can still check', async () => {
      await setFocus('doc1.single', sentence);
      await caret('single', 2);
      await ready('single');
      await waitFocus('doc1.single', false, '');
      await chord('E');
      await until(async () => (await readFocus()).revoked, 'native revocation received by desktop');
      await waitFocus('doc1.single', false, '');
      await caret('multi', 3);
      await setFocus('doc1.multi', sentence);
      await waitFocus('doc1.multi', true, corrected);
      await setFocus('doc1.single', sentence);
      await caret('single', 2);
      const state = await waitFocus('doc1.single', false, '');
      assert.equal((await status('single')).marker, false);
      return state;
    });
    await check('host failure expires ownership and does not replay its candidate', async () => {
      await chord('E');
      await nudge();
      await ready('single');
      await waitFocus('doc1.single', false, '');
      const pid = await nativePID();
      process.kill(pid, 'SIGKILL');
      await until(async () => !await currentlyActive(), 'native messaging disconnected');
      const after = await waitFocus('doc1.single', true, corrected);
      await tab();
      assert.equal((await status('single')).value, single);
      return after;
    });
    await check('an unresponsive host loses authorization and cannot reuse its candidate after restart', async () => {
      await caret('single', 2);
      await activate();
      await until(currentlyActive, 'reauthorized document');
      await chord('E');
      await nudge();
      await ready('single');
      const oldPID = await nativePID();
      await waitFocus('doc1.single', false, '');
      process.kill(oldPID, 'SIGSTOP');
      try {
        await until(async () => !(await status('single')).marker, 'expired browser candidate removed');
        await until(async () => !await currentlyActive(), 'unanswered ownership heartbeat disconnected');
        await tab();
        assert.equal((await status('single')).value, single);
        assert.equal((await status('single')).focus, 'multi');
      } finally {
        try { process.kill(oldPID, 'SIGCONT'); } catch (error) { if (error.code !== 'ESRCH') throw error; }
      }
      await setFocus('doc1.multi', sentence);
      await waitFocus('doc1.multi', true, corrected);
      await caret('single', 2);
      await setFocus('doc1.single', sentence);
      await activate();
      await until(currentlyActive, 'explicitly reauthorized after timeout');
      await chord('E');
      await nudge();
      await ready('single');
      const newPID = await nativePID();
      assert.notEqual(oldPID, newPID);
      await waitFocus('doc1.single', false, '');
      return {oldPID, newPID};
    });

    await check('scope or privacy denial cannot plan a fallback check', async () => {
      const before = (await readFocus()).checks;
      await setFocus('doc1.password', sentence, 'deny');
      const state = await waitFocus('doc1.password', false, '');
      assert.equal(state.checks, before);
    });
    await check('a new document receives no old approval or Chrome candidate', async () => {
      await page('Page.navigate', {url: `${origin}/field`});
      await until(() => read('location.pathname === "/field"'), 'second fixture document');
      await caret('single', 2);
      await setFocus('doc2.single', sentence);
      const state = await waitFocus('doc2.single', true, corrected);
      assert.equal((await status('single')).marker, false);
      return state;
    });
  }

  async function desktopChecks() {
    const toolbar = () => send('Extensions.triggerAction', {id, targetId: toolbarTarget});
    const panels = async () => (await readFile(`${logs}/panels.jsonl`, 'utf8').catch(() => ''))
      .trim().split('\n').filter(Boolean).map((entry) => JSON.parse(entry));
    const trace = (panel) => nativeTrace(panel.pid);
    const action = (panel, key) => writeFile(`${logs}/${panel.id}.action`, key, {mode: 0o600});
    const alive = (pid) => {
      try {
        // Chrome may keep an exited Native Messaging child as a zombie until its own shutdown.
        const state = execFileSync('/bin/ps', ['-o', 'state=', '-p', String(pid)], {encoding: 'utf8'}).trim();
        return state !== '' && !state.startsWith('Z');
      } catch { return false; }
    };
    let authorized = 'single';
    const fieldAt = async (field, start, end) => {
      await caret(field, start, end);
      if (authorized !== field) { await chord('E'); authorized = field; }
      await until(() => read('globalThis.notesCopilotFieldListener?.fieldOwned', extensionContext.id), 'field ownership handoff');
    };
    const open = async (field, start, end) => {
      await fieldAt(field, start, end);
      const seen = (await panels()).length;
      await chord('Y');
      const panel = await until(async () => (await panels())[seen], 'offscreen native review', 16000);
      assert.equal(panel.visible, false);
      assert.equal(panel.mode, lane);
      assert.equal(panel.canInsert, true, panel.status);
      assert.equal(panel.canReplace, start !== end);
      assert.equal(panel.original, sentence);
      assert.equal(panel.result, corrected);
      assert.equal((await status(field)).marker, false, 'desktop and page must not show suggestions together');
      record('native panel', panel);
      return panel;
    };
    const expectNoEdit = async (field, before) => {
      const after = await status(field);
      assert.equal(after.value, before.value);
      assert.deepEqual(trustedEdits(before, after), []);
      return after;
    };

    if (lane === 'edge') {
      let documentNumber = 0;
      async function newFixture() {
        const suffix = documentNumber++ % 2 === 0 ? '/other-document' : '/field';
        await page('Page.navigate', {url: origin + suffix});
        await until(() => read('location.pathname === ' + JSON.stringify(suffix) + ' && typeof activity !== "undefined"'),
          'isolated desktop edge fixture');
        record('document navigation', {targetId, windowId: pages.get(targetId).windowId, url: origin + suffix});
        await toolbar();
        await until(async () => {
          for (const item of [...notifications].reverse()) {
            const context = item.params?.context;
            if (item.sessionId !== sessionId || item.method !== 'Runtime.executionContextCreated' ||
                context.origin !== extensionOrigin.slice(0, -1)) continue;
            if (await read('globalThis.notesCopilotFieldListener?.active', context.id).catch(() => false)) return true;
          }
          return false;
        }, 'desktop edge toolbar authorization');
        extensionContext = notifications.findLast((item) => item.sessionId === sessionId &&
          item.method === 'Runtime.executionContextCreated' &&
          item.params.context.origin === extensionOrigin.slice(0, -1))?.params.context;
        authorized = undefined;
      }

      for (const policy of ['ordinary', 'sync', 'microtask', 'task', 'focus', 'mutate']) {
        await check('EDGE desktop production state machine ' + policy, async () => {
          await newFixture();
          const panel = await open('single', 2, 2 + sentence.length);
          const before = await status('single');
          await read('globalThis.edgePolicy = ' + JSON.stringify(policy));
          await action(panel, 'r');
          await until(() => !alive(panel.pid), 'desktop edge host exit');
          const afterReceipt = await status('single');
          if (['sync', 'microtask', 'task'].includes(policy)) {
            await until(async () => (await status('single')).activity.some(event => event.type === 'edge-restore'),
              'site restoration');
          }
          const after = await status('single');
          const phases = (await trace(panel)).split('\n').filter(line => line.split('\t')[1] === String(panel.pid));
          const receipts = phases.filter(line => /browser-(?:refused|verified)/.test(line));
          const editing = trustedEdits(before, after);
          await read('globalThis.edgePolicy = undefined');
          if (after.focus !== 'single') await hover('single', true);
          const beforeUndo = await status('single');
          await undo();
          const priorUndo = await status('single');
          await type('z');
          const continued = await status('single');
          await undo();
          const continuedUndo = await status('single');
          const result = {policy, panelPID: panel.pid, before, afterReceipt, after, receipts, editing,
            beforeUndo, priorUndo, continued, continuedUndo};
          record('desktop edge observations', result);
          assert.equal(continuedUndo.value, priorUndo.value);
          assert.deepEqual(trustedEdits(continued, continuedUndo), [['single', 'historyUndo']]);
          assert.equal(receipts.length, 1);
          if (policy === 'ordinary') {
            assert(receipts[0].includes('browser-verified'));
            assert.deepEqual(editing, [['single', 'insertText']]);
            assert.equal(after.value, '前。' + corrected + '后。');
            assert.equal(after.focus, 'single');
            assert.deepEqual([after.start, after.end], [2 + corrected.length, 2 + corrected.length]);
            assert.equal(priorUndo.value, before.value);
            assert.deepEqual([priorUndo.start, priorUndo.end], [before.start, before.end]);
            assert.deepEqual(trustedEdits(beforeUndo, priorUndo), [['single', 'historyUndo']]);
            assert.equal(continued.value, before.value.slice(0, before.start) + 'z' + before.value.slice(before.end));
            return result;
          }
          assert(receipts[0].includes('browser-refused'), 'host recorded success despite site-owning final state');
          if (policy === 'focus' || policy === 'mutate') {
            assert.deepEqual(editing, []);
            assert.equal(after.value, policy === 'mutate' ? '站点改写。' + before.value : before.value);
            assert.equal(after.focus, policy === 'focus' ? 'multi' : 'single');
          } else {
            assert.deepEqual(editing, [['single', 'insertText']]);
            assert.equal(after.value, before.value);
            assert.deepEqual([after.start, after.end], [before.start, before.end]);
          }
          return result;
        });
      }
      for (const interaction of ['type', 'focus', 'late']) {
        await check('EDGE desktop bounded readback with ' + interaction, async () => {
          await newFixture();
          const panel = await open('single', 2, 2 + sentence.length);
          if (interaction === 'late') await read('globalThis.edgePolicy = "late"');
          const before = await status('single');
          await action(panel, 'r');
          await until(async () => (await status('single')).value !== before.value, 'initial trusted edit');
          if (interaction === 'type') await type('z');
          if (interaction === 'focus') await hover('multi', true);
          await until(() => !alive(panel.pid), 'native panel exits after observation');
          const recorded = await trace(panel);
          assert(recorded.includes('browser-edit-observed'));
          if (interaction === 'late') {
            assert(recorded.includes('browser-verified'));
            await until(async () => (await status('single')).value === before.value, 'later site restore');
          } else {
            assert(recorded.includes('browser-interrupted'));
            const after = await status('single');
            if (interaction === 'focus') assert.equal(after.focus, 'multi');
            else assert(after.value.includes('z'));
          }
          return {after: await status('single'), phases: recorded.split('\n').filter((line) => line.includes('browser-'))};
        });
      }
      return;
    }

    if (lane === 'wire') {
      await check('direct wire payload is distinct from a desktop result and may commit once', async () => {
        await fieldAt('single', 2, 2 + sentence.length);
        return edited('single', async () => {
          await chord('Y');
          await until(async () => (await status('single')).value === '前。fixture payload后。', 'direct fixture write');
          await delay(200);
        }, '前。fixture payload后。', single);
      });
      await check('direct wire payload exceeds the field limit and never commits', async () => {
        await fieldAt('limited', 2);
        const before = await status('limited');
        await chord('Y');
        await until(async () => (await readFile(`${logs}/wire.log`, 'utf8').catch(() => '')).includes('overlength payload sent'), 'fixture attempt');
        await until(async () => !alive(await nativePID()), 'out-of-bounds session closed');
        await expectNoEdit('limited', before);
      });
      return;
    }

    if (lane === 'real') {
      await check('a suggestion rearranged under a stationary pointer leaves plain Tab alone', async () => {
        await caret('single', 2);
        await ready('single');
        await hover('other');
        const before = await status('single');
        assert.equal(before.marker, false);
        await read(`(() => {
          const other = document.querySelector('#other').getBoundingClientRect();
          document.querySelector('#single').style.cssText = 'position:fixed;z-index:1;left:' + other.left + 'px;top:' + other.top + 'px';
        })()`);
        try {
          await until(() => read('document.querySelector("#single").matches(":hover")'), 'layout put the field under the pointer');
          await delay(250);
          assert.equal((await status('single')).marker, false);
          await tab();
          const after = await expectNoEdit('single', before);
          assert.equal(after.focus, 'multi');
        } finally {
          await read('document.querySelector("#single").removeAttribute("style")');
        }
      });
    }

    const writes = [
      ['native I at caret', 'single', 2, 2, 'i', `前。${corrected}${sentence}后。`, single],
      ['native A after selected text', 'multi', 3, 3 + sentence.length, 'a', `前。\n${sentence}${corrected}\n后。`, multi],
      ['native R replaces exactly the original selection', 'single', 2, 2 + sentence.length, 'r', `前。${corrected}后。`, single],
      ['native I after selected text', 'single', 2, 2 + sentence.length, 'i', `前。${sentence}${corrected}后。`, single],
    ];
    for (const [name, field, start, end, key, expected, original] of lane === 'real' ? writes : writes.slice(0, 1)) {
      await check(name, async () => {
        const panel = await open(field, start, end);
        const result = await edited(field, async () => {
          await action(panel, key);
          await until(async () => (await status(field)).value === expected, 'native panel commit');
          await until(async () => !alive(panel.pid), 'native panel exited');
        }, expected, original);
        const actions = await readFile(`${logs}/actions.log`, 'utf8');
        assert(actions.includes(`${panel.id} ${key} true`) && actions.includes(`${panel.id} repeat false`));
        const phases = (await trace(panel)).split('\n').filter((line) => line.split('\t')[1] === String(panel.pid));
        assert(phases.some((line) => line.includes('browser-verified')));
        assert.equal(phases.some((line) => line.includes('model-predict\tfinished')), lane === 'real');
        return {...result, panelPID: panel.pid, nativeReadback: true};
      });
    }

    if (lane === 'simulated') {
      await check('browser lease expiry discards an open native result', async () => {
        const panel = await open('single', 2, 2 + sentence.length);
        const before = await status('single');
        await page('Emulation.setVirtualTimePolicy', {policy: 'advance', budget: 91000});
        await until(() => !alive(panel.pid), 'expired desktop connection closed');
        await action(panel, 'r');
        await expectNoEdit('single', before);
        assert(!(await trace(panel)).includes('result-submitted'));
      });
      return;
    }

    await check('native Tab remains available and cannot write the draft', async () => {
      const panel = await open('single', 2, 2);
      const before = await status('single');
      await action(panel, '\t');
      await until(async () => (await readFile(`${logs}/actions.log`, 'utf8')).includes(`${panel.id} \t false`), 'native Tab declined');
      await expectNoEdit('single', before);
      await tab();
      await until(() => !alive(panel.pid), 'browser navigation cancelled desktop session');
      assert.equal((await status('single')).focus, 'multi');
    });

    const invalidations = [
      ['reselecting the identical range', async () => { await left(); await caret('single', 2, 2 + sentence.length); }],
      ['typing and restoring the identical original value', async () => { await right(); await type('x'); await undo(); }],
      ['focusing a different field', () => hover('other', true)],
      ['composing in Chrome', () => page('Input.imeSetComposition', {text: '你好', selectionStart: 0, selectionEnd: 2})],
      ['revoking field permission', async () => { await chord('E'); authorized = undefined; }],
      ['protecting the original field', () => read('document.querySelector("#single").readOnly = true')],
      ['replacing the original control with an identical one', () => read(`(() => { const field = document.querySelector('#single'); field.replaceWith(field.cloneNode()); })()`)],
    ];
    for (const [name, invalidate] of invalidations) {
      await check(`${name} closes the desktop session`, async () => {
        const composing = name === 'composing in Chrome';
        const panel = await open('single', 2, composing ? 2 : 2 + sentence.length);
        try {
          await invalidate();
          await until(() => !alive(panel.pid), 'stale AppKit session closed');
          const before = await status('single');
          await action(panel, 'r');
          await delay(200);
          await expectNoEdit('single', before);
          const own = (await trace(panel)).split('\n').filter((line) => line.split('\t')[1] === String(panel.pid));
          assert(!own.some((line) => line.includes('result-submitted') || line.includes('browser-verified')));
        } finally {
          if (composing) {
            await page('Input.imeSetComposition', {text: '', selectionStart: 0, selectionEnd: 0});
            assert.equal((await status('single')).value, single);
          }
          if (name === 'protecting the original field') await read('document.querySelector("#single").readOnly = false');
          if (name === 'replacing the original control with an identical one') authorized = undefined;
        }
      });
    }

    await check('a native focus loss cannot prepare a write', async () => {
      const panel = await open('single', 2, 2 + sentence.length);
      const before = await status('single');
      const lost = `${logs}/lost-native-focus`;
      await writeFile(lost, '');
      try {
        await action(panel, 'r');
        await until(async () => (await readFile(`${logs}/actions.log`, 'utf8')).includes(`${panel.id} r false`), 'native focus rejection');
        await expectNoEdit('single', before);
        await hover('other', true);
        await until(() => !alive(panel.pid), 'closed rejected panel');
      } finally { await unlink(lost); }
    });

    await check('an unsuccessful native return to Chrome cannot commit', async () => {
      const panel = await open('single', 2, 2 + sentence.length);
      const before = await status('single');
      const deny = `${logs}/no-browser-return`;
      await writeFile(deny, '');
      try {
        await action(panel, 'r');
        await until(() => !alive(panel.pid), 'failed focus return closed the session');
        await expectNoEdit('single', before);
        assert(!(await trace(panel)).split('\n').some((line) => line.split('\t')[1] === String(panel.pid) && line.includes('browser-verified')));
      } finally { await unlink(deny); }
    });

    await check('desktop insertion respects maxlength without changing the selection', async () => {
      const panel = await open('limited', 2, 2 + sentence.length);
      const before = await status('limited');
      await action(panel, 'a');
      await until(() => !alive(panel.pid), 'maxlength refused');
      const after = await expectNoEdit('limited', before);
      assert.deepEqual([after.start, after.end], [before.start, before.end]);
    });

    await check('protected fields cannot open a desktop session', async () => {
      const count = (await panels()).length;
      for (const field of ['read-only', 'blocked', 'account']) {
        await hover(field, true);
        await chord('E');
        await chord('Y');
      }
      await delay(400);
      assert.equal((await panels()).length, count);
    });

    await check('switching tabs cancels the original result without replay', async () => {
      const panel = await open('single', 2, 2 + sentence.length);
      const before = await status('single');
      const {targetId: otherID} = await send('Target.createTarget', {url: 'about:blank'});
      await attach(otherID, '/other-document');
      await send('Target.activateTarget', {targetId: otherID});
      await until(() => !alive(panel.pid), 'tab change closed native panel');
      await send('Target.closeTarget', {targetId: otherID});
      await until(tabActive, 'Chrome reactivated original tab');
      await action(panel, 'r');
      await expectNoEdit('single', before);
    });

    await check('switching Chrome windows cancels the original result', async () => {
      const panel = await open('single', 2, 2 + sentence.length);
      const before = await status('single');
      const {targetId: windowTarget} = await send('Target.createTarget', {url: 'about:blank', newWindow: true});
      await attach(windowTarget, '/other-document');
      assert.notEqual(pages.get(windowTarget).windowId, pages.get(targetId).windowId);
      await send('Target.activateTarget', {targetId: windowTarget});
      await until(() => !alive(panel.pid), 'other Chrome window closed the pending session');
      await send('Target.closeTarget', {targetId: windowTarget});
      await action(panel, 'r');
      await expectNoEdit('single', before);
    });

    await check('the temporary page grant can be revoked while a result is open', async () => {
      const panel = await open('single', 2, 2 + sentence.length);
      const before = await status('single');
      await toolbar();
      await until(() => !alive(panel.pid), 'toolbar revocation closed native panel');
      await expectNoEdit('single', before);
      await toolbar();
      authorized = undefined;
      await until(tabActive, 'page enabled again');
    });

    await check('a page beforeinput veto also blocks a desktop result', async () => {
      const panel = await open('single', 2, 2 + sentence.length);
      const before = await status('single');
      await read('siteEditPolicy = "veto"');
      try {
        await action(panel, 'r');
        await until(() => !alive(panel.pid), 'beforeinput veto completed');
        const after = await expectNoEdit('single', before);
        assert.deepEqual([after.start, after.end], [before.start, before.end]);
        assert(after.activity.slice(before.activity.length).some(
          (event) => event.type === 'beforeinput' && !event.trusted && event.prevented));
        assert((await trace(panel)).includes('browser-refused'));
      } finally { await read('siteEditPolicy = undefined'); }
    });

    await check('a controlled field gets no success receipt or second desktop write', async () => {
      const panel = await open('single', 2, 2 + sentence.length);
      const before = await status('single');
      await read('siteEditPolicy = "restore"');
      try {
        await action(panel, 'r');
        await until(() => !alive(panel.pid), 'controlled revert completed');
        const after = await status('single');
        assert.equal(after.value, before.value);
        assert.deepEqual([after.start, after.end], [before.start, before.end]);
        assert.deepEqual(trustedEdits(before, after), [['single', 'insertText']]);
        assert((await trace(panel)).includes('browser-refused'));
        const count = (await panels()).length;
        await chord('Y');
        await delay(250);
        assert.equal((await panels()).length, count);
        await tab();
        assert.deepEqual(trustedEdits(after, await status('single')), []);
      } finally { await read('siteEditPolicy = undefined'); }
    });

    await check('same-origin navigation cannot redirect a desktop result', async () => {
      const panel = await open('multi', 3, 3 + sentence.length);
      await page('Page.navigate', {url: `${origin}/other-document`});
      await until(() => !alive(panel.pid), 'old document disconnected');
      await until(() => read('document.title === "NotesCopilot Chrome Field Fixture"'), 'new document ready');
      record('document navigation', {targetId, windowId: pages.get(targetId).windowId, url: `${origin}/other-document`});
      await action(panel, 'r');
      await caret('single', 2);
      await chord('E');
      await chord('Y');
      assert.equal((await status('single')).value, single);
      assert.deepEqual((await status('single')).activity, []);
    });
  }

  const checkLegacy = lane === 'legacy' ? check : () => {};
  await checkLegacy('input caret insert and one native undo', async () => {
    await ready('single');
    return edited('single', () => chord('I'), `前。${corrected}${sentence}后。`, single);
  });

  await checkLegacy('input selected-end append and one native undo', async () => {
    await caret('single', 2, 2 + sentence.length);
    await ready('single');
    return edited('single', () => chord('I'), `前。${sentence}${corrected}后。`, single);
  });

  await checkLegacy('input exact selection replacement and one native undo', async () => {
    await caret('single', 2, 2 + sentence.length);
    await ready('single');
    return edited('single', () => chord('R'), `前。${corrected}后。`, single);
  });

  await checkLegacy('textarea caret insert with surrounding lines and one native undo', async () => {
    await caret('multi', 3);
    await chord('E');
    await ready('multi');
    return edited('multi', () => chord('I'), `前。\n${corrected}${sentence}\n后。`, multi);
  });

  await checkLegacy('textarea selected-end append and one native undo', async () => {
    await caret('multi', 3, 3 + sentence.length);
    await ready('multi');
    return edited('multi', () => chord('I'), `前。\n${sentence}${corrected}\n后。`, multi);
  });

  await checkLegacy('textarea exact selection replacement and one native undo', async () => {
    await caret('multi', 3, 3 + sentence.length);
    await ready('multi');
    return edited('multi', () => chord('R'), `前。\n${corrected}\n后。`, multi);
  });

  await checkLegacy('hovered suggestion Tab is one edit, next Tab navigates', async () => {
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

  await checkLegacy('textarea Tab native undo preserves prior typing and supports continued typing', async () => {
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

  await checkLegacy('typing directly after a correction gets its own native undo step', async () => {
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

  await checkLegacy('UTF-16 spans preserve emoji and surrounding text', async () => {
    await caret('emoji', 2);
    await chord('E');
    await ready('emoji');
    return edited('emoji', tab, '前。👩🏽‍💻今天心情很好。后。', '前。👩🏽‍💻今天新情很好。后。');
  });

  await checkLegacy('absent suggestion and protected fields leave native navigation and model untouched', async () => {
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

  await checkLegacy('under maxlength insertion refusal keeps value and selection', async () => {
    await caret('limited', 2, 2 + sentence.length);
    await chord('E');
    await ready('limited');
    const before = await status('limited');
    await chord('I');
    const after = await status('limited');
    assert.deepEqual(after, {...before, marker: false});
  });

  await checkLegacy('Chrome composition permits Tab and discards earlier suggestion', async () => {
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

  const pauseReply = `${logs}/pause-reply`;
  const delayedReplies = async () => (await readFile(`${logs}/paused-replies`, 'utf8').catch(() => '')).split('\n').filter(Boolean).length;
  await checkLegacy('real pending model reply after field change is discarded', async () => {
    await caret('emoji', 2);
    const calls = await modelCalls();
    const replies = await delayedReplies();
    await writeFile(pauseReply, '');
    try {
      await chord('E');
      await until(async () => await delayedReplies() > replies, 'real host reply held by relay');
      await hover('other', true);
      await chord('R');
    } finally {
      await unlink(pauseReply);
    }
    await until(async () => await modelCalls() > calls, 'native response after field switch');
    await delay(200);
    assert.equal((await status('other')).value, '其他字段。');
    assert.equal((await status('emoji')).value, '前。👩🏽‍💻今天新情很好。后。');
    assert.equal((await status('emoji')).marker, false);
  });

  await checkLegacy('user reselection invalidates a real pending replacement even after restoring the same range', async () => {
    await caret('limited', 2, 2 + sentence.length);
    const calls = await modelCalls();
    const replies = await delayedReplies();
    const before = await status('limited');
    await writeFile(pauseReply, '');
    try {
      await chord('E');
      await until(async () => await delayedReplies() > replies, 'real selected reply held by relay');
      await left();
      await pressed('End', 'End', 35, 8, ['moveToEndOfLineAndModifySelection']);
      await left(true);
      await left(true);
      assert.deepEqual([(await status('limited')).start, (await status('limited')).end], [before.start, before.end]);
      await chord('R');
    } finally {
      await unlink(pauseReply);
    }
    await until(async () => await modelCalls() > calls, 'real reply after reselection');
    await delay(280);
    const after = await status('limited');
    assert.equal(after.value, before.value);
    assert.equal(after.marker, false);
    assert.deepEqual(trustedEdits(before, after), []);
    return {modelRequestsCompleted: await modelCalls() - calls, restoredSelection: [after.start, after.end]};
  });

  await checkLegacy('another tab and another document require their own activation', async () => {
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

  if (['real', 'simulated', 'wire', 'edge'].includes(lane)) await desktopChecks();
  await send('Extensions.uninstall', {id: extensionID});
  process.exitCode = cases.every(Boolean) ? 0 : 1;
} catch (error) {
  process.exitCode = 1;
  record('fatal', {error: error.stack});
} finally {
  if (fallbackProcess) {
    await writeFile(`${logs}/desktop-in`, 'stop');
    const forceDesktop = setTimeout(() => fallbackProcess.kill('SIGKILL'), 5000);
    const desktopExit = await fallbackExit;
    clearTimeout(forceDesktop);
    record('desktop cleanup', {pid: fallbackProcess.pid, ...desktopExit});
  }
  try {
    const open = (await send('Target.getTargets')).targetInfos.filter((t) => t.type === 'page');
    for (const {targetId} of open) await send('Target.closeTarget', {targetId});
    await until(async () => !(await send('Target.getTargets')).targetInfos.some((t) => t.type === 'page'), 'all fixture targets closed', 2500);
    pageClosed = true;
    const {targetInfos} = await send('Target.getTargets', {filter: [{type: 'tab'}, {exclude: true}]});
    remainingTabs = targetInfos.map((target) => target.targetId);
  } catch (error) {
    record('target close error', {error: error.message});
  }
  send('Browser.close').catch(() => {});
  const force = setTimeout(() => chrome.kill('SIGKILL'), 12000);
  const exit = await exited;
  clearTimeout(force);
  server.close();
  await writeFile(`${logs}/chrome.stderr`, stderr);
  const pid = await nativePID();
  const processes = (await readFile(`${logs}/native-processes`, 'utf8').catch(() => '')).trim().split('\n')
    .filter(Boolean).map((line) => line.split(' ').map(Number));
  const liveNativePIDs = processes.map(([host]) => host).filter((host) => {
    try { process.kill(host, 0); return true; } catch { return false; }
  });
  record('cleanup', {pageClosed, remainingTabs, browserExit: exit, nativePID: pid, nativeHostExited: liveNativePIDs.length === 0,
    processes, liveNativePIDs, served, fixtureWindows: [...pages]});
  if (!pageClosed || remainingTabs?.length !== 0 || liveNativePIDs.length) process.exitCode = 1;
  await writeFile(`${logs}/report.json`, JSON.stringify(log, null, 2));
}
