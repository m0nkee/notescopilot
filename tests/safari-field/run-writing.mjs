import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {mkdir, mkdtemp, readFile, realpath, rmdir, symlink, unlink, writeFile} from 'node:fs/promises';
import {createServer} from 'node:http';
import {resolve} from 'node:path';
import {fileURLToPath} from 'node:url';
import {setTimeout as delay} from 'node:timers/promises';

const [binary, model, output] = process.argv.slice(2, 5).map((path) => resolve(path));
assert(binary && model && output, 'Pass the WKWebView fixture executable, offline proofreader and a new output directory.');
const source = fileURLToPath(new URL('../..', import.meta.url));
const legacy = process.argv.includes('--legacy');
await mkdir(output);
const temp = await mkdtemp('/private/tmp/ncsw.');
const link = temp + '/d';
await symlink(output, link);
const requests = [];
const out = output + '/writing-requests.json';
await writeFile(out, '[]');
const page = await readFile(new URL('./fixture.html', import.meta.url));
const server = createServer(async (request, response) => {
  if (request.method === 'GET' && request.url === '/field') {
    response.writeHead(200, {'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store'}).end(page);
    return;
  }
  if (request.method !== 'POST' || request.url !== '/v1/chat/completions') {
    response.writeHead(404).end();
    return;
  }
  try {
    assert(!request.headers.authorization);
    let raw = '';
    for await (const chunk of request) {
      raw += chunk;
      assert(raw.length < 65536);
    }
    const payload = JSON.parse(raw);
    assert.equal(payload.model, 'deterministic-safari-writing');
    assert.equal(payload.stream, false);
    const messages = payload.messages.filter(({role}) => role !== 'system');
    requests.push(messages);
    await writeFile(out, JSON.stringify(requests, null, 2));
    const instruction = messages.at(-1).content;
    if (instruction.includes('delayed fixture reply')) await delay(900);
    const content = instruction.includes('short follow-up') ? '追问后的第二稿。'
      : instruction.includes('standalone fixture') ? '从光标起草。\n第二行。' : '普通写作初稿。';
    response.writeHead(200, {'Content-Type': 'application/json'}).end(JSON.stringify({
      choices: [{message: {role: 'assistant', content}}],
    }));
  } catch {
    response.writeHead(400).end();
  }
});
await new Promise((ready) => server.listen(0, '127.0.0.1', ready));
try {
  const scripts = [
    ...(legacy ? ['tests/safari-field/legacy-webkit.js'] : []),
    'tests/safari-field/writing-environment.js', 'tests/safari-field/fixture-driver.js',
    'tools/safari-field/extension/safari-environment.js', 'tools/chrome-field/extension/field.js',
    'tools/safari-field/extension/worker.js', 'tests/safari-field/writing-driver.js',
  ];
  const endpoint = 'http://127.0.0.1:' + server.address().port + '/v1';
  const child = spawn(binary, [await realpath(model), link, 'tests/safari-field/fixture.html', ...scripts], {
    cwd: source, stdio: 'inherit', env: {...process.env, NC_SAFARI_WRITING_TEST_ENDPOINT: endpoint,
      NC_INLINE_PROOFREAD_TRACE: '1', NC_INLINE_PROOFREAD_TRACE_FILE: output + '/app.trace'},
  });
  const exit = await new Promise((resolve, reject) => {
    child.once('error', reject);
    child.once('exit', (code, signal) => resolve({code, signal}));
  });
  await writeFile(output + '/cleanup.json', JSON.stringify({pid: child.pid, exit, loopbackPort: server.address().port}));
  if (exit.code !== 0) process.exitCode = 1;
  else console.log(await readFile(output + '/webkit-report.json', 'utf8'));
} finally {
  await new Promise((done) => server.close(done));
  await unlink(link);
  await rmdir(temp);
}
