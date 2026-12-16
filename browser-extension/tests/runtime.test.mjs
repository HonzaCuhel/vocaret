import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import vm from 'node:vm';
import { SonioxStream } from '../soniox-stream.js';
import { Transcript, normalizeSettings } from '../core.js';

class FakeSocket {
    constructor(url) { this.url = url; this.readyState = 0; this.bufferedAmount = 0; this.sent = []; }
    open() { this.readyState = 1; this.onopen(); }
    send(value) { this.sent.push(value); }
    message(value) { this.onmessage({ data: JSON.stringify(value) }); }
    close() { this.readyState = 3; this.onclose?.(); }
}
const settings = normalizeSettings({ sonioxKey: 'synthetic-test-key', region: 'eu' });

test('transport sends configuration before buffered audio and waits for final response after Stop', async () => {
    const transcript = new Transcript('tab');
    const client = new SonioxStream(settings, 16000, transcript, () => {}, () => {}, { Socket: FakeSocket });
    client.send(new Float32Array([0, 0.5]).buffer);
    client.socket.open();
    await client.opened;
    assert.equal(client.socket.url, 'wss://stt-rt.eu.soniox.com/transcribe-websocket');
    assert.equal(JSON.parse(client.socket.sent[0]).enable_speaker_diarization, true);
    assert.equal(client.socket.sent[1].byteLength, 8);
    const finishing = client.finish();
    await Promise.resolve();
    assert.equal(client.socket.sent.at(-1), '');
    client.socket.message({ tokens: [{ text: 'Done.', is_final: true, speaker: '2' }], finished: true });
    await finishing;
    assert.equal(transcript.segments()[0].speaker, 'tab:2');
    client.close();
});

test('disconnect preserves provisional text and reports error once', async () => {
    const errors = [];
    const transcript = new Transcript('tab');
    const client = new SonioxStream(settings, 16000, transcript, () => {}, error => errors.push(error), { Socket: FakeSocket });
    client.socket.open();
    await client.opened;
    client.socket.message({ tokens: [{ text: 'Partial', is_final: false }] });
    client.socket.close();
    client.socket.onerror?.();
    await assert.rejects(client.finish(), /disconnected/);
    assert.equal(errors.length, 1);
    assert.equal(transcript.segments()[0].text, 'Partial');
    assert.equal(transcript.segments()[0].final, false);
});

test('pending connection and finalization have bounded deadlines', async () => {
    const opening = new SonioxStream(settings, 16000, new Transcript('tab'), () => {}, () => {}, { Socket: FakeSocket, openTimeout: 5 });
    await assert.rejects(opening.opened, /timed out/);
    assert.equal(opening.closed, true);
    const client = new SonioxStream(settings, 16000, new Transcript('tab'), () => {}, () => {}, { Socket: FakeSocket, finishTimeout: 5 });
    client.socket.open();
    await client.opened;
    await assert.rejects(client.finish(), /timed out/);
    assert.equal(client.closed, true);
});

test('socket backpressure stops rather than dropping a long meeting silently', async () => {
    const errors = [];
    const client = new SonioxStream(settings, 16000, new Transcript('tab'), () => {}, error => errors.push(error.message), { Socket: FakeSocket });
    client.socket.open();
    await client.opened;
    client.socket.bufferedAmount = 16000 * 4 * 3;
    client.send(new Float32Array([1]).buffer);
    assert.equal(client.closed, true);
    assert.match(errors[0], /cannot keep up/);
});

test('worklet emits multiple transferable chunks, averages channels and flushes final audio once', async () => {
    let Recorder;
    const messages = [];
    class Processor {
        constructor() {
            this.port = { postMessage: (value, transfers = []) => messages.push(structuredClone(value, { transfer: transfers })) };
        }
    }
    vm.runInNewContext(await readFile(new URL('../pcm-worklet.js', import.meta.url), 'utf8'), {
        AudioWorkletProcessor: Processor, sampleRate: 100, Float32Array,
        registerProcessor: (name, type) => { assert.equal(name, 'vocaret-pcm'); Recorder = type; }
    });
    const recorder = new Recorder();
    const channels = [new Float32Array(12).fill(1), new Float32Array(12).fill(-0.5)];
    recorder.process([channels]);
    recorder.process([channels]);
    recorder.port.onmessage({ data: 'stop' });
    assert.equal(messages.filter(message => message.audio).length, 3);
    assert.equal(new Float32Array(messages[0].audio).length, 10);
    assert.ok([...new Float32Array(messages[0].audio)].every(value => value === 0.25));
    assert.equal(new Float32Array(messages[2].audio).length, 4);
    assert.deepEqual(messages.at(-1), { stopped: true });
    assert.equal(recorder.process([channels]), false);
});

test('manifest contains only scoped permissions and bundled scripts', async () => {
    const manifest = JSON.parse(await readFile(new URL('../manifest.json', import.meta.url), 'utf8'));
    assert.equal(manifest.manifest_version, 3);
    assert.equal(manifest.minimum_chrome_version, '116');
    assert.deepEqual(manifest.permissions, ['activeTab', 'tabCapture', 'offscreen', 'storage']);
    assert.deepEqual(manifest.host_permissions, ['https://api.openai.com/*']);
    assert.equal(manifest.content_scripts, undefined);
    assert.equal(manifest.externally_connectable, undefined);
    assert.equal(manifest.web_accessible_resources, undefined);
    assert.ok(!JSON.stringify(manifest).includes('<all_urls>'));
    for (const file of [manifest.background.service_worker, manifest.action.default_popup, manifest.options_page]) {
        assert.ok((await readFile(new URL(`../${file}`, import.meta.url))).length > 0);
    }
});
