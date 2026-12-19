// Direct protocol fixture. No desktop panel or model produces this lane's draft.
import { appendFileSync } from 'node:fs';
import { spawn } from 'node:child_process';

const [app, ...args] = process.argv.slice(2);
const evidence = process.env.NC_CHROME_FIELD_FIXTURE;
let buffer = Buffer.alloc(0);
let child;
let desktop;
let phase;
function send(type, fields = {}) {
  const body = Buffer.from(JSON.stringify({type, id: desktop.id, ...fields}));
  const header = Buffer.alloc(4);
  header.writeUInt32LE(body.length);
  process.stdout.write(Buffer.concat([header, body]));
}
function record(status) { appendFileSync(`${evidence}/wire.log`, `${desktop.id} ${status}\n`); }

process.stdin.on('data', (data) => {
  if (child) { child.stdin.write(data); return; }
  buffer = Buffer.concat([buffer, data]);
  while (buffer.length >= 4 && buffer.length >= 4 + buffer.readUInt32LE()) {
    const length = 4 + buffer.readUInt32LE();
    const packet = buffer.subarray(0, length);
    buffer = buffer.subarray(length);
    const message = JSON.parse(packet.subarray(4));
    if (!desktop) {
      if (message.type !== 'desktop-open') {
        child = spawn(app, args, {stdio: ['pipe', 'inherit', 'inherit']});
        appendFileSync(`${evidence}/native-processes`, `${child.pid} ${process.pid}\n`);
        child.stdin.on('error', () => {});
        child.on('exit', (code) => process.exit(code ?? 1));
        child.stdin.write(packet);
        child.stdin.write(buffer);
        buffer = Buffer.alloc(0);
        return;
      }
      desktop = message;
      phase = 'handoff';
      send('desktop-offer');
    } else if (message.id !== desktop.id) {
      process.exitCode = 2;
    } else if (phase === 'handoff' && message.type === 'desktop-handoff') {
      phase = 'prepared';
      const fields = {mode: 'r', text: 'fixture payload'};
      // Limited input has the same text but sends a caret session for insertion.
      if (!desktop.selected) {
        fields.mode = 'i';
        fields.text = 'payload over maxlength';
        record('overlength payload sent');
      }
      send('desktop-prepare', fields);
    } else if (phase === 'prepared' && message.type === 'desktop-prepared') {
      phase = 'returning';
      send('desktop-return');
    } else if (phase === 'returning' && message.type === 'desktop-returning') {
      phase = 'commit';
      send('desktop-commit');
      send('desktop-commit');
    } else if (message.type === 'desktop-receipt') {
      record(message.status);
    }
  }
});
process.stdin.on('end', () => {
  if (child) child.stdin.end();
  else if (desktop && phase !== 'commit') record('refused or closed');
});
