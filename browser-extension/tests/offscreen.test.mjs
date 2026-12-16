import test from 'node:test';
import assert from 'node:assert/strict';

const publications = [];
const contexts = [];
const media = [];
let listener;
let delayedMedia;
globalThis.chrome = { runtime: {
    id: 'synthetic-extension',
    onMessage: { addListener: value => { listener = value; } },
    sendMessage: async message => { publications.push(message.state); return { ok: true }; }
} };
function makeStream() {
    const track = { stopped: false, onended: null, stop() { this.stopped = true; } };
    const stream = { getTracks: () => [track], track };
    media.push(stream);
    return stream;
}
Object.defineProperty(globalThis, 'navigator', { configurable: true, value: { mediaDevices: {
    getUserMedia: async () => delayedMedia ? await delayedMedia : makeStream()
} } });
class Node {
    constructor() { this.connections = []; }
    connect(other) { this.connections.push(other); return other; }
    disconnect() { this.disconnected = true; }
}
globalThis.AudioContext = class {
    constructor() {
        this.sampleRate = 16000;
        this.state = 'suspended';
        this.destination = new Node();
        this.sources = [];
        this.audioWorklet = { addModule: async () => {} };
        contexts.push(this);
    }
    async resume() { this.state = 'running'; }
    async close() { this.state = 'closed'; }
    createMediaStreamSource() { const source = new Node(); this.sources.push(source); return source; }
    createGain() { const gain = new Node(); gain.gain = {}; return gain; }
};
globalThis.AudioWorkletNode = class extends Node {
    constructor() {
        super();
        this.port = { postMessage: message => {
            if (message === 'stop') queueMicrotask(() => {
                this.port.onmessage({ data: { audio: new Float32Array([0.2]).buffer } });
                this.port.onmessage({ data: { stopped: true } });
            });
        } };
    }
};
globalThis.WebSocket = class {
    constructor() { this.readyState = 0; this.bufferedAmount = 0; queueMicrotask(() => { this.readyState = 1; this.onopen?.(); }); }
    send(message) {
        if (message === '') queueMicrotask(() => this.onmessage?.({ data: JSON.stringify({
            tokens: [{ text: 'Final sentence.', is_final: true, start_ms: 0, end_ms: 1000, speaker: '1' }], finished: true
        }) }));
    }
    close() { this.readyState = 3; }
};
await import('../offscreen.js');
const send = message => new Promise(resolve => listener({ target: 'offscreen', ...message }, { id: 'synthetic-extension' }, resolve));
const settings = { sonioxKey: 'synthetic-private-key', includeMic: true };

test('offscreen lifecycle preserves both final sources, playback and resource cleanup without popup', async () => {
    const started = await send({ type: 'start', streamId: 'synthetic-stream', tabId: 42, settings });
    assert.equal(started.ok, true);
    assert.equal(started.state.status, 'recording');
    const context = contexts.at(-1);
    assert.equal(context.sources.length, 2);
    assert.ok(context.sources[0].connections.includes(context.destination));
    assert.ok(!context.sources[1].connections.includes(context.destination));
    const stopped = await send({ type: 'stop' });
    assert.equal(stopped.state.status, 'complete');
    assert.deepEqual(stopped.state.segments.map(segment => segment.speaker), ['tab:1', 'mic:1']);
    assert.ok(stopped.state.segments.every(segment => segment.text === 'Final sentence.'));
    assert.equal(context.state, 'closed');
    assert.ok(media.every(stream => stream.track.stopped));
    assert.ok(!JSON.stringify(publications).includes(settings.sonioxKey));
});

test('Stop during pending capture releases a late microphone/tab stream and never starts a socket', async () => {
    let resolveMedia;
    delayedMedia = new Promise(resolve => { resolveMedia = resolve; });
    const starting = send({ type: 'start', streamId: 'synthetic-stream-2', tabId: 43, settings });
    // Let initial state publication finish, then cancel before capture resolves.
    await new Promise(resolve => setImmediate(resolve));
    const stopping = send({ type: 'stop' });
    const stream = makeStream();
    resolveMedia(stream);
    const result = await starting;
    await stopping;
    assert.equal(result.ok, false);
    assert.match(result.error, /cancelled/);
    assert.equal(stream.track.stopped, true);
    delayedMedia = null;
});
