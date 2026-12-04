import { markdown, transcriptText } from './core.js';

const $ = id => document.getElementById(id);
const activeStates = new Set(['starting', 'recording', 'stopping', 'summarizing']);
let current = { status: 'idle', segments: [] };
let pending = false;
const names = { idle: 'Ready', starting: 'Connecting audio and Soniox…', recording: 'Recording selected tab', stopping: 'Finalizing transcription…', summarizing: 'Creating notes with GPT-5 nano…', complete: 'Meeting complete', error: 'Recording interrupted' };

function render(state) {
    current = state;
    const busy = activeStates.has(state.status);
    $('status').textContent = `${names[state.status] || state.status}${state.status === 'recording' && state.includeMic ? ' + microphone' : ''}`;
    $('warning').hidden = !state.warning;
    $('warning').textContent = state.warning || '';
    $('start').disabled = pending || busy;
    $('stop').disabled = !['starting', 'recording'].includes(state.status);
    $('export').disabled = !state.segments?.length;
    $('clear').disabled = busy || pending;
    const transcript = transcriptText(state.segments || []);
    if ($('transcript').textContent !== transcript) {
        $('transcript').textContent = transcript || 'Speech will appear here.';
        if (busy) $('transcript').scrollTop = $('transcript').scrollHeight;
    }
    $('summary-section').hidden = !state.summary;
    $('summary').textContent = state.summary || '';
}

async function request(type) {
    const result = await chrome.runtime.sendMessage({ target: 'background', type });
    if (!result?.ok) throw new Error(result?.error || 'Could not contact the recorder. Reopen the extension and try again.');
    if (result.state) render(result.state);
    return result;
}

function showError(error) { $('warning').hidden = false; $('warning').textContent = error.message; }

$('start').addEventListener('click', async () => {
    if (current.segments?.length && !window.confirm('Start a new meeting? Export the current result first if you want to keep it.')) return;
    pending = true;
    render(current);
    try { await request('start'); }
    catch (error) { showError(error); }
    finally { pending = false; $('start').disabled = activeStates.has(current.status); }
});
$('stop').addEventListener('click', () => request('stop').catch(showError));
$('clear').addEventListener('click', async () => {
    if (current.segments?.length && !window.confirm('Clear this meeting result? Export it first if needed.')) return;
    try { await request('clear'); await request('status'); } catch (error) { showError(error); }
});
$('settings').addEventListener('click', () => chrome.runtime.openOptionsPage());
$('export').addEventListener('click', () => {
    const blob = new Blob([markdown(current)], { type: 'text/markdown;charset=utf-8' });
    const url = URL.createObjectURL(blob);
    const link = document.createElement('a');
    link.href = url;
    link.download = `vocaret-meeting-${(current.startedAt || new Date().toISOString()).replace(/[:.]/g, '-')}.md`;
    link.click();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
});
chrome.storage.onChanged.addListener((changes, area) => {
    if (area === 'session' && changes.meeting?.newValue) render(changes.meeting.newValue);
});
request('status').catch(showError);
