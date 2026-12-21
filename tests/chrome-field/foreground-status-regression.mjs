import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdir, mkdtemp, readFile, rename, rm, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as delay } from 'node:timers/promises';

const [chromeBin, appBin, originalModel, outDir] = process.argv.slice(2).map((p) => resolve(p));
assert(chromeBin && appBin && originalModel && outDir,
  'Usage: node foreground-status-regression.mjs <chrome-bin> <app-bin> <model-dir> <out-dir>');

const repoRoot = resolve(fileURLToPath(new URL('../..', import.meta.url)));
const extensionDir = resolve(repoRoot, 'tools/chrome-field/extension');
const quote = (v) => `'${v.replaceAll("'", "'\\''")}'`;

function pidAlive(pid) {
  if (!pid || pid <= 1) return false;
  try {
    const state = execFileSync('/bin/ps', ['-o', 'state=', '-p', String(pid)], { encoding: 'utf8' }).trim();
    return !!state && !state.startsWith('Z');
  } catch { return false; }
}

async function waitExit(pid, timeoutMs = 4000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (!pidAlive(pid)) return true;
    await delay(40);
  }
  return !pidAlive(pid);
}

async function until(fn, label, duration = 15000) {
  const start = performance.now();
  const end = Date.now() + duration;
  do {
    const value = await fn();
    if (value) return value;
    await delay(25);
  } while (Date.now() < end);
  throw new Error(`Timed out (${Math.round(performance.now() - start)}ms): ${label}`);
}

function stats(samples) {
  const sorted = [...samples].sort((a, b) => a - b);
  const n = sorted.length;
  const pick = (p) => sorted[Math.min(n - 1, Math.max(0, Math.ceil(p * n) - 1))];
  return {
    n,
    minMs: Math.round(sorted[0] * 100) / 100,
    p50Ms: Math.round(pick(0.50) * 100) / 100,
    p95Ms: Math.round(pick(0.95) * 100) / 100,
    maxMs: Math.round(sorted[n - 1] * 100) / 100,
    samplesMs: samples.map((v) => Math.round(v * 100) / 100),
  };
}

function getFrontmostBundleID() {
  try {
    return execFileSync('/usr/bin/osascript', [
      '-e', 'tell application "System Events" to get bundle identifier of first application process whose frontmost is true',
    ], { encoding: 'utf8' }).trim();
  } catch { return ''; }
}

function activateBundleID(id) {
  if (!id) return;
  try { execFileSync('/usr/bin/osascript', ['-e', `tell application id "${id}" to activate`], { stdio: 'ignore' }); } catch {}
}

const originalFrontBundleID = getFrontmostBundleID();
await rm(outDir, { recursive: true, force: true });
await mkdir(outDir, { recursive: true, mode: 0o700 });
const profile = await mkdtemp(`${outDir}/profile-`);
const logs = await mkdtemp(`${outDir}/run-`);
const privateHome = `${logs}/native-home`;
const scratchSocketDir = await mkdtemp('/private/tmp/nc-fg48.');
const residentSocket = `${scratchSocketDir}/proofread.sock`;
const policyFile = `${scratchSocketDir}/browser.sb`;
const chromeWrapper = `${scratchSocketDir}/chrome-fg`;
const fgAuditBin = `${scratchSocketDir}/fg-audit`;

// Compile tiny foreground window verifier into scratch directory.
const fgAuditSrc = `${scratchSocketDir}/fg-audit.swift`;
await writeFile(fgAuditSrc, `import AppKit
import CoreGraphics
import Foundation
let args = CommandLine.arguments
guard args.count == 3, let pid = Int32(args[2]) else { exit(2) }
if args[1] == "activate" {
    let ok = NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows, .activateIgnoringOtherApps]) ?? false
    print(ok ? "true" : "false")
    exit(0)
}
if args[1] == "check" {
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let wins = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []).compactMap { item -> [String: Any]? in
        guard let owner = item[kCGWindowOwnerPID as String] as? Int32, owner == pid,
              (item[kCGWindowLayer as String] as? Int ?? 0) == 0 else { return nil }
        return ["id": item[kCGWindowNumber as String] ?? 0, "bounds": item[kCGWindowBounds as String] ?? [:]]
    }
    let out: [String: Any] = ["frontmost": front == pid, "frontPID": front ?? -1, "windowCount": wins.count, "windows": wins]
    print(String(decoding: try! JSONSerialization.data(withJSONObject: out), as: UTF8.self))
    exit(0)
}
exit(2)
`);
execFileSync('/usr/bin/swiftc', ['-O', '-o', fgAuditBin, fgAuditSrc], { stdio: 'ignore' });
const activatePID = (pid) => { try { execFileSync(fgAuditBin, ['activate', String(pid)], { stdio: 'ignore' }); } catch {} };
const checkOnscreen = (pid) => JSON.parse(execFileSync(fgAuditBin, ['check', String(pid)], { encoding: 'utf8' }).trim());

const index = JSON.parse(await readFile(resolve(appBin, '../../Resources/proofread-model-index.json'), 'utf8'));
const storeDir = `${privateHome}/Library/Application Support/NotesCopilot/ProofreadingModels`;
const modelDir = `${storeDir}/${index.revision}-${index.modelManifestSHA256}`;
await mkdir(storeDir, { recursive: true, mode: 0o700 });
execFileSync('/bin/cp', ['-cR', originalModel, modelDir]);
execFileSync('/bin/chmod', ['700', modelDir]);
const manifestPath = `${modelDir}/manifest.json`;
const originalManifest = await readFile(manifestPath);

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

const html = `<!doctype html>
<html lang="zh-Hans"><meta charset="utf-8"><title>Chrome Field Foreground Status Regression</title>
<style>
  body { margin: 36px; font: 16px system-ui; }
  label { display: block; margin: 28px 0; }
  input, textarea { width: 520px; padding: 6px; font: inherit; }
</style>
<form id="search-form">
  <label>Web Search (type=search) <input id="web-search" type="search" autocomplete="on" placeholder="搜索网页"></label>
  <label>Text Search (role=searchbox) <input id="text-search" type="text" role="searchbox" name="q" autocomplete="on" placeholder="搜索"></label>
  <label>Ordinary Input <input id="ordinary" type="text" value=""></label>
  <label>Next Input <input id="next" type="text" value="下一个输入框"></label>
  <label>Multiline <textarea id="multi" rows="3"></textarea></label>
</form>
<form id="secret-form">
  <label>Password <input id="pwd" type="password" autocomplete="current-password"></label>
</form>
</html>`;

const server = createServer((req, res) => {
  if (req.url === '/field' && req.method === 'GET') {
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' }).end(html);
    return;
  }
  if (req.url === '/v1/chat/completions' && req.method === 'POST') {
    let raw = '';
    req.on('data', (c) => { raw += c; });
    req.on('end', () => {
      res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({
        choices: [{ message: { role: 'assistant', content: '普通写作润色完成稿。' } }],
      }));
    });
    return;
  }
  res.writeHead(404).end();
});
await new Promise((ready) => server.listen(0, '127.0.0.1', ready));
const origin = `http://127.0.0.1:${server.address().port}`;
const writingEndpoint = `${origin}/v1`;

// REAL FOREGROUND VISIBLE CHROME WINDOW (NO --headless!)
const chrome = spawn(chromeWrapper, [
  '--window-position=140,80', '--window-size=1040,760',
  '--remote-debugging-pipe', '--enable-unsafe-extension-debugging',
  '--disable-background-timer-throttling', '--disable-renderer-backgrounding', '--disable-backgrounding-occluded-windows',
  '--no-first-run', '--no-default-browser-check', '--disable-background-networking', '--disable-component-update',
  '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
  `--user-data-dir=${profile}`, 'about:blank',
], {
  env: {
    ...process.env, HOME: privateHome, CFFIXED_USER_HOME: privateHome,
    TMPDIR: `${logs}/`, NC_CHROME_TEST_RESIDENT_SOCKET: residentSocket,
  },
  stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe'],
});

let stderr = '';
chrome.stderr.setEncoding('utf8').on('data', (c) => { stderr += c; });
let seq = 0, buf = '';
const pending = new Map();
const chromeExited = new Promise((done) => chrome.once('exit', (code, signal) => {
  for (const w of pending.values()) w.reject(new Error('Chrome exited'));
  done({ code, signal });
}));
chrome.stdio[4].setEncoding('utf8').on('data', (chunk) => {
  buf += chunk;
  let end;
  while ((end = buf.indexOf('\0')) >= 0) {
    const reply = JSON.parse(buf.slice(0, end));
    buf = buf.slice(end + 1);
    const w = pending.get(reply.id);
    if (w) reply.error ? w.reject(new Error(JSON.stringify(reply.error))) : w.resolve(reply.result);
  }
});
const send = (method, params = {}, sessionId) => new Promise((res, rej) => {
  const id = ++seq;
  const timer = setTimeout(() => rej(new Error(`CDP timeout: ${method}`)), 12000);
  const done = (fn, val) => { clearTimeout(timer); pending.delete(id); fn(val); };
  pending.set(id, { resolve: (r) => done(res, r), reject: (e) => done(rej, e) });
  chrome.stdio[3].write(`${JSON.stringify({ id, method, params, sessionId })}\0`, (err) => { if (err) done(rej, err); });
});

let residentHandle = null;
let targetId = null;
let extensionID = null;
let extensionOrigin = null;
const cases = [];

let residentCounter = 0;
async function startResident({ cold = false } = {}) {
  residentCounter += 1;
  const traceFile = `${logs}/resident-${residentCounter}.trace`;
  const readyFile = `${logs}/resident-${residentCounter}.ready`;
  const args = ['-f', policyFile, appBin, '--resident-chrome-fixture', residentSocket, modelDir, readyFile, extensionOrigin];
  if (cold) args.push('--cold');
  const proc = spawn('/usr/bin/sandbox-exec', args, {
    env: {
      ...process.env, HOME: privateHome, CFFIXED_USER_HOME: privateHome, TMPDIR: `${logs}/`,
      NC_INLINE_PROOFREAD_TRACE: '1', NC_INLINE_PROOFREAD_TRACE_FILE: traceFile,
    },
    stdio: ['ignore', 'ignore', 'pipe'],
  });
  proc.stderr.on('data', (c) => { stderr += c; });
  const exitPromise = new Promise((done) => proc.once('exit', (code, signal) => done({ code, signal })));
  await until(async () => {
    if (!pidAlive(proc.pid)) throw new Error('resident exited before ready');
    return await readFile(readyFile, 'utf8').catch(() => '');
  }, 'resident ready', 30000);
  return { proc, pid: proc.pid, traceFile, exitPromise };
}

async function stopResident(handle) {
  if (!handle || !pidAlive(handle.pid)) return;
  handle.proc.kill('SIGTERM');
  await Promise.race([handle.exitPromise, delay(4000)]);
  if (pidAlive(handle.pid)) { handle.proc.kill('SIGKILL'); await waitExit(handle.pid, 2000); }
}

const aliveNativePIDs = async () => {
  const raw = await readFile(`${logs}/native-processes`, 'utf8').catch(() => '');
  return [...new Set(raw.split('\n').map((l) => Number(l.split(' ')[0])).filter((n) => n > 1 && pidAlive(n)))];
};
const check = async (name, fn) => {
  const t0 = performance.now();
  try {
    const details = await fn();
    const row = { name, passed: true, durationMs: Math.round((performance.now() - t0) * 100) / 100, ...details };
    cases.push(row);
    console.log(JSON.stringify(row));
  } catch (error) {
    const row = { name, passed: false, durationMs: Math.round((performance.now() - t0) * 100) / 100, error: String(error?.stack ?? error) };
    cases.push(row);
    console.log(JSON.stringify(row));
    throw error;
  }
};

let report = {};
let coldUnderlineMs = null;
const warmUnderlineSamples = [];
let pinyinCommitUnderlineMs = null;

try {
  const browser = await send('Browser.getVersion');
  const loaded = await send('Extensions.loadUnpacked', { path: extensionDir });
  extensionID = loaded.id;
  extensionOrigin = `chrome-extension://${extensionID}/`;

  await mkdir(`${profile}/NativeMessagingHosts`, { recursive: true, mode: 0o700 });
  const hostScript = `${logs}/native-host`;
  await writeFile(hostScript,
    `#!/bin/sh\n` +
    `printf '%s' "$$" > ${quote(`${logs}/native.pid`)}\n` +
    `printf '%s %s\\n' "$$" "$PPID" >> ${quote(`${logs}/native-processes`)}\n` +
    `export NC_CHROME_FIELD_FIXTURE=${quote(logs)} NC_CHROME_FIELD_LANE=writing\n` +
    `export NC_CHROME_WRITING_TEST_ENDPOINT=${quote(writingEndpoint)}\n` +
    `export HOME=${quote(privateHome)} CFFIXED_USER_HOME=${quote(privateHome)} TMPDIR=${quote(`${logs}/`)}\n` +
    `export NC_CHROME_TEST_RESIDENT_SOCKET=${quote(residentSocket)}\n` +
    `export NC_INLINE_PROOFREAD_TRACE=1 NC_INLINE_PROOFREAD_TRACE_FILE=${quote(`${logs}/host`)}-$$.trace\n` +
    `exec ${quote(appBin)} --chrome-field-host ${quote(extensionOrigin)} ${quote(modelDir)} "$@"\n`,
    { mode: 0o700 });
  await writeFile(`${profile}/NativeMessagingHosts/com.notescopilot.chrome_field.json`, JSON.stringify({
    name: 'com.notescopilot.chrome_field', description: 'issue48 foreground regression',
    path: hostScript, type: 'stdio', allowed_origins: [extensionOrigin],
  }), { mode: 0o600 });

  residentHandle = await startResident({ cold: true });

  const { targetInfos } = await send('Target.getTargets');
  targetId = targetInfos.find((t) => t.type === 'page').targetId;
  const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
  const page = (method, params) => send(method, params, sessionId);
  await page('Runtime.enable');
  const read = async (expression) => {
    const { result, exceptionDetails } = await page('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
    assert(!exceptionDetails, result?.description ?? JSON.stringify(exceptionDetails));
    return result.value;
  };
  await page('Page.navigate', { url: `${origin}/field` });
  await until(() => read('document.title === "Chrome Field Foreground Status Regression"'), 'page loaded');
  await page('Page.bringToFront');
  activatePID(chrome.pid);
  await delay(350);

  const fgCheck = await read('({hasFocus: document.hasFocus(), visibility: document.visibilityState})');
  const winInfo = await send('Browser.getWindowForTarget', { targetId });
  const osCheck = checkOnscreen(chrome.pid);
  assert.equal(fgCheck.hasFocus, true, 'Chrome window must have real foreground focus');
  assert.equal(fgCheck.visibility, 'visible', 'Chrome document must be visible');
  assert.equal(winInfo.bounds.windowState, 'normal', 'Chrome window must be normal onscreen window');
  assert(osCheck.windowCount > 0 && osCheck.frontmost, `Chrome must be frontmost: ${JSON.stringify(osCheck)}`);

  // Observe exact requestAnimationFrame paint timestamp for red underline (.notescopilot-chrome-underline)
  await read(`(() => {
    window.__ncUnderlinePaintTs = null;
    const obs = new MutationObserver((muts) => {
      for (const m of muts) {
        for (const node of m.addedNodes) {
          if (node.nodeType === 1 && node.classList?.contains('notescopilot-chrome-underline')) {
            requestAnimationFrame(() => { window.__ncUnderlinePaintTs = performance.now(); });
          }
        }
      }
    });
    obs.observe(document.documentElement, { childList: true });
    return true;
  })()`);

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
  const hover = async (id, click = false) => {
    const [x, y] = await read(`(() => { const r = document.getElementById(${JSON.stringify(id)}).getBoundingClientRect(); return [r.left + 14, r.top + 14]; })()`);
    await page('Input.dispatchMouseEvent', { type: 'mouseMoved', x: x + 3, y: y + 2 });
    await page('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y });
    if (click) {
      await page('Input.dispatchMouseEvent', { type: 'mousePressed', x, y, button: 'left', clickCount: 1 });
      await page('Input.dispatchMouseEvent', { type: 'mouseReleased', x, y, button: 'left', clickCount: 1 });
    }
  };
  const moveAway = () => page('Input.dispatchMouseEvent', { type: 'mouseMoved', x: 6, y: 6 });
  const ui = (id) => read(`(() => {
    const el = document.getElementById(${JSON.stringify(id)});
    const st = document.querySelector('.notescopilot-chrome-state');
    const ul = document.querySelector('.notescopilot-chrome-underline');
    const mk = document.querySelector('.notescopilot-chrome-suggestion');
    return {
      value: el.value, start: el.selectionStart, end: el.selectionEnd,
      focus: document.activeElement?.id ?? null,
      state: st?.getAttribute('data-nc-state') ?? null,
      reason: st?.getAttribute('data-nc-reason') ?? null,
      underline: !!ul,
      underlineRect: ul ? { width: Math.round(ul.getBoundingClientRect().width), height: Math.round(ul.getBoundingClientRect().height) } : null,
      marker: !!mk,
      underlinePaintTs: window.__ncUnderlinePaintTs,
      hasFocus: document.hasFocus(),
    };
  })()`);

  await toolbar();
  await delay(350);

  // 1. Web search box (<input type="search">) typing "这是什么六成" shows checking -> checked (no_suggestions)
  await check('web search box (<input type=search>) shows checking -> checked for "这是什么六成"', async () => {
    await hover('web-search', true);
    await chord('E');
    await until(async () => { const s = await ui('web-search'); return s.state === 'checked' && s.reason === 'no_han'; }, 'web-search lease owned', 8000);
    await moveAway();
    await page('Input.insertText', { text: '这是什么六成' });
    const duringCheck = await until(async () => {
      const s = await ui('web-search');
      return s.state === 'checking' || s.state === 'checked' ? s : null;
    }, 'checking or checked state', 4000);
    const final = await until(async () => {
      const s = await ui('web-search');
      return s.state === 'checked' && s.reason === 'no_suggestions' ? s : null;
    }, 'checked no_suggestions for 这是什么六成', 15000);
    assert.equal(final.underline, false, 'no red underline when 0 suggestions');
    assert.equal(final.marker, false);
    return { sawState: duringCheck.state, finalState: final.state, finalReason: final.reason, value: final.value };
  });

  // 2. Cold input-to-red-underline paint WITHOUT mouse hover on <input type="search">
  await check('cold input-to-underline paint WITHOUT hover + unhovered Tab stays native', async () => {
    await stopResident(residentHandle);
    residentHandle = await startResident({ cold: true });
    await read(`(() => { const el = document.getElementById('web-search'); el.focus(); el.value = ''; el.setSelectionRange(0, 0); window.__ncUnderlinePaintTs = null; return true; })()`);
    await delay(250);
    await moveAway();
    const t0 = await read('performance.now()');
    await page('Input.insertText', { text: '冷启审批留成需要重新确认。' });
    const painted = await until(async () => {
      const s = await ui('web-search');
      return s.underline && s.state === 'suggestion' && s.underlinePaintTs !== null ? s : null;
    }, 'cold red underline painted without hover', 15000);
    coldUnderlineMs = Math.round((painted.underlinePaintTs - t0) * 100) / 100;
    assert.equal(painted.marker, false, 'hover-only Tab card stays hidden without hover');
    // Unhovered Tab must navigate to next input without editing!
    await tabKey();
    const afterTab = await ui('web-search');
    assert.equal(afterTab.value, '冷启审批留成需要重新确认。', 'unhovered Tab must not rewrite text');
    assert.equal(afterTab.focus, 'text-search', 'unhovered Tab must move focus natively');
    // Safe blur: underline & state cleared when focus moved away
    assert.equal(afterTab.underline, false, 'blur/focusout must clear underline');
    assert.equal(afterTab.state, null, 'blur/focusout must clear state badge');
    return { coldUnderlineMs, underlineRect: painted.underlineRect };
  });

  // 3. Warm input-to-red-underline paint latency (n=10) WITHOUT hover on <input type="text" role="searchbox">
  await check('warm input-to-underline paint latency (n=10) on role=searchbox without hover', async () => {
    await hover('text-search', true);
    await chord('E');
    await until(async () => { const s = await ui('text-search'); return s.state === 'checked' && s.reason === 'no_han'; }, 'text-search lease owned', 8000);
    await moveAway();
    const prefixes = ['第一句', '第二句', '第三句', '第四句', '第五句', '第六句', '第七句', '第八句', '第九句', '第十句'];
    for (const prefix of prefixes) {
      await read(`(() => { const el = document.getElementById('text-search'); el.focus(); el.value = ''; el.setSelectionRange(0, 0); window.__ncUnderlinePaintTs = null; return true; })()`);
      await delay(50);
      const t0 = await read('performance.now()');
      await page('Input.insertText', { text: `${prefix}审批留成需要重新确认。` });
      const painted = await until(async () => {
        const s = await ui('text-search');
        return s.underline && s.state === 'suggestion' && s.underlinePaintTs !== null ? s : null;
      }, `warm underline ${prefix}`, 10000);
      warmUnderlineSamples.push(painted.underlinePaintTs - t0);
    }
    return { warmUnderline: stats(warmUnderlineSamples) };
  });

  // 4. Insert (Ctrl+Shift+I), Replace (Ctrl+Shift+R), Hovered Tab, and 1-step Undo
  await check('Insert / Replace / Hovered Tab + 1-step native Undo', async () => {
    await hover('ordinary', true);
    await chord('E');
    await until(async () => { const s = await ui('ordinary'); return s.state === 'checked' && s.reason === 'no_han'; }, 'ordinary lease owned', 8000);
    const base = '前。审批留成需要重新确认。后。';
    await read(`(() => { const el = document.getElementById('ordinary'); el.focus(); el.value = ${JSON.stringify(base)}; el.setSelectionRange(2, 2); return true; })()`);
    await until(async () => (await ui('ordinary')).underline, 'underline ready for insert', 8000);
    // Caret Ctrl+Shift+I insert + 1-step Undo
    await chord('I');
    await until(async () => (await ui('ordinary')).value === '前。审批流程需要重新确认。审批留成需要重新确认。后。', 'caret insert', 4000);
    await undoKey();
    await until(async () => (await ui('ordinary')).value === base, 'caret insert 1-step Undo', 3000);

    // Selection Ctrl+Shift+R replace + 1-step Undo
    await read(`(() => { const el = document.getElementById('ordinary'); el.focus(); el.setSelectionRange(2, 13); return true; })()`);
    await until(async () => (await ui('ordinary')).underline, 'underline ready for replace', 8000);
    await chord('R');
    await until(async () => (await ui('ordinary')).value === '前。审批流程需要重新确认。后。', 'selection replace', 4000);
    await undoKey();
    await until(async () => (await ui('ordinary')).value === base, 'selection replace 1-step Undo', 3000);

    // Hovered Tab accept + 1-step Undo
    await read(`(() => { const el = document.getElementById('ordinary'); el.focus(); el.setSelectionRange(3, 3); return true; })()`);
    await hover('ordinary');
    await until(async () => { const s = await ui('ordinary'); return s.underline && s.marker; }, 'hovered marker ready for Tab', 8000);
    await tabKey();
    await until(async () => (await ui('ordinary')).value === '前。审批流程需要重新确认。后。', 'hovered Tab replace', 4000);
    await undoKey();
    await until(async () => (await ui('ordinary')).value === base, 'hovered Tab 1-step Undo', 3000);
    return { caretInsertUndo: true, selectionReplaceUndo: true, hoveredTabUndo: true };
  });

  // 5. Pinyin composition (等待上屏), Pinyin cancel, and Pinyin commit -> red underline latency
  await check('Pinyin composition shows 等待上屏, cancel restores cleanly, commit paints red underline', async () => {
    await read(`(() => { const el = document.getElementById('ordinary'); el.focus(); el.value = ''; el.setSelectionRange(0, 0); return true; })()`);
    await delay(100);
    await moveAway();
    // Start composition via CDP Input.imeSetComposition (real Blink IME composition events!)
    await page('Input.imeSetComposition', { text: 'liucheng', selectionStart: 8, selectionEnd: 8 });
    const composing = await until(async () => {
      const s = await ui('ordinary');
      return s.state === 'composing' ? s : null;
    }, 'composing state (等待上屏)', 3000);
    assert.equal(composing.underline, false);
    // Ctrl+Shift+I must not write during composition
    await chord('I');
    await delay(80);
    // Cancel composition (revert to empty)
    await page('Input.imeSetComposition', { text: '', selectionStart: 0, selectionEnd: 0 });
    await read(`(() => { const el = document.getElementById('ordinary'); el.dispatchEvent(new CompositionEvent('compositionend', { data: '', bubbles: true })); return true; })()`);
    const afterCancel = await until(async () => {
      const s = await ui('ordinary');
      return s.state === 'checked' && s.reason === 'no_han' ? s : null;
    }, 'post-cancel state', 3000);
    assert.equal(afterCancel.underline, false);

    // Start new Pinyin composition and COMMIT typo sentence
    await page('Input.imeSetComposition', { text: 'shenpiliucheng', selectionStart: 14, selectionEnd: 14 });
    await until(async () => (await ui('ordinary')).state === 'composing', 'second composing state', 3000);
    await read('window.__ncUnderlinePaintTs = null; true');
    const commitT0 = await read('performance.now()');
    await page('Input.insertText', { text: '审批留成需要重新确认。' });
    const afterCommit = await until(async () => {
      const s = await ui('ordinary');
      return s.underline && s.state === 'suggestion' && s.underlinePaintTs !== null ? s : null;
    }, 'red underline after Pinyin commit', 10000);
    pinyinCommitUnderlineMs = Math.round((afterCommit.underlinePaintTs - commitT0) * 100) / 100;
    return { sawComposing: true, cancelState: afterCancel.state, pinyinCommitUnderlineMs };
  });

  // 6. Local model not ready / corrupted -> explicit model_unavailable reason + recovery
  await check('local model unavailable surfaces model_unavailable reason and recovers after restore', async () => {
    const broken = JSON.parse(originalManifest.toString());
    broken.revision = 'broken-fixture';
    await writeFile(`${manifestPath}.bad`, JSON.stringify(broken));
    await rename(`${manifestPath}.bad`, manifestPath);
    try {
      await read(`(() => { const el = document.getElementById('ordinary'); el.focus(); el.value = '请核对审批留成'; el.setSelectionRange(7, 7); return true; })()`);
      await page('Input.insertText', { text: '细节' });
      const unavailable = await until(async () => {
        const s = await ui('ordinary');
        return s.state === 'unavailable' && s.reason === 'model_unavailable' ? s : null;
      }, 'model_unavailable status', 8000);
      assert.equal(unavailable.underline, false, 'no underline when model unavailable');
    } finally {
      await writeFile(`${manifestPath}.ok`, originalManifest);
      await rename(`${manifestPath}.ok`, manifestPath);
    }
    await page('Input.insertText', { text: '。' });
    const recovered = await until(async () => {
      const s = await ui('ordinary');
      return s.underline && s.state === 'suggestion' ? s : null;
    }, 'recovered underline after model restore', 10000);
    return { sawModelUnavailable: true, recoveredUnderline: recovered.underline };
  });

  // 7. Normal writing (Ctrl+Shift+U) + Replace + 1-step Undo
  await check('normal writing (Ctrl+Shift+U) + Replace + 1-step Undo in foreground Chrome', async () => {
    const beforeVal = '前。审批留成需要重新确认。后。';
    await read(`(() => { const el = document.getElementById('ordinary'); el.focus(); el.value = ${JSON.stringify(beforeVal)}; el.setSelectionRange(2, 13); return true; })()`);
    await delay(100);
    await chord('U');
    const panelEvents = async () => (await readFile(`${logs}/writing-panels.jsonl`, 'utf8').catch(() => ''))
      .split('\n').filter(Boolean).map((l) => JSON.parse(l));
    const menuEvent = await until(async () => (await panelEvents()).find((e) => e.phase === 'menu'), 'writing menu', 8000);
    await writeFile(`${logs}/${menuEvent.id}.writing`, JSON.stringify({ key: 'r', sequence: '1' }));
    await until(async () => (await panelEvents()).find((e) => e.id === menuEvent.id && e.phase === 'review' && e.result === '普通写作润色完成稿。'), 'writing review', 8000);
    await writeFile(`${logs}/${menuEvent.id}.writing`, JSON.stringify({ key: 'r', sequence: '2' }));
    await until(async () => (await ui('ordinary')).value === '前。普通写作润色完成稿。后。', 'writing writeback', 8000);
    await undoKey();
    await until(async () => (await ui('ordinary')).value === beforeVal, 'writing 1-step Undo', 4000);
    return { writingAppliedAndUndone: true };
  });

  // 8. Password field shows explicit ineligible reason without enabling
  await check('password field shows ineligible reason and stays protected', async () => {
    await hover('pwd', true);
    await chord('E');
    const st = await until(async () => {
      const s = await ui('pwd');
      return s.state === 'unavailable' && s.reason === 'ineligible' ? s : null;
    }, 'password ineligible reason', 4000);
    assert.equal(st.underline, false);
    return { state: st.state, reason: st.reason };
  });

  // 9. Extension / native host unexpected disconnect -> explicit disconnected state & recovery on re-enable
  await check('unexpected native host disconnect surfaces disconnected state and re-enabling recovers', async () => {
    await hover('ordinary', true);
    await read(`(() => { const el = document.getElementById('ordinary'); el.focus(); el.value = '审批留成需要重新确认。'; el.setSelectionRange(11, 11); return true; })()`);
    await until(async () => (await ui('ordinary')).underline, 'underline before disconnect', 8000);
    const livePids = await aliveNativePIDs();
    assert(livePids.length >= 1, 'expected running native host pid');
    for (const livePid of livePids) {
      process.kill(livePid, 'SIGKILL');
      await waitExit(livePid, 3000);
    }
    const disconnected = await until(async () => {
      const s = await ui('ordinary');
      return s.state === 'disconnected' && s.reason === 'disconnected' ? s : null;
    }, 'disconnected state UI', 5000);
    assert.equal(disconnected.underline, false, 'underline cleared on disconnect');
    // Re-authorize via toolbar + Ctrl+Shift+E recovers immediately
    await toolbar();
    await delay(350);
    await hover('ordinary', true);
    await chord('E');
    const recovered = await until(async () => {
      const s = await ui('ordinary');
      return s.underline && s.state === 'suggestion' ? s : null;
    }, 'recovered underline after re-authorize', 10000);
    return { sawDisconnected: true, recoveredUnderline: recovered.underline };
  });

  report = {
    mode: 'real-foreground-chrome',
    browser: browser.product,
    chromePID: chrome.pid,
    foregroundFocusVerified: fgCheck,
    onscreenWindow: osCheck,
    coldInputToUnderlineMs: coldUnderlineMs,
    warmInputToUnderline: stats(warmUnderlineSamples),
    pinyinCommitToUnderlineMs: pinyinCommitUnderlineMs,
    cases,
    passed: cases.every((c) => c.passed),
  };
} finally {
  if (targetId) await send('Target.closeTarget', { targetId }).catch(() => {});
  await send('Browser.close').catch(() => {});
  await Promise.race([chromeExited, delay(4000)]);
  if (pidAlive(chrome.pid)) { chrome.kill('SIGKILL'); await waitExit(chrome.pid, 2000); }
  await stopResident(residentHandle);
  const nativeProcText = await readFile(`${logs}/native-processes`, 'utf8').catch(() => '');
  const nativePids = [...new Set(nativeProcText.split('\n').map((l) => Number(l.split(' ')[0])).filter((n) => n > 1))];
  for (const pid of nativePids) {
    if (pidAlive(pid)) { try { process.kill(pid, 'SIGTERM'); } catch {} await waitExit(pid, 2000); }
  }
  await new Promise((done) => server.close(done));
  await rm(scratchSocketDir, { recursive: true, force: true });
  await rm(profile, { recursive: true, force: true });
  activateBundleID(originalFrontBundleID);
  const stillAlive = [chrome.pid, residentHandle?.pid, ...nativePids].filter((p) => p && pidAlive(p));
  report.cleanup = { stillAlive, originalFrontBundleIDRestored: originalFrontBundleID, serverListening: server.listening };
  await writeFile(`${outDir}/report.json`, JSON.stringify(report, null, 2));
  await writeFile(`${outDir}/chrome.stderr`, stderr);
  console.log('=== SUMMARY ===');
  console.log(JSON.stringify({
    mode: report.mode,
    passed: report.passed,
    coldInputToUnderlineMs: report.coldInputToUnderlineMs,
    warmInputToUnderline: report.warmInputToUnderline,
    pinyinCommitToUnderlineMs: report.pinyinCommitToUnderlineMs,
    cleanup: report.cleanup,
  }, null, 2));
  if (!report.passed || stillAlive.length > 0) process.exitCode = 1;
}
