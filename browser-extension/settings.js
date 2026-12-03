import { normalizeSettings } from './core.js';
const $ = id => document.getElementById(id);

async function load() {
    await chrome.storage.session.setAccessLevel({ accessLevel: 'TRUSTED_CONTEXTS' });
    const settings = (await chrome.storage.session.get('settings')).settings || {};
    for (const key of ['sonioxKey', 'openaiKey', 'region']) $(key).value = settings[key] || (key === 'region' ? 'us' : '');
    $('languages').value = (settings.languages || []).join(',');
    $('includeMic').checked = !!settings.includeMic;
    $('summaryEnabled').checked = !!settings.summaryEnabled;
}

$('form').addEventListener('submit', async event => {
    event.preventDefault();
    try {
        const settings = normalizeSettings({
            sonioxKey: $('sonioxKey').value, openaiKey: $('openaiKey').value, region: $('region').value,
            languages: $('languages').value, includeMic: $('includeMic').checked, summaryEnabled: $('summaryEnabled').checked
        });
        await chrome.storage.session.set({ settings });
        $('message').textContent = 'Saved. Changes apply to the next recording.';
    } catch (error) { $('message').textContent = error.message; }
});

$('grantMic').addEventListener('click', async () => {
    try {
        const stream = await navigator.mediaDevices.getUserMedia({ audio: true, video: false });
        stream.getTracks().forEach(track => track.stop());
        $('message').textContent = 'Microphone permission granted. No audio was stored or transmitted by this check.';
    } catch { $('message').textContent = 'Microphone access was denied or unavailable. Allow access in browser and system privacy settings, then try again.'; }
});
$('forget').addEventListener('click', async () => {
    const response = await chrome.runtime.sendMessage({ target: 'background', type: 'status' });
    if (!response?.ok || ['starting', 'recording', 'stopping', 'summarizing'].includes(response.state?.status)) {
        $('message').textContent = 'Stop the active meeting and wait for processing before forgetting credentials.';
        return;
    }
    await chrome.storage.session.remove('settings');
    await load();
    $('message').textContent = 'Keys and settings removed from the extension session.';
});
load().catch(() => { $('message').textContent = 'Could not load session settings.'; });
