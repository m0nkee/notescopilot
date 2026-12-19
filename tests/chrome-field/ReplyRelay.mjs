// Test-only relay. Delays delivery, while the real host keeps its live lease and runs the model.
import {spawn} from 'node:child_process';
import {appendFileSync, existsSync} from 'node:fs';
import {setTimeout as delay} from 'node:timers/promises';

const [app, ...args] = process.argv.slice(2);
const logs = process.env.NC_CHROME_FIELD_FIXTURE;
const latch = `${logs}/pause-reply`;
const child = spawn(app, args, {stdio: ['pipe', 'pipe', 'inherit']});
appendFileSync(`${logs}/native-processes`, `${child.pid} ${process.pid}\n`);
process.stdin.pipe(child.stdin);
child.stdin.on('error', () => {});
process.stdout.on('error', () => child.kill());
child.on('exit', (code) => { process.exitCode = code ?? 1; });
let buffer = Buffer.alloc(0);
for await (const chunk of child.stdout) {
  buffer = Buffer.concat([buffer, chunk]);
  while (buffer.length >= 4 && buffer.length >= buffer.readUInt32LE() + 4) {
    const length = buffer.readUInt32LE() + 4;
    const packet = buffer.subarray(0, length);
    buffer = buffer.subarray(length);
    const message = JSON.parse(packet.subarray(4));
    if (!message.type && existsSync(latch)) {
      appendFileSync(`${logs}/paused-replies`, `${message.id}\n`);
      for (let i = 0; i < 180 && existsSync(latch); i++) await delay(25);
    }
    process.stdout.write(packet);
  }
}
