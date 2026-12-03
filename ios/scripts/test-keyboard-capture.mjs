// Exercise the exact inline capture page with fake WebKit/audio objects; no real mic or network.
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import assert from 'node:assert/strict';
const source = readFileSync(new URL('../Keyboard/InKeyboardCapture.swift', import.meta.url), 'utf8');
const page = source.split('<script>')[1].split('</script>')[0];
const deferred = () => { let resolve; const promise = new Promise(r => { resolve = r; }); return { promise, resolve }; };
function fixture({ permissionWait = false, resumeWait = false } = {}) {
  const permission = deferred(), resume = deferred();
  const f = { stopped: 0, closed: 0, messages: [], timers: new Map(), now: 0 };
  const track = { stop() { f.stopped++; }, onended: null };
  const stream = { getTracks: () => [track] };
  class AudioContext {
    state = resumeWait ? 'suspended' : 'running'; sampleRate = 48000; destination = {};
    resume() { return resume.promise; }
    close() { f.closed++; return Promise.resolve(); }
    createMediaStreamSource() { return { connect() {}, disconnect() {} }; }
    createScriptProcessor() { return f.processor = { connect() {}, disconnect() {} }; }
  }
  const context = vm.createContext({
    navigator: { mediaDevices: { getUserMedia: () => permissionWait ? permission.promise : Promise.resolve(stream) } },
    AudioContext, Date: { now: () => f.now },
    setInterval: fn => { const id = f.timers.size + 1; f.timers.set(id, fn); return id; },
    clearInterval: id => f.timers.delete(id),
    webkit: { messageHandlers: {
      state: { postMessage: m => f.messages.push(m) }, samples: { postMessage() {} }
    } }, btoa: value => Buffer.from(value, 'binary').toString('base64')
  });
  vm.runInContext(page, context);
  return { f, context, grant: () => permission.resolve(stream), resume: () => resume.resolve() };
}
{
  const { f, context, grant } = fixture({ permissionWait: true });
  const start = context.start(1); context.stop(2); grant(); await start;
  assert.equal(f.stopped, 1); assert.equal(f.messages.length, 0); assert.equal(f.timers.size, 0);
}
{
  const { f, context, resume } = fixture({ resumeWait: true });
  const start = context.start(1); await new Promise(setImmediate);
  context.stop(2);
  assert.equal(f.stopped, 1, 'Stop releases an already-granted track while AudioContext.resume is pending');
  resume(); await start; assert.equal(f.messages.length, 0);
}
{
  const { f, context } = fixture(); await context.start(1);
  assert.equal(f.messages[0].s, 'started'); context.stop(2);
  assert.equal(f.stopped, 1); assert.equal(f.closed, 1); assert.equal(f.timers.size, 0);
  assert.equal(f.processor.onaudioprocess, null);
}
{
  const { f, context, grant } = fixture({ permissionWait: true });
  const start = context.start(1); f.now = 4001; [...f.timers.values()][0]();
  grant(); await start;
  assert.equal(f.stopped, 1); assert.equal(f.messages[0].s, 'watchdog');
  assert.ok(!f.messages.some(m => m.s === 'started'));
}
{
  const { f, context } = fixture(); await context.start(1);
  f.now = 4001; [...f.timers.values()][0]();
  assert.equal(f.stopped, 1); assert.equal(f.closed, 1); assert.equal(f.messages.at(-1).s, 'watchdog');
}
console.log('PASS: 5 WebKit page lifecycle checks (pending permission, pending resume, Stop, startup watchdog, active watchdog)');
