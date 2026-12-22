import assert from 'node:assert/strict';
import {execFileSync, spawn} from 'node:child_process';
import {createServer} from 'node:http';
import {homedir} from 'node:os';
import {access, mkdir, readFile, rename, stat, symlink, unlink, writeFile} from 'node:fs/promises';
import {dirname, join, resolve} from 'node:path';
import {setTimeout as pause} from 'node:timers/promises';

const [chromeBin, root] = process.argv.slice(2).map(value => resolve(value));
assert(chromeBin && root);
const home = join(root, 'isolated-home');
const chromeProfile = join(root, 'chrome-dev-profile');
const hosts = join(home, 'Library/Application Support/Google/Chrome/NativeMessagingHosts');
const registry = join(hosts, 'com.notescopilot.chrome_field.json');
const standard = join(root, 'standard/NotesCopilot.app');
let installed = join(root, 'Installed Apps/NotesCopilot.app');
const fixture = join(root, 'settings-fixture');
const profile = join(root, 'isolation.sb');
const unpacked = join(root, 'unpacked-dev-fixture');
const nativeName = 'com.notescopilot.chrome_field';
const executable = app => join(app, 'Contents/MacOS/NotesCopilot');
const plist = app => join(app, 'Contents/Info.plist');
const actualLibrary = join(homedir(), 'Library');
const env = {
  PATH: '/usr/bin:/bin', HOME: home, CFFIXED_USER_HOME: home, TMPDIR: join(root, 'tmp'),
};
assert(!home.startsWith(actualLibrary + '/'));
for (const path of [home, env.TMPDIR, unpacked, dirname(installed), chromeProfile, hosts]) {
  await mkdir(path, {recursive: true});
}
// Stable Chrome permits CDP only with a non-default profile. Share only the isolated
// host directory with that profile so Chrome reads the exact manifest that the app manages.
await symlink(hosts, join(chromeProfile, 'NativeMessagingHosts'));
await writeFile(profile, [
  '(version 1)', '(allow default)', '(deny network-outbound)',
  '(allow network-outbound (remote ip "localhost:*"))', '(allow network-bind (local ip "localhost:*"))',
  '(deny appleevent-send)',
  '(deny file-read-data file-write* (subpath ' + JSON.stringify(actualLibrary) + '))',
  '(deny file-write* (subpath "/Library/Google/Chrome"))'
].join('\n') + '\n');
const sandbox = '/usr/bin/sandbox-exec';
const run = (bin, args = []) => execFileSync(sandbox, ['-f', profile, bin, ...args], {
  env, encoding: 'utf8', timeout: 15000, input: '', stdio: ['pipe', 'pipe', 'pipe']
}).trim();
const log = (event, data = {}) => console.log(JSON.stringify({event, ...data}));
const command = (verb, app = installed) => run(fixture, [app, verb]);
const status = (app = installed) => run(executable(app), ['--chrome-field-connection-status']);
const disconnect = (app = installed) => run(executable(app), ['--chrome-field-disconnect']);
const absent = async file => assert.rejects(access(file), {code: 'ENOENT'});
async function check(name, work) {
  const evidence = await work();
  log('pass', {name, evidence});
}
function rejectInvocation(app, args) {
  assert.throws(() => run(executable(app), args), error => error.status === 2 && error.stdout === '');
}
const manifest = () => readFile(registry, 'utf8').then(JSON.parse);
const shell = (bin, args) => execFileSync(bin, args, {encoding: 'utf8', timeout: 25000});
function installFixture(id, build) {
  shell('/usr/bin/ditto', [standard, installed]);
  for (const setting of [
    'Add :NCChromeWebStoreExtensionID string ' + id,
    'Add :NCChromeFieldDevelopmentBuild bool true',
    'Set :CFBundleVersion ' + build
  ]) shell('/usr/libexec/PlistBuddy', ['-c', setting, plist(installed)]);
  shell('/usr/bin/codesign', ['--force', '--sign', '-', installed]);
  shell('/usr/bin/codesign', ['--verify', '--deep', '--strict', installed]);
}

await check('untouched app has no store ID or developer entry', async () => {
  assert.equal(status(standard), 'noRelease');
  const fakeOrigin = 'chrome-extension://' + 'a'.repeat(32) + '/';
  rejectInvocation(standard, [fakeOrigin]);
  rejectInvocation(standard, ['--chrome-field-host', fakeOrigin, '--installed-model', fakeOrigin]);
  await absent(registry);
  return command('render', standard);
});
shell('/usr/bin/ditto', ['-x', '-k', join(root, 'extension.zip'), unpacked]);
const extensionManifest = JSON.parse(await readFile(join(unpacked, 'manifest.json')));
const alternate = join(root, 'second-dev-fixture');
shell('/usr/bin/ditto', [unpacked, alternate]);

const requestedURLs = [];
const handler = (request, response) => {
  requestedURLs.push(request.url);
  if (request.url !== '/field') return response.writeHead(404).end();
  return response.writeHead(200, {'content-type': 'text/html; charset=utf-8'}).end(
    '<title>Chrome release fixture</title><input id="field" value="审批留成需要重新确认。"><input id="next">'
  );
};
const server = createServer(handler);
await new Promise(ready => server.listen(0, '127.0.0.1', ready));
const pageURL = 'http://127.0.0.1:' + server.address().port + '/field';

async function until(read, label, timeout = 14000) {
  const end = Date.now() + timeout;
  do {
    const result = await read();
    if (result) return result;
    await pause(90);
  } while (Date.now() < end);
  throw new Error('Timed out: ' + label);
}

async function browser(directory, options, test) {
  const process = spawn(sandbox, ['-f', profile, chromeBin,
    '--headless', '--no-sandbox', '--remote-debugging-pipe', '--window-size=1100,900', '--disable-gpu',
    '--disable-backgrounding-occluded-windows', '--disable-renderer-backgrounding', '--disable-background-timer-throttling',
    '--disable-background-networking', '--disable-component-update', '--disable-sync',
    '--disable-default-apps', '--disable-breakpad', '--disable-crash-reporter', '--no-first-run',
    '--no-default-browser-check', '--disable-quic', '--use-mock-keychain', '--password-store=basic',
    '--proxy-server=http://127.0.0.1:9', '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
    '--user-data-dir=' + directory, ...options, 'about:blank'
  ], {env, detached: true, stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe']});
  const stderr = [];
  const calls = new Map();
  const pages = [];
  const exit = new Promise(ready => process.once('exit', (code, signal) => {
    for (const call of calls.values()) call.finish(new Error('Chrome exited'));
    ready({code, signal});
  }));
  process.stderr.setEncoding('utf8').on('data', value => stderr.push(value));
  for (const pipe of [process.stdio[3], process.stdio[4]]) pipe.on('error', () => {});
  let buffer = '';
  process.stdio[4].setEncoding('utf8').on('data', value => {
    buffer += value;
    for (let end; (end = buffer.indexOf('\0')) >= 0;) {
      const reply = JSON.parse(buffer.slice(0, end));
      buffer = buffer.slice(end + 1);
      calls.get(reply.id)?.finish(reply.error && new Error(JSON.stringify(reply.error)), reply.result);
    }
  });
  let sequence = 0;
  function send(method, params = {}, sessionId) {
    const id = ++sequence;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => finish(new Error('Timed out: ' + method)), 14000);
      function finish(error, result) {
        clearTimeout(timer);
        calls.delete(id);
        if (error) reject(error);
        else resolve(result);
      }
      calls.set(id, {finish});
      process.stdio[3].write(JSON.stringify({id, method, params, sessionId}) + '\0', error => {
        if (error) finish(error);
      });
    });
  }
  async function evalIn(expression, session) {
    const result = await send('Runtime.evaluate', {expression, returnByValue: true, awaitPromise: true}, session);
    assert(!result.exceptionDetails, JSON.stringify(result.exceptionDetails));
    return result.result.value;
  }
  let leftovers = null;
  try {
    const {targetInfos} = await send('Target.getTargets');
    const targetId = targetInfos.find(target => target.type === 'page').targetId;
    const {windowId} = await send('Browser.getWindowForTarget', {targetId});
    pages.push({targetId, windowId, urls: []});
    const {sessionId} = await send('Target.attachToTarget', {targetId, flatten: true});
    const page = (method, params) => send(method, params, sessionId);
    const evaluate = (expression, session = sessionId) => evalIn(expression, session);
    const navigate = async url => {
      pages[0].urls.push(url);
      await page('Page.navigate', {url});
      await until(() => evaluate('location.href === ' + JSON.stringify(url) + ' && document.readyState === "complete"'), url);
    };
    log('browser', {pid: process.pid, directory, product: (await send('Browser.getVersion')).product, path: chromeBin});
    await test({pid: process.pid, send, page, evalIn: evaluate, navigate});
  } finally {
    const stopGroup = signal => {
      try { globalThis.process.kill(-process.pid, signal); }
      catch (error) { if (error.code !== 'ESRCH') throw error; }
    };
    const inspected = await send('SystemInfo.getProcessInfo').catch(() => ({processInfo: []}));
    const groupBeforeClose = groupPIDs(process.pid);
    const force = setTimeout(() => stopGroup('SIGKILL'), 6000);
    for (const page of pages) await send('Target.closeTarget', {targetId: page.targetId}).catch(() => {});
    await until(async () => {
      const targets = await send('Target.getTargets');
      leftovers = targets.targetInfos.filter(target => target.type === 'page');
      return leftovers.length === 0;
    }, 'close Chrome pages', 2000).catch(() => {});
    void send('Browser.close').catch(() => {});
    const browserExit = await exit;
    clearTimeout(force);
    stopGroup('SIGTERM');
    const survivingPIDs = [];
    for (const {id} of inspected.processInfo.filter(info => info.id !== process.pid)) {
      if (pidAlive(id)) survivingPIDs.push(id);
    }
    if (survivingPIDs.length) {
      await until(() => survivingPIDs.every(id => !pidAlive(id)), 'owned Chrome children exited', 3500);
    }
    await until(() => groupPIDs(process.pid).length === 0, 'owned Chrome process group exited', 3500);
    await writeFile(join(directory, 'browser.stderr'), stderr.join(''));
    log('browser-cleanup', {pid: process.pid, pages, leftovers, browserExit, inspected,
      browserAlive: pidAlive(process.pid), childPIDsAlive: survivingPIDs.filter(pidAlive),
      groupBeforeClose, survivingGroup: groupPIDs(process.pid)});
    assert(!pidAlive(process.pid));
  }
}

function pidAlive(pid) {
  try {
    const state = execFileSync('/bin/ps', ['-p', String(pid), '-o', 'state='], {
      encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe']
    }).trim();
    // Chrome can reap a closed native host later. A zombie has already exited and holds no port.
    return state.length > 0 && !state.startsWith('Z');
  } catch (error) {
    if (error.status === 1) return false;
    throw error;
  }
}

function groupPIDs(group) {
  return shell('/bin/ps', ['-A', '-o', 'pid=,pgid=,state=']).trim().split('\n')
    .map(line => line.trim().split(/\s+/)).filter(([, pgid, state]) => Number(pgid) === group && !state.startsWith('Z'))
    .map(([pid]) => Number(pid));
}

try {
  await browser(join(root, 'regular-chrome-no-dev'), ['--load-extension=' + unpacked], async ({navigate, evalIn}) => {
    await navigate('chrome://extensions/');
    await check('fresh stable Chrome with developer mode off ignores the unpacked extension flag', async () => {
      const ui = await until(() => evalIn("(() => { const root = document.querySelector('extensions-manager')?.shadowRoot;" +
        "const toolbar = root?.querySelector('extensions-toolbar')?.shadowRoot; const toggle = toolbar?.querySelector('#devMode');" +
        "const list = root?.querySelector('extensions-item-list')?.shadowRoot; if (!toggle || !list) return null;" +
        "return {developerMode: toggle.checked, loadUnpackedVisible: !!toolbar.querySelector('#loadUnpacked')?.checkVisibility()," +
        "names: [...list.querySelectorAll('extensions-item')].map(x => x.data?.name)}; })()"), 'Chrome extension manager');
      assert.equal(ui.developerMode, false);
      assert.equal(ui.loadUnpackedVisible, false);
      assert(!ui.names.includes('NotesCopilot for Chrome Fields'));
      return ui;
    });
  });

  await browser(chromeProfile, ['--enable-unsafe-extension-debugging'], async ({pid, send, page, evalIn, navigate}) => {
    await navigate(pageURL);
    const {id} = await send('Extensions.loadUnpacked', {path: unpacked});
    const {id: otherId} = await send('Extensions.loadUnpacked', {path: alternate});
    assert.notEqual(otherId, id);
    const origin = 'chrome-extension://' + id + '/';
    installFixture(id, '931');
    log('development-fixture-identity', {extensionID: id, alternateID: otherId, path: installed});
    const wireRequest = {id: '7e14cb90-a239-4b1e-992a-960d6e4fd443', text: '审批留成需要重新确认。', live: true};
    async function worker(extensionID = id) {
      const prefix = 'chrome-extension://' + extensionID + '/';
      const info = await until(async () => (await send('Target.getTargets')).targetInfos.find(target =>
        target.type === 'service_worker' && target.url === prefix + 'worker.js'), 'extension worker');
      return (await send('Target.attachToTarget', {targetId: info.targetId, flatten: true})).sessionId;
    }
    const workerSession = await worker();
    const otherSession = await worker(otherId);
    log('development-workers', {worker: await evalIn('chrome.runtime.id', workerSession),
      alternate: await evalIn('chrome.runtime.id', otherSession)});
    async function native(session = workerSession, request = null, hold = true) {
      return evalIn(`new Promise(resolve => {
        const hostName = ${JSON.stringify(nativeName)};
        const request = ${JSON.stringify(request)};
        const lease = crypto.randomUUID();
        const port = chrome.runtime.connectNative(hostName);
        let desktop;
        let result;
        let heartbeat;
        function finish(value) {
          clearTimeout(deadline);
          clearInterval(heartbeat);
          resolve(value);
          desktop?.disconnect();
          port.disconnect();
        }
        function yieldLease(value) {
          result = value;
          clearInterval(heartbeat);
          port.postMessage({type: 'ownership-yield', id: lease});
        }
        const deadline = setTimeout(() => finish({timeout: true}), 12000);
        port.onDisconnect.addListener(() => finish({error: chrome.runtime.lastError?.message}));
        port.onMessage.addListener(reply => {
          if (reply.type === 'ownership-held') {
            if (!reply.granted) return finish({ownershipDenied: true, reason: reply.reason});
            if (heartbeat || result) return;
            heartbeat = setInterval(() => port.postMessage({type: 'ownership-hold', id: lease}), 1000);
            if (!request) {
              yieldLease({held: true, lease});
            } else if (request.type === 'desktop-open') {
              desktop = chrome.runtime.connectNative(hostName);
              desktop.onMessage.addListener(unexpected => yieldLease({unexpected}));
              desktop.onDisconnect.addListener(() => yieldLease({error: chrome.runtime.lastError?.message}));
              desktop.postMessage({...request, lease});
            } else {
              port.postMessage(request);
            }
          } else if (reply.type === 'ownership-ended') {
            finish(result);
          } else {
            yieldLease({reply});
          }
        });
        port.postMessage(${hold} ? {type: 'ownership-hold', id: lease} : request);
      })`, session);
    }
    async function noConnection() {
      const result = await native();
      assert.match(result.error, /host|forbidden|access/i);
      return result.error;
    }

    await check('fresh install requires a voluntary local connection', async () => {
      assert.equal(status(), 'off');
      await absent(registry);
      rejectInvocation(installed, [origin]);
      return noConnection();
    });
    await check('foreign file and symlink block changes and survive disconnect', async () => {
      await mkdir(hosts, {recursive: true});
      await writeFile(registry, 'foreign occupant\n');
      assert.equal(status(), 'conflict');
      assert.throws(() => command('enable'));
      assert.throws(() => disconnect());
      assert.equal(await readFile(registry, 'utf8'), 'foreign occupant\n');
      await unlink(registry);
      const destination = join(root, 'foreign-target.txt');
      await writeFile(destination, 'symlink target\n');
      await symlink(destination, registry);
      assert.equal(status(), 'conflict');
      assert.throws(() => command('enable'));
      assert.throws(() => disconnect());
      assert.equal(await readFile(destination, 'utf8'), 'symlink target\n');
      await unlink(registry);
      assert.equal(status(), 'off');
    });
    await check('enable binds the exact app path and one origin; repeated enable preserves the manifest', async () => {
      assert.equal(command('enable'), 'connected');
      const inode = (await stat(registry)).ino;
      const json = await manifest();
      assert.equal(json.path, executable(installed));
      assert.deepEqual(json.allowed_origins, [origin]);
      assert.equal(json.name, nativeName);
      assert.equal(json.type, 'stdio');
      assert.equal(command('enable'), 'connected');
      assert.equal((await stat(registry)).ino, inode);
      assert.equal(status(), 'connected');
      rejectInvocation(installed, ['chrome-extension://' + otherId + '/']);
      rejectInvocation(installed, [origin, '--parent-window=0']);
      const denied = await native(otherSession);
      assert.match(denied.error, /forbidden|access/i);
      return {json, inode, denied};
    });
    await check('legacy proofreading packet disconnects cleanly without running checks', async () => {
      const result = await native(workerSession, wireRequest, true);
      assert.match(result.error, /host|exit|disconnect/i);
      return result;
    });
    await check('ownership lease succeeds over the registered native host', async () => {
      const result = await native();
      assert.equal(result.held, true);
      return result;
    });

    await navigate(pageURL);
    const chord = async () => {
      const key = {key: 'E', code: 'KeyE', windowsVirtualKeyCode: 69, modifiers: 10};
      await page('Input.dispatchKeyEvent', {type: 'rawKeyDown', ...key});
      await page('Input.dispatchKeyEvent', {type: 'keyUp', ...key});
    };
    const focus = async () => {
      await evalIn("document.querySelector('#field').focus(); document.querySelector('#field').setSelectionRange(0,0); true");
    };
    const {targetInfos} = await send('Target.getTargets', {filter: [{type: 'tab'}, {exclude: true}]});
    assert.equal(targetInfos.length, 1);
    const grant = () => send('Extensions.triggerAction', {id, targetId: targetInfos[0].targetId});
    const sibling = join(hosts, 'unrelated.json');
    await writeFile(sibling, 'different host');
    await check('real Chrome launches the bundled Mach-O only after page and field grants', async () => {
      await focus();
      await chord();
      await pause(300);
      assert.equal(await evalIn('activePages.size', workerSession), 0);
      await grant();
      await until(() => evalIn('[...activePages.values()].some(page => !!page.port)', workerSession), 'document action port');
      await chord();
      await until(() => evalIn('[...activePages.values()].some(page => page.leaseGranted === true)', workerSession), 'field lease granted');
      assert.equal(await evalIn('activePages.size', workerSession), 1);
      return {chromePID: pid, activeDocumentGrants: 1};
    });
    await check('disconnect closes the real open Chrome port, ends the document grant and retains other registrations', async () => {
      disconnect();
      await absent(registry);
      await until(async () => await evalIn('activePages.size', workerSession) === 0, 'document grant cleared');
      disconnect();
      assert.equal(status(), 'off');
      assert.equal(await readFile(sibling, 'utf8'), 'different host');
      return {connection: await noConnection()};
    });
    await check('re-enable restores the local writing host connection', async () => {
      assert.equal(command('enable'), 'connected');
      const result = await native();
      assert.equal(result.held, true);
      return result;
    });

    const firstPath = installed;
    await check('a move breaks the old path until the user repairs the new copy', async () => {
      installed = join(root, 'Moved Apps/NotesCopilot.app');
      await mkdir(dirname(installed));
      await rename(firstPath, installed);
      const error = await noConnection();
      assert.equal(status(), 'repair');
      assert.equal(command('enable'), 'connected');
      assert.equal((await manifest()).path, executable(installed));
      assert.equal((await native()).held, true);
      return error;
    });
    await check('same-path upgrade and uninstall/reinstall require repair', async () => {
      await rename(installed, join(root, 'old-copy.app'));
      const whenMissing = await noConnection();
      installFixture(id, '932');
      assert.equal(status(), 'repair');
      const whenReplaced = await noConnection();
      assert.equal(command('enable'), 'connected');
      assert.equal((await native()).held, true);
      return {whenMissing, whenReplaced};
    });
    await check('desktop writing host retains its background Chrome guard', async () => {
      const result = await native(workerSession, {id: wireRequest.id, type: 'desktop-open', workflow: 'writing', text: '测试', selected: true});
      assert.match(result.error, /host|forbidden|access|exit/i);
      return result;
    });
    await check('editing a managed manifest leaves it untouched by repair and revocation', async () => {
      const original = await readFile(registry, 'utf8');
      await writeFile(registry, original + '\n');
      const changed = await readFile(registry);
      assert.equal(status(), 'conflict');
      assert.throws(() => command('enable'));
      assert.throws(() => disconnect());
      assert.deepEqual(await readFile(registry), changed);
      await writeFile(registry, original);
      assert.equal(status(), 'connected');
      disconnect();
      await absent(registry);
      assert.equal(status(), 'off');
      await noConnection();
    });
    await send('Extensions.uninstall', {id});
    await send('Extensions.uninstall', {id: otherId});
  });
} finally {
  await new Promise(ready => server.close(ready));
  log('fixture-cleanup', {pageURL, serverListening: server.listening, requestedURLs});
}
