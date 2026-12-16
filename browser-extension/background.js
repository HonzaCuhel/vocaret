import { normalizeSettings } from './core.js';

let creating;
let starting = false;
const activeStates = new Set(['starting', 'recording', 'stopping', 'summarizing']);
const storageReady = chrome.storage.session.setAccessLevel({ accessLevel: 'TRUSTED_CONTEXTS' });

async function hasOffscreen() {
    return (await chrome.runtime.getContexts({ contextTypes: ['OFFSCREEN_DOCUMENT'], documentUrls: [chrome.runtime.getURL('offscreen.html')] })).length > 0;
}

async function ensureOffscreen() {
    if (await hasOffscreen()) return;
    if (!creating) {
        creating = chrome.offscreen.createDocument({ url: 'offscreen.html', reasons: ['USER_MEDIA'], justification: 'Keep the explicitly selected meeting audio stream running until Stop is pressed.' });
    }
    try { await creating; } finally { creating = null; }
}

async function saveState(state) {
    await storageReady;
    await chrome.storage.session.set({ meeting: state });
    const active = activeStates.has(state.status);
    await chrome.action.setBadgeText({ text: active ? (state.status === 'recording' ? 'REC' : '…') : state.status === 'error' ? '!' : '' });
    await chrome.action.setBadgeBackgroundColor({ color: state.status === 'error' ? '#9c352d' : '#bb263f' });
}

async function state() {
    await storageReady;
    const value = (await chrome.storage.session.get('meeting')).meeting || { status: 'idle', segments: [] };
    if (activeStates.has(value.status) && !await hasOffscreen() && !starting) {
        value.status = 'error';
        value.warning = 'Recording was interrupted by the browser. Received text is available for export.';
        await saveState(value);
    }
    return value;
}

chrome.runtime.onMessage.addListener((message, sender, respond) => {
    if (sender.id !== chrome.runtime.id || message.target !== 'background') return;
    const offscreen = sender.url === chrome.runtime.getURL('offscreen.html');
    const ui = ['popup.html', 'settings.html'].some(page => sender.url === chrome.runtime.getURL(page));
    if (!offscreen && !ui) return;
    (async () => {
        if (offscreen && message.type === 'state') {
            await saveState(message.state);
            return { ok: true };
        }
        if (!ui) throw new Error('Unsupported request.');
        if (message.type === 'status') return { ok: true, state: await state() };
        if (message.type === 'stop') {
            if (await hasOffscreen()) return await chrome.runtime.sendMessage({ target: 'offscreen', type: 'stop' });
            return { ok: true, state: await state() };
        }
        if (message.type === 'clear') {
            if (starting || activeStates.has((await state()).status)) throw new Error('Stop the meeting before clearing it.');
            if (await hasOffscreen()) await chrome.offscreen.closeDocument();
            await saveState({ status: 'idle', segments: [] });
            return { ok: true };
        }
        if (message.type === 'start') {
            if (starting) throw new Error('A meeting is already starting.');
            starting = true;
            try {
                if (activeStates.has((await state()).status)) throw new Error('Stop the active meeting first.');
                const settings = normalizeSettings((await chrome.storage.session.get('settings')).settings);
                // The popup receives activeTab only through the user's toolbar interaction.
                const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
                if (!tab?.id || !/^https?:/.test(tab.url || '')) throw new Error('Open the meeting website and start from the Vocaret toolbar popup.');
                await ensureOffscreen();
                const streamId = await chrome.tabCapture.getMediaStreamId({ targetTabId: tab.id });
                return await chrome.runtime.sendMessage({ target: 'offscreen', type: 'start', streamId, tabId: tab.id, settings });
            } finally { starting = false; }
        }
        throw new Error('Unsupported request.');
    })().then(respond, error => respond({ ok: false, error: error.message || 'The browser could not complete this action.' }));
    return true;
});
