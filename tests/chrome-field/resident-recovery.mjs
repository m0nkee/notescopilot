import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdir, mkdtemp, readFile, rename, rm, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as delay } from 'node:timers/promises';

const [chromeBin, appBin, originalModel, evidenceDir] = process.argv.slice(2).map((p) => resolve(p));
assert(chromeBin && appBin && originalModel && evidenceDir,
  'Usage: node resident-recovery.mjs <chrome-bin> <app-bin> <model-dir> <evidence-dir> [round]');
const selectedRound = process.argv[6] ?? 'all';
const fixtureHtml = await readFile(new URL('./fixture.html', import.meta.url));
const extensionDir = fileURLToPath(new URL('../../tools/chrome-field/extension', import.meta.url));
const quote = (value) => `'${value.replaceAll("'", "'\\''")}'`;

function pidAlive(pid) {
  if (!pid || pid <= 1) return false;
  try {
    const state = execFileSync('/bin/ps', ['-o', 'state=', '-p', String(pid)], { encoding: 'utf8' }).trim();
    return !!state && !state.startsWith('Z');
  } catch {
    return false;
  }
}

async function waitExit(pid, timeoutMs = 4000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (!pidAlive(pid)) return true;
    await delay(40);
  }
  return !pidAlive(pid);
}

async function until(fn, label, duration = 12000) {
  const start = performance.now();
  const end = Date.now() + duration;
  do {
    const value = await fn();
    if (value) return value;
    await delay(35);
  } while (Date.now() < end);
  throw new Error(`Timed out (${Math.round(performance.now() - start)}ms): ${label}`);
}

async function runRound(roundName, runCases) {
  const roundDir = resolve(evidenceDir, roundName);
  await rm(roundDir, { recursive: true, force: true });
  await mkdir(roundDir, { recursive: true, mode: 0o700 });
  const profile = await mkdtemp(`${roundDir}/profile-`);
  const logs = await mkdtemp(`${roundDir}/run-`);
  const privateHome = `${logs}/native-home`;
  const scratchSocketDir = await mkdtemp('/private/tmp/nc-resrec.');
  const residentSocket = `${scratchSocketDir}/proofread.sock`;
  const policyFile = `${scratchSocketDir}/browser.sb`;
  const chromeWrapper = `${scratchSocketDir}/chrome-bg`;

  const index = JSON.parse(await readFile(resolve(appBin, '../../Resources/proofread-model-index.json'), 'utf8'));
  const storeDir = `${privateHome}/Library/Application Support/NotesCopilot/ProofreadingModels`;
  const modelDir = `${storeDir}/${index.revision}-${index.modelManifestSHA256}`;
  await mkdir(storeDir, { recursive: true, mode: 0o700 });
  execFileSync('/bin/cp', ['-cR', originalModel, modelDir]);
  execFileSync('/bin/chmod', ['700', modelDir]);

  const userHomeLib = resolve(process.env.HOME ?? '/Users', 'Library');
  await writeFile(policyFile, [
    '(version 1)',
    '(allow default)',
    '(deny network-outbound)',
    '(allow network-outbound (remote ip "localhost:*"))',
    '(allow network-bind (local ip "localhost:*"))',
    `(allow network-outbound (remote unix-socket (literal "${residentSocket}")))`,
    '(deny appleevent-send)',
    `(deny file-read-data file-write* (subpath "${userHomeLib}"))`,
    '(deny file-write* (subpath "/Library/Google/Chrome"))',
  ].join('\n') + '\n', { mode: 0o600 });

  await writeFile(chromeWrapper, [
    '#!/bin/sh',
    `exec /usr/bin/sandbox-exec -f ${quote(policyFile)} ${quote(chromeBin)} \\`,
    '  --no-sandbox --use-mock-keychain --password-store=basic --disable-quic --disable-sync \\',
    '  --disable-default-apps --disable-breakpad --disable-crash-reporter "$@"',
  ].join('\n') + '\n', { mode: 0o700 });

  const server = createServer((req, res) => {
    if (req.url !== '/field') { res.writeHead(404).end(); return; }
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' }).end(fixtureHtml);
  });
  await new Promise((ready) => server.listen(0, '127.0.0.1', ready));
  const origin = `http://127.0.0.1:${server.address().port}`;

  const chrome = spawn(chromeWrapper, [
    '--headless', '--window-size=1100,900', '--remote-debugging-pipe', '--enable-unsafe-extension-debugging',
    '--disable-gpu', '--enable-logging=stderr',
    '--disable-background-timer-throttling', '--disable-renderer-backgrounding', '--disable-backgrounding-occluded-windows',
    '--no-first-run', '--no-default-browser-check', '--disable-background-networking', '--disable-component-update',
    '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
    `--user-data-dir=${profile}`, 'about:blank',
  ], {
    env: {
      ...process.env,
      HOME: privateHome,
      CFFIXED_USER_HOME: privateHome,
      TMPDIR: `${logs}/`,
      NC_CHROME_TEST_RESIDENT_SOCKET: residentSocket,
    },
    stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe'],
  });

  let stderr = '';
  chrome.stderr.setEncoding('utf8').on('data', (chunk) => { stderr += chunk; });
  let seq = 0;
  let buf = '';
  const pending = new Map();
  const chromeExited = new Promise((done) => chrome.once('exit', (code, signal) => {
    for (const waiter of pending.values()) waiter.reject(new Error('Chrome exited'));
    done({ code, signal });
  }));
  chrome.stdio[4].setEncoding('utf8').on('data', (chunk) => {
    buf += chunk;
    let end;
    while ((end = buf.indexOf('\0')) >= 0) {
      const reply = JSON.parse(buf.slice(0, end));
      buf = buf.slice(end + 1);
      const waiter = pending.get(reply.id);
      if (waiter) reply.error ? waiter.reject(new Error(JSON.stringify(reply.error))) : waiter.resolve(reply.result);
    }
  });
  const send = (method, params = {}, sessionId) => new Promise((resolveReply, rejectReply) => {
    const id = ++seq;
    const timer = setTimeout(() => rejectReply(new Error(`CDP timeout: ${method}`)), 8000);
    const done = (fn, val) => { clearTimeout(timer); pending.delete(id); fn(val); };
    pending.set(id, { resolve: (r) => done(resolveReply, r), reject: (e) => done(rejectReply, e) });
    chrome.stdio[3].write(`${JSON.stringify({ id, method, params, sessionId })}\0`, (err) => {
      if (err) done(rejectReply, err);
    });
  });

  const spawnedResidents = [];
  const results = [];
  let targetId;
  let page;
  let extensionOrigin;
  let residentCounter = 0;

  async function startResident({ cold = false } = {}) {
    residentCounter += 1;
    const traceFile = `${logs}/resident-${residentCounter}.trace`;
    const readyFile = `${logs}/resident-${residentCounter}.ready`;
    const args = ['-f', policyFile, appBin, '--resident-chrome-fixture', residentSocket, modelDir, readyFile, extensionOrigin];
    if (cold) args.push('--cold');
    const proc = spawn('/usr/bin/sandbox-exec', args, {
      env: {
        ...process.env,
        HOME: privateHome,
        CFFIXED_USER_HOME: privateHome,
        TMPDIR: `${logs}/`,
        NC_INLINE_PROOFREAD_TRACE: '1',
        NC_INLINE_PROOFREAD_TRACE_FILE: traceFile,
      },
      stdio: ['ignore', 'ignore', 'pipe'],
    });
    proc.stderr.on('data', (chunk) => { stderr += chunk; });
    const exitPromise = new Promise((done) => proc.once('exit', (code, signal) => done({ code, signal })));
    const handle = { proc, pid: proc.pid, traceFile, readyFile, exitPromise };
    spawnedResidents.push(handle);
    await until(async () => {
      if (!pidAlive(proc.pid)) throw new Error(`resident-${residentCounter} exited before ready`);
      return await readFile(readyFile, 'utf8').catch(() => '');
    }, `resident-${residentCounter} ready`, 30000);
    return handle;
  }

  async function stopResident(handle) {
    if (!handle || !pidAlive(handle.pid)) return;
    handle.proc.kill('SIGTERM');
    await Promise.race([handle.exitPromise, delay(4000)]);
    if (pidAlive(handle.pid)) {
      handle.proc.kill('SIGKILL');
      await waitExit(handle.pid, 2000);
    }
  }

  async function residentCommand(value) {
    const cmdNext = `${logs}/resident-command-next`;
    const cmdFile = `${logs}/resident-command`;
    const doneFile = `${logs}/resident-command-done`;
    await rm(doneFile, { force: true });
    await writeFile(cmdNext, value);
    await rename(cmdNext, cmdFile);
    await until(async () => (await readFile(doneFile, 'utf8').catch(() => '')) === value,
      `resident command ${value}`, 15000);
  }

  const nativePID = async () => Number(await readFile(`${logs}/native.pid`, 'utf8').catch(() => '0'));
  const nativeTrace = async (pid) => readFile(`${logs}/model-${pid}.trace`, 'utf8').catch(() => '');
  const countLines = (text, needle) => text.split('\n').filter((line) => line.includes(needle)).length;
  const residentTraceText = async (handle) => readFile(handle.traceFile, 'utf8').catch(() => '');

  const check = async (name, fn) => {
    const started = performance.now();
    try {
      const details = await fn();
      const entry = { round: roundName, name, passed: true, durationMs: Math.round((performance.now() - started) * 100) / 100, ...details };
      results.push(entry);
      console.log(JSON.stringify(entry));
    } catch (error) {
      const entry = { round: roundName, name, passed: false, durationMs: Math.round((performance.now() - started) * 100) / 100, error: error.stack };
      results.push(entry);
      console.log(JSON.stringify(entry));
      throw error;
    }
  };

  try {
    const browser = await send('Browser.getVersion');
    const { id: extensionID } = await send('Extensions.loadUnpacked', { path: extensionDir });
    extensionOrigin = `chrome-extension://${extensionID}/`;

    await mkdir(`${profile}/NativeMessagingHosts`, { recursive: true, mode: 0o700 });
    const hostScript = `${logs}/native-host`;
    await writeFile(hostScript,
      `#!/bin/sh\n` +
      `printf '%s' "$$" > ${quote(`${logs}/native.pid`)}\n` +
      `printf '%s %s\\n' "$$" "$PPID" >> ${quote(`${logs}/native-processes`)}\n` +
      `export NC_CHROME_FIELD_FIXTURE=${quote(logs)} NC_CHROME_FIELD_LANE=real\n` +
      `export HOME=${quote(privateHome)} CFFIXED_USER_HOME=${quote(privateHome)} TMPDIR=${quote(`${logs}/`)}\n` +
      `export NC_CHROME_TEST_RESIDENT_SOCKET=${quote(residentSocket)}\n` +
      `export NC_INLINE_PROOFREAD_TRACE=1 NC_INLINE_PROOFREAD_TRACE_FILE=${quote(`${logs}/model`)}-$$.trace\n` +
      `exec ${quote(appBin)} --chrome-field-host ${quote(extensionOrigin)} ${quote(modelDir)} "$@"\n`,
      { mode: 0o700 });
    await writeFile(`${profile}/NativeMessagingHosts/com.notescopilot.chrome_field.json`, JSON.stringify({
      name: 'com.notescopilot.chrome_field',
      description: 'NotesCopilot isolated resident recovery bridge',
      path: hostScript,
      type: 'stdio',
      allowed_origins: [extensionOrigin],
    }), { mode: 0o600 });

    const { targetInfos } = await send('Target.getTargets');
    targetId = targetInfos.find((t) => t.type === 'page').targetId;
    const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
    page = (method, params) => send(method, params, sessionId);
    await page('Runtime.enable');
    const read = async (expression) => {
      const { result, exceptionDetails } = await page('Runtime.evaluate', { expression, returnByValue: true });
      assert(!exceptionDetails, result?.description ?? 'Runtime.evaluate exception');
      return result.value;
    };
    await page('Page.navigate', { url: `${origin}/field` });
    await until(() => read('document.title === "NotesCopilot Chrome Field Fixture"'), 'fixture loaded');

    const { targetInfos: tabs } = await send('Target.getTargets', { filter: [{ type: 'tab' }, { exclude: true }] });
    const toolbarTarget = tabs[0].targetId;
    const toolbar = () => send('Extensions.triggerAction', { id: extensionID, targetId: toolbarTarget });
    const pressed = async (key, code, vk, modifiers = 0, commands, char) => {
      const params = { key, code, windowsVirtualKeyCode: vk, modifiers };
      await page('Input.dispatchKeyEvent', { type: char ? 'keyDown' : 'rawKeyDown', ...params, commands, text: char });
      await page('Input.dispatchKeyEvent', { type: 'keyUp', ...params });
    };
    const chord = (k) => pressed(k, `Key${k}`, k.charCodeAt(0), 10);
    const tabKey = () => pressed('Tab', 'Tab', 9);
    const undoKey = () => pressed('z', 'KeyZ', 90, 4, ['undo']);
    const leftKey = () => pressed('ArrowLeft', 'ArrowLeft', 37);
    const rightKey = () => pressed('ArrowRight', 'ArrowRight', 39);
    const status = (id) => read(`(() => { const el = document.getElementById(${JSON.stringify(id)}); return {
      value: el.value, start: el.selectionStart, end: el.selectionEnd, focus: document.activeElement?.id ?? null,
      marker: !!document.querySelector('.notescopilot-chrome-suggestion'),
      markerText: document.querySelector('.notescopilot-chrome-suggestion')?.shadowRoot?.textContent ?? null,
      activity: activity.slice()
    }; })()`);
    const hover = async (id, click = false) => {
      const [x, y] = await read(`(() => { const r = document.getElementById(${JSON.stringify(id)}).getBoundingClientRect(); return [r.left + 8, r.top + 10]; })()`);
      await page('Input.dispatchMouseEvent', { type: 'mouseMoved', x: x + 2, y: y + 1 });
      await page('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y });
      if (click) {
        await page('Input.dispatchMouseEvent', { type: 'mousePressed', x, y, button: 'left', clickCount: 1 });
        await page('Input.dispatchMouseEvent', { type: 'mouseReleased', x, y, button: 'left', clickCount: 1 });
      }
    };
    const showMarker = async (id, timeoutMs = 15000) => {
      await hover(id);
      return await until(async () => {
        const s = await status(id);
        if (s.marker) return s;
        await hover(id);
        return null;
      }, `marker on ${id}`, timeoutMs);
    };
    const setCaret = async (id, pos) => {
      await hover(id, true);
      await read(`(() => { const el = document.getElementById(${JSON.stringify(id)}); el.focus(); el.setSelectionRange(${pos}, ${pos}); return el.selectionStart; })()`);
    };
    const liveReplies = async (pid) => (await nativeTrace(pid)).split('\n').filter((l) => l.includes('\tchrome-field-host\treply '));
    const moveAndReply = async (pid, moveFn, timeoutMs = 15000) => {
      const before = (await liveReplies(pid)).length;
      await moveFn();
      return await until(async () => {
        const rows = await liveReplies(pid);
        return rows.length > before ? rows.at(-1) : null;
      }, 'native reply after caret move', timeoutMs);
    };

    const ctx = {
      browser: browser.product,
      logs, modelDir, residentSocket,
      startResident, stopResident, residentCommand,
      nativePID, nativeTrace, countLines, residentTraceText,
      toolbar, chord, tabKey, undoKey, leftKey, rightKey,
      status, hover, showMarker, setCaret, read, page, liveReplies, moveAndReply, check,
    };
    await runCases(ctx);
  } finally {
    let pageClosed = false;
    try {
      if (targetId) {
        await send('Target.closeTarget', { targetId });
        pageClosed = true;
      }
    } catch {}
    try { await send('Browser.close'); } catch {}
    await Promise.race([chromeExited, delay(4000)]);
    if (pidAlive(chrome.pid)) {
      chrome.kill('SIGKILL');
      await waitExit(chrome.pid, 2000);
    }
    for (const handle of spawnedResidents) await stopResident(handle);
    server.close();
    const nativeLines = (await readFile(`${logs}/native-processes`, 'utf8').catch(() => '')).trim().split('\n').filter(Boolean);
    const nativePids = nativeLines.map((line) => Number(line.split(/\s+/)[0])).filter(Boolean);
    for (const pid of nativePids) {
      if (!(await waitExit(pid, 2000)) && pidAlive(pid)) {
        try { process.kill(pid, 'SIGKILL'); } catch {}
        await waitExit(pid, 1000);
      }
    }
    const stillAlive = [chrome.pid, ...spawnedResidents.map((r) => r.pid), ...nativePids].filter(pidAlive);
    await writeFile(`${roundDir}/chrome.stderr`, stderr);
    await writeFile(`${roundDir}/summary.json`, JSON.stringify({
      round: roundName,
      passed: results.every((r) => r.passed),
      cases: results,
      cleanup: { pageClosed, chromeAlive: pidAlive(chrome.pid), residentPids: spawnedResidents.map((r) => r.pid), nativePids, stillAlive },
    }, null, 2));
    await rm(profile, { recursive: true, force: true });
    await rm(scratchSocketDir, { recursive: true, force: true });
    assert.deepEqual(stillAlive, [], `Stray processes remained after ${roundName}: ${stillAlive}`);
  }
}

const rounds = {
  'round1-cold-warm': async (c) => {
    const resident = await c.startResident({ cold: true });
    let livePid = 0;

    await c.check('cold-start resident loads once on first Chrome request with 0 local loads', async () => {
      await c.toolbar();
      await c.setCaret('single', 4);
      const t0 = performance.now();
      await c.chord('E');
      await c.showMarker('single', 15000);
      const coldMarkerMs = Math.round((performance.now() - t0) * 100) / 100;
      livePid = await c.nativePID();
      assert(livePid > 1, 'native host pid captured');
      const rTrace = await c.residentTraceText(resident);
      const nTrace = await c.nativeTrace(livePid);
      assert(rTrace.includes('verification-finished files=15'), 'resident verified all 15 files on cold start');
      assert.equal(c.countLines(rTrace, '\tmodel-predict\tfinished count='), 1, 'exactly 1 resident prediction');
      assert.equal(c.countLines(nTrace, '\tmodel-load\t'), 0, '0 local model loads in Chrome host');
      assert.equal(c.countLines(nTrace, '\tmodel-predict\tfinished count='), 0, '0 local predictions in Chrome host');
      return { coldMarkerMs, livePid, residentPid: resident.pid };
    });

    await c.check('warm reuse serves repeated same-sentence memo hit and new sentences with 0 local loads', async () => {
      const rBefore = c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count=');
      const reply1 = await c.moveAndReply(livePid, c.rightKey);
      assert.match(reply1, /edit=true/);
      const nTrace1 = await c.nativeTrace(livePid);
      assert(nTrace1.includes('analysis-cache-hit resident=true'), 'memo hit via resident');
      assert.equal(c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count='), rBefore, '0 extra predictions on memo hit');

      const warmLatencies = [];
      for (const sentence of ['今天新情很好，先确认一下。', '请再次核对审批留成。', '大家迫不急待想出发。']) {
        await c.read(`(() => { const el = document.getElementById('single'); el.focus(); el.value = ''; })()`);
        await c.page('Input.insertText', { text: sentence });
        const t0 = performance.now();
        await c.showMarker('single', 8000);
        warmLatencies.push(Math.round((performance.now() - t0) * 100) / 100);
      }
      const rAfter = c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count=');
      const nTraceAfter = await c.nativeTrace(livePid);
      assert.equal(rAfter, rBefore + 3, '3 warm resident predictions');
      assert.equal(c.countLines(nTraceAfter, '\tmodel-load\t'), 0, 'still 0 local loads');
      assert.equal(c.countLines(nTraceAfter, '\tmodel-predict\tfinished count='), 0, 'still 0 local predictions');
      return { warmLatenciesMs: warmLatencies };
    });

    await c.check('warm Y desktop proofreading reuses resident model with 0 Y-host loads and verifies writeback+undo', async () => {
      await c.read(`(() => { const el = document.getElementById('single'); el.focus(); el.value = '前。审批留成需要重新确认。后。'; el.setSelectionRange(4, 4); })()`);
      await c.showMarker('single', 8000);
      const rBefore = c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count=');
      const t0 = performance.now();
      await c.chord('Y');
      const panel = await until(async () => {
        const raw = await readFile(`${c.logs}/panels.jsonl`, 'utf8').catch(() => '');
        const rows = raw.trim().split('\n').filter(Boolean).map((l) => JSON.parse(l));
        return rows.at(-1);
      }, 'Y offscreen panel', 15000);
      const yPreviewMs = Math.round((performance.now() - t0) * 100) / 100;
      assert.equal(panel.result, '审批流程需要重新确认。');
      const yTrace = await c.nativeTrace(panel.pid);
      assert.equal(c.countLines(yTrace, '\tmodel-load\t'), 0, 'Y host did 0 model loads');
      assert.equal(c.countLines(yTrace, '\tmodel-predict\tfinished count='), 0, 'Y host did 0 local predictions');
      assert.equal(c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count='), rBefore + 1, 'resident did 1 desktop prediction');
      await writeFile(`${c.logs}/${panel.id}.action`, 'i');
      await until(async () => (await c.status('single')).value.includes('审批流程需要重新确认。'), 'Y insert verified', 8000);
      await c.undoKey();
      await until(async () => (await c.status('single')).value === '前。审批留成需要重新确认。后。', 'Undo restored original', 8000);
      return { yPreviewMs, yPid: panel.pid };
    });
  },

  'round2-model-replace-corrupt': async (c) => {
    const resident = await c.startResident({ cold: false });
    await c.toolbar();
    await c.setCaret('single', 4);
    await c.chord('E');
    await c.showMarker('single', 12000);
    const livePid = await c.nativePID();
    const manifestPath = `${c.modelDir}/manifest.json`;
    const rankerPath = `${c.modelDir}/ranker.json`;
    const originalManifest = await readFile(manifestPath);
    const originalRanker = await readFile(rankerPath);

    await c.check('manifest inode replacement reloads resident once, clears stale marker, and resumes warm memo', async () => {
      const predBefore = c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count=');
      const verifyBefore = c.countLines(await c.residentTraceText(resident), '\tmodel-load\tverification-finished files=15');
      await writeFile(`${manifestPath}.swap`, originalManifest);
      await rename(`${manifestPath}.swap`, manifestPath);
      await until(async () => !(await c.status('single')).marker, 'model-invalidated cleared stale marker', 2000);
      const reply1 = await c.moveAndReply(livePid, c.leftKey);
      assert.match(reply1, /edit=true/);
      const rTrace = await c.residentTraceText(resident);
      const nTrace = await c.nativeTrace(livePid);
      assert(rTrace.includes('unload reason=installed-pack-changed'), 'resident detected manifest inode change');
      assert.equal(c.countLines(rTrace, '\tmodel-load\tverification-finished files=15'), verifyBefore + 1, 'resident re-verified all 15 files');
      assert.equal(c.countLines(rTrace, '\tmodel-predict\tfinished count='), predBefore + 1, 'resident predicted once after reload');
      assert.equal(c.countLines(nTrace, '\tmodel-load\t'), 0, 'Chrome host did 0 local loads');
      const reply2 = await c.moveAndReply(livePid, c.rightKey);
      assert.match(reply2, /edit=true/);
      assert.equal(c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count='), predBefore + 1, '0 extra predictions on new revision memo');
      return { residentReloads: 1, localLoads: 0 };
    });

    await c.check('model file (ranker.json) inode replacement reloads resident deterministically', async () => {
      const predBefore = c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count=');
      const verifyBefore = c.countLines(await c.residentTraceText(resident), '\tmodel-load\tverification-finished files=15');
      await writeFile(`${rankerPath}.swap`, originalRanker);
      await rename(`${rankerPath}.swap`, rankerPath);
      const reply = await c.moveAndReply(livePid, c.leftKey);
      assert.match(reply, /edit=true/);
      const rTrace = await c.residentTraceText(resident);
      assert.equal(c.countLines(rTrace, '\tmodel-load\tverification-finished files=15'), verifyBefore + 1);
      assert.equal(c.countLines(rTrace, '\tmodel-predict\tfinished count='), predBefore + 1);
      return { rankerInodeReloaded: true };
    });

    await c.check('model directory inode swap triggers deterministic resident reload', async () => {
      const predBefore = c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count=');
      const verifyBefore = c.countLines(await c.residentTraceText(resident), '\tmodel-load\tverification-finished files=15');
      const swapDir = `${c.modelDir}.swapdir`;
      const oldDir = `${c.modelDir}.olddir`;
      execFileSync('/bin/cp', ['-cR', c.modelDir, swapDir]);
      execFileSync('/bin/chmod', ['700', swapDir]);
      await rename(c.modelDir, oldDir);
      await rename(swapDir, c.modelDir);
      await rm(oldDir, { recursive: true, force: true });
      const reply = await c.moveAndReply(livePid, c.rightKey);
      assert.match(reply, /edit=true/);
      const rTrace = await c.residentTraceText(resident);
      assert.equal(c.countLines(rTrace, '\tmodel-load\tverification-finished files=15'), verifyBefore + 1);
      assert.equal(c.countLines(rTrace, '\tmodel-predict\tfinished count='), predBefore + 1);
      return { dirSwapReloaded: true };
    });

    await c.check('corrupted manifest blocks stale Tab write, returns 0 predictions, and reloads cleanly after restore', async () => {
      await c.showMarker('single', 4000);
      const originalVal = (await c.status('single')).value;
      const predBefore = c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count=');
      await writeFile(`${manifestPath}.bad`, '{}\n');
      await rename(`${manifestPath}.bad`, manifestPath);
      await until(async () => !(await c.status('single')).marker, 'stale marker invalidated immediately', 2000);
      await c.tabKey();
      await delay(120);
      assert.equal((await c.status('single')).value, originalVal, 'Tab did not write after model invalidation');
      await c.setCaret('single', 3);
      const badReply = await c.moveAndReply(livePid, c.leftKey);
      assert.match(badReply, /edit=false/);
      assert.equal(c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count='), predBefore);
      assert.equal(c.countLines(await c.nativeTrace(livePid), '\tmodel-predict\tfinished count='), 0);

      await writeFile(`${manifestPath}.restore`, originalManifest);
      await rename(`${manifestPath}.restore`, manifestPath);
      const okReply = await c.moveAndReply(livePid, c.rightKey);
      assert.match(okReply, /edit=true/);
      assert.equal(c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count='), predBefore + 1);
      return { staleTabBlocked: true, restoredPrediction: 1 };
    });

    await c.check('content-hash change, truncated manifest, and corrupted ranker.json each fail closed and recover on restore', async () => {
      const predStart = c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count=');

      // Content-hash change
      const mutated = JSON.parse(originalManifest.toString());
      mutated.revision = `${mutated.revision}-mutated`;
      await writeFile(`${manifestPath}.mut`, JSON.stringify(mutated));
      await rename(`${manifestPath}.mut`, manifestPath);
      assert.match(await c.moveAndReply(livePid, c.leftKey), /edit=false/);
      assert.equal(c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count='), predStart);
      await writeFile(`${manifestPath}.ok1`, originalManifest);
      await rename(`${manifestPath}.ok1`, manifestPath);
      assert.match(await c.moveAndReply(livePid, c.rightKey), /edit=true/);
      assert.equal(c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count='), predStart + 1);

      // Truncated manifest
      await writeFile(`${manifestPath}.trunc`, originalManifest.subarray(0, Math.floor(originalManifest.length / 3)));
      await rename(`${manifestPath}.trunc`, manifestPath);
      assert.match(await c.moveAndReply(livePid, c.leftKey), /edit=false/);
      assert.equal(c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count='), predStart + 1);
      await writeFile(`${manifestPath}.ok2`, originalManifest);
      await rename(`${manifestPath}.ok2`, manifestPath);
      assert.match(await c.moveAndReply(livePid, c.rightKey), /edit=true/);
      assert.equal(c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count='), predStart + 2);

      // Corrupted ranker.json
      await writeFile(`${rankerPath}.bad`, Buffer.from('not-json'));
      await rename(`${rankerPath}.bad`, rankerPath);
      assert.match(await c.moveAndReply(livePid, c.leftKey), /edit=false/);
      assert.equal(c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count='), predStart + 2);
      await writeFile(`${rankerPath}.ok`, originalRanker);
      await rename(`${rankerPath}.ok`, rankerPath);
      assert.match(await c.moveAndReply(livePid, c.rightKey), /edit=true/);
      assert.equal(c.countLines(await c.residentTraceText(resident), '\tmodel-predict\tfinished count='), predStart + 3);
      return { recoveredCount: 3 };
    });
  },

  'round3-revoke-pressure-timeout-restart': async (c) => {
    const resident1 = await c.startResident({ cold: false });
    await c.toolbar();
    await c.setCaret('single', 4);
    await c.chord('E');
    await c.showMarker('single', 12000);
    const livePid = await c.nativePID();

    await c.check('field revocation during withheld reply cancels in-flight work and re-enable recovers immediately', async () => {
      const predBefore = c.countLines(await c.residentTraceText(resident1), '\tmodel-predict\tfinished count=');
      await writeFile(`${c.logs}/withhold-native-reply`, '3000');
      await c.rightKey();
      await until(async () => (await c.nativeTrace(livePid)).includes('reply-withheld duration=3000'), 'withheld reply', 4000);
      await c.chord('E'); // revoke
      await delay(250);
      assert.equal((await c.status('single')).marker, false, 'marker cleared on revoke');
      const t0 = performance.now();
      await c.chord('E'); // re-enable immediately (must not wait 3s or 12s!)
      await c.showMarker('single', 4000);
      const reenableMs = Math.round((performance.now() - t0) * 100) / 100;
      assert.equal(c.countLines(await c.residentTraceText(resident1), '\tmodel-predict\tfinished count='), predBefore + 1);
      return { reenableMs };
    });

    await c.check('warning pressure keeps serving direct edits; critical pressure evicts & denies; normal recovers automatically without rewarm', async () => {
      await c.residentCommand('warning');
      const warnReply = await c.moveAndReply(livePid, c.leftKey);
      assert.match(warnReply, /edit=true/);

      await c.residentCommand('pressure');
      await until(async () => (await c.residentTraceText(resident1)).includes('unload reason=chrome-resident-pressure pack=true'), 'critical eviction', 4000);
      const predBefore = c.countLines(await c.residentTraceText(resident1), '\tmodel-predict\tfinished count=');
      const critReply = await c.moveAndReply(livePid, c.rightKey);
      assert.match(critReply, /edit=false/);
      assert.equal(c.countLines(await c.residentTraceText(resident1), '\tmodel-predict\tfinished count='), predBefore);
      assert.equal(c.countLines(await c.nativeTrace(livePid), '\tmodel-predict\tfinished count='), 0, 'no local fallback during critical pressure');

      await c.residentCommand('normal');
      const recoveredReply = await c.moveAndReply(livePid, c.leftKey);
      assert.match(recoveredReply, /edit=true/);
      assert.equal(c.countLines(await c.residentTraceText(resident1), '\tmodel-predict\tfinished count='), predBefore + 1);
      return { warningServed: true, criticalDenied: true, autoRecoveredOnNormal: true };
    });

    await c.check('12s worker timeout discards late reply and next request recovers on same port', async () => {
      await writeFile(`${c.logs}/withhold-native-reply`, '14300');
      const repliesBefore = (await c.liveReplies(livePid)).length;
      await c.rightKey();
      await until(async () => (await c.nativeTrace(livePid)).includes('reply-withheld duration=14300'), '14.3s hold active', 4000);
      // Wait for Chrome worker's 12s timeout to fire and send empty cancellation check
      await until(async () => (await c.liveReplies(livePid)).length > repliesBefore, 'timeout cancel reply', 15000);
      assert.equal((await c.status('single')).marker, false, 'no stale marker after 12s timeout');
      // Next request on the same port must recover cleanly
      const recovered = await c.moveAndReply(livePid, c.leftKey);
      assert.match(recovered, /edit=true/);
      await c.showMarker('single', 4000);
      return { timeoutRecovered: true };
    });

    await c.check('resident exit falls back locally, and resident restart seamlessly restores shared inference', async () => {
      await c.stopResident(resident1);
      const localBefore = c.countLines(await c.nativeTrace(livePid), '\tmodel-predict\tfinished count=');
      const fallbackReply = await c.moveAndReply(livePid, c.rightKey);
      assert.match(fallbackReply, /edit=true/);
      const localAfterFallback = c.countLines(await c.nativeTrace(livePid), '\tmodel-predict\tfinished count=');
      assert.equal(localAfterFallback, localBefore + 1, 'local fallback ran 1 prediction after resident exit');

      // Start a brand-new resident process (cold) on the exact same socket path
      const resident2 = await c.startResident({ cold: true });
      const restartReply1 = await c.moveAndReply(livePid, c.leftKey);
      assert.match(restartReply1, /edit=true/);
      assert.equal(c.countLines(await c.residentTraceText(resident2), '\tmodel-predict\tfinished count='), 1, 'restarted resident handled prediction');
      assert.equal(c.countLines(await c.nativeTrace(livePid), '\tmodel-predict\tfinished count='), localAfterFallback, '0 additional local predictions after resident restart');

      const restartReply2 = await c.moveAndReply(livePid, c.rightKey);
      assert.match(restartReply2, /edit=true/);
      assert.equal(c.countLines(await c.residentTraceText(resident2), '\tmodel-predict\tfinished count='), 1, 'warm memo hit on restarted resident');
      return { fallbackLocalPredictions: 1, restartedResidentPid: resident2.pid };
    });
  },
};

const toRun = selectedRound === 'all' ? Object.keys(rounds) : [selectedRound];
for (const name of toRun) {
  assert(rounds[name], `Unknown round: ${name}`);
  await runRound(name, rounds[name]);
}
console.log(JSON.stringify({ event: 'all-rounds-complete', rounds: toRun }));
