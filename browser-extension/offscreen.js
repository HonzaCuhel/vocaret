import { normalizeSettings, Transcript, transcriptText, summaryRequest, summaryText } from './core.js';
import { SonioxStream } from './soniox-stream.js';

let session;
let publishTimer;
let publishChain = Promise.resolve();
const active = new Set(['starting', 'recording', 'stopping', 'summarizing']);

function snapshot(value = session) {
    return value ? {
        id: value.id, tabId: value.tabId, startedAt: value.startedAt,
        status: value.status, warning: value.warning, summary: value.summary,
        includeMic: value.settings?.includeMic,
        segments: value.tracks.flatMap(track => track.transcript.segments())
    } : { status: 'idle', segments: [] };
}

function publish(immediate = false) {
    if (!immediate && publishTimer) return;
    if (publishTimer) clearTimeout(publishTimer);
    const send = () => {
        publishTimer = null;
        const state = snapshot();
        publishChain = publishChain.catch(() => {}).then(() => chrome.runtime.sendMessage({ target: 'background', type: 'state', state }));
        // Keep failures local; the next status update retries. Do not log meeting content.
        // Display/storage failure must never prevent Stop from releasing the microphone.
        return publishChain.catch(() => {});
    };
    if (immediate) return send();
    // A fixed cadence, not a debounce: continuous speech must keep updating the popup.
    publishTimer = setTimeout(send, 250);
}

function warning(value, message) {
    if (!value.warning.includes(message)) value.warning = [value.warning, message].filter(Boolean).join(' ');
}

function assertStarting(value) {
    if (value.cancelled || value !== session) throw new Error('Recording cancelled.');
}

async function acquireMedia(value, constraints) {
    // Permission prompts can outlive Stop. Release even a stream delivered after cancellation.
    let expired = false;
    let timer;
    const media = navigator.mediaDevices.getUserMedia(constraints).then(stream => {
        if (expired || value.cancelled || value !== session) {
            stream.getTracks().forEach(track => track.stop());
            throw new Error('Recording cancelled.');
        }
        return stream;
    });
    try {
        return await Promise.race([media, new Promise((_, reject) => {
            timer = setTimeout(() => {
                expired = true;
                reject(new Error('Audio permission or capture setup timed out. Grant access in Settings before trying again.'));
            }, 15000);
        })]);
    } finally { clearTimeout(timer); }
}

async function addTrack(value, kind, stream) {
    value.media.push(stream);
    assertStarting(value);
    const context = value.context;
    const transcript = new Transcript(kind, Math.round(performance.now() - value.epoch));
    const track = { transcript, source: context.createMediaStreamSource(stream), node: null, client: null, stopped: null };
    value.tracks.push(track);
    const client = new SonioxStream(value.settings, context.sampleRate, transcript, () => publish(), error => {
        warning(value, error.message);
        if (value.status === 'recording') void stop(value, true);
    });
    track.client = client;
    // Attach a rejection handler immediately while audio/worklet setup is in progress.
    client.opened.catch(() => {});
    track.node = new AudioWorkletNode(context, 'vocaret-pcm');
    track.node.port.onmessage = event => {
        if (event.data.audio) client.send(event.data.audio);
        if (event.data.stopped) track.stopped?.();
    };
    track.node.onprocessorerror = () => {
        warning(value, 'Audio processing stopped unexpectedly. Received text is preserved.');
        if (value.status === 'recording') void stop(value, true);
        else value.cancelled = true;
    };
    track.source.connect(track.node);
    const silent = context.createGain();
    silent.gain.value = 0;
    track.node.connect(silent).connect(context.destination);
    if (kind === 'tab') track.source.connect(context.destination);
    for (const mediaTrack of stream.getTracks()) {
        mediaTrack.onended = () => {
            if (value.status === 'recording') {
                warning(value, `${kind === 'tab' ? 'Meeting tab' : 'Microphone'} capture ended. Received text is preserved.`);
                void stop(value, true);
            } else if (value.status === 'starting') value.cancelled = true;
        };
    }
    await client.opened;
    assertStarting(value);
}

async function start(message) {
    if (session && active.has(session.status)) throw new Error('A meeting is already active.');
    const value = session = {
        id: crypto.randomUUID(), tabId: message.tabId, startedAt: new Date().toISOString(), epoch: performance.now(),
        settings: normalizeSettings(message.settings), status: 'starting', tracks: [], media: [],
        warning: '', summary: '', cancelled: false, context: null
    };
    await publish(true);
    value.startup = (async () => {
        try {
            // Consume the short-lived tab stream ID before awaiting network setup.
            const tabStream = await acquireMedia(value, {
                audio: { mandatory: { chromeMediaSource: 'tab', chromeMediaSourceId: message.streamId } }, video: false
            });
            value.media.push(tabStream);
            assertStarting(value);
            value.context = new AudioContext({ sampleRate: 16000 });
            await value.context.audioWorklet.addModule('pcm-worklet.js');
            await value.context.resume();
            assertStarting(value);
            // Anchor both tracks to the first recorded audio, including any setup delay.
            value.epoch = performance.now();
            await addTrack(value, 'tab', tabStream);
            if (value.settings.includeMic) {
                const micStream = await acquireMedia(value, { audio: { echoCancellation: true, noiseSuppression: true }, video: false });
                await addTrack(value, 'mic', micStream);
            }
            assertStarting(value);
            value.status = 'recording';
            value.durationTimer = setTimeout(() => {
                warning(value, 'The two-hour recording limit was reached. Export this meeting before starting another.');
                void stop(value);
            }, 2 * 60 * 60 * 1000);
            value.healthTimer = setInterval(() => {
                if (value.context.state !== 'running') {
                    warning(value, 'The browser suspended audio capture. Received text is preserved.');
                    void stop(value, true);
                }
            }, 5000);
            await publish(true);
        } catch (error) {
            const message = error.name === 'NotAllowedError' ? 'Audio permission was denied. Grant microphone access in Settings if enabled, then start again.' :
                error.name === 'NotFoundError' ? 'No microphone or tab audio input was available.' : error.message || 'Could not start audio capture.';
            warning(value, message);
            value.status = 'error';
            await dispose(value);
            value.settings = { includeMic: value.settings.includeMic };
            await publish(true);
            throw new Error(message);
        }
    })();
    await value.startup;
    return { ok: true, state: snapshot(value) };
}

async function flush(track) {
    if (!track.node) return;
    await new Promise(resolve => {
        const timer = setTimeout(() => {
            warning(session, 'The final audio buffer could not be flushed; the last fraction of a second may be missing.');
            resolve();
        }, 700);
        track.stopped = () => { clearTimeout(timer); resolve(); };
        track.node.port.postMessage('stop');
    });
    track.node.disconnect();
    track.source.disconnect();
}

async function dispose(value) {
    clearTimeout(value.durationTimer);
    clearInterval(value.healthTimer);
    for (const stream of value.media) for (const track of stream.getTracks()) { track.onended = null; track.stop(); }
    for (const track of value.tracks) {
        track.node?.disconnect();
        track.source?.disconnect();
        track.client?.close();
    }
    if (value.context && value.context.state !== 'closed') await value.context.close();
}

async function summarize(value) {
    const text = transcriptText(value.tracks.flatMap(track => track.transcript.segments()), false);
    if (!text) { warning(value, 'No finalized speech was available for a summary.'); return; }
    const request = summaryRequest(text);
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 90000);
    try {
        const response = await fetch('https://api.openai.com/v1/responses', {
            method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${value.settings.openaiKey}` },
            body: JSON.stringify(request), signal: controller.signal
        });
        if (!response.ok) throw new Error(`GPT-5 nano summary failed (HTTP ${response.status}). The transcript has been preserved.`);
        let payload;
        try { payload = await response.json(); }
        catch { throw new Error('GPT-5 nano returned an invalid response. The transcript has been preserved.'); }
        value.summary = summaryText(payload);
    } catch (error) {
        if (error.name === 'AbortError') throw new Error('GPT-5 nano summary timed out. The transcript has been preserved.');
        throw error;
    } finally { clearTimeout(timer); }
}

async function stop(value = session, failed = false) {
    if (!value || !active.has(value.status)) return { ok: true, state: snapshot(value) };
    if (value.stopping) return value.stopping;
    value.stopping = (async () => {
        if (value.status === 'starting') {
            value.cancelled = true;
            for (const track of value.tracks) track.client?.fail(new Error('Recording cancelled.'));
            try { await value.startup; } catch {}
            return { ok: true, state: snapshot(value) };
        }
        value.status = 'stopping';
        clearTimeout(value.durationTimer);
        clearInterval(value.healthTimer);
        await publish(true);
        await Promise.all(value.tracks.map(flush));
        for (const stream of value.media) for (const track of stream.getTracks()) { track.onended = null; track.stop(); }
        const results = await Promise.allSettled(value.tracks.map(track => track.client.finish()));
        for (const result of results) if (result.status === 'rejected') warning(value, result.reason.message);
        await dispose(value);
        const incomplete = failed || results.some(result => result.status === 'rejected');
        if (incomplete) warning(value, 'This is a partial transcript; missing audio was not recovered.');
        if (value.settings.summaryEnabled && !incomplete) {
            value.status = 'summarizing';
            await publish(true);
            try { await summarize(value); }
            catch (error) { warning(value, error.message || 'AI summary failed. The transcript has been preserved.'); }
        }
        value.status = incomplete ? 'error' : 'complete';
        // Release credentials from the long-lived audio document after processing.
        value.settings = { includeMic: value.settings.includeMic };
        await publish(true);
        return { ok: true, state: snapshot(value) };
    })();
    return value.stopping;
}

chrome.runtime.onMessage.addListener((message, sender, respond) => {
    if (sender.id !== chrome.runtime.id || message.target !== 'offscreen') return;
    const task = message.type === 'start' ? start(message) : message.type === 'stop' ? stop() : Promise.resolve({ ok: false, error: 'Unsupported action.' });
    task.then(respond, error => respond({ ok: false, error: error.message || 'Recording failed.' }));
    return true;
});
