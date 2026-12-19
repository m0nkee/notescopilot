// Test-only Native Messaging relay. Hold one live result past the real worker
// budget, then send a valid stale edit while a newer request is in flight.
import { spawn } from 'node:child_process';
import { appendFileSync, unlinkSync } from 'node:fs';

const [app, ...args] = process.argv.slice(2);
const logs = process.env.NC_CHROME_FIELD_FIXTURE;
const child = spawn(app, args, {stdio: ['pipe', 'pipe', 'inherit']});
appendFileSync(`${logs}/native-processes`, `${child.pid} ${process.pid}\n`);

function record(event, fields = {}) {
  appendFileSync(`${logs}/timeout-wire.jsonl`, JSON.stringify({
    event, time: Date.now(), host: child.pid, ...fields,
  }) + '\n');
}

function readPackets(stream, receive) {
  let buffer = Buffer.alloc(0);
  stream.on('data', (chunk) => {
    buffer = Buffer.concat([buffer, chunk]);
    while (buffer.length >= 4 && buffer.length >= 4 + buffer.readUInt32LE()) {
      const end = 4 + buffer.readUInt32LE();
      const packet = buffer.subarray(0, end);
      buffer = buffer.subarray(end);
      receive(JSON.parse(packet.subarray(4)), packet);
    }
  });
}

function writeReply(reply) {
  const body = Buffer.from(JSON.stringify(reply));
  const header = Buffer.alloc(4);
  header.writeUInt32LE(body.length);
  process.stdout.write(Buffer.concat([header, body]));
}

let expired;
let injected = false;
readPackets(process.stdin, (message, packet) => {
  child.stdin.write(packet);
  if (['ownership-hold', 'ownership-revoke', 'desktop-open'].includes(message.type)) {
    record(message.type, {id: message.id, workflow: message.workflow});
  }
  if (message.type || typeof message.live !== 'boolean') return;
  if (message.text === '' && message.live === false) {
    record('cancel', {id: message.id});
    return;
  }
  const previous = expired;
  if (!expired && message.live) {
    try {
      unlinkSync(`${logs}/delay-one-live-request`);
      expired = message.id;
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
    }
  }
  record('request', {id: message.id, delayed: message.id === expired, live: message.live});
  if (previous && !injected) {
    injected = true;
    writeReply({id: expired, edit: {start: 2, end: 4, original: '留成', replacement: '迟到旧'}});
    record('late-reply-sent', {id: expired, newer: message.id});
  }
});
readPackets(child.stdout, (message, packet) => {
  if (message.type === 'ownership-held') record(message.type, {id: message.id, granted: message.granted});
  if (message.type === 'ownership-ended') record(message.type, {id: message.id});
  if (!message.type) {
    record(message.id === expired ? 'live-reply-held' : 'reply', {id: message.id, edit: !!message.edit});
    if (message.id === expired) return;
  }
  process.stdout.write(packet);
});
process.stdin.on('end', () => child.stdin.end());
child.stdin.on('error', () => {});
process.stdout.on('error', () => child.kill());
child.on('exit', (code, signal) => {
  record('host-exit', {code, signal});
  process.stdin.pause();
  process.exitCode = code ?? (signal ? 1 : 0);
});
