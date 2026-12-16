# Vocaret Meetings browser extension

A dependency-free Manifest V3 extension for Chrome / Chromium Edge 116 or later. This first version records the explicitly selected meeting tab and optionally your microphone, shows a live Soniox transcript with speaker labels and timestamps, and exports Markdown. When enabled in the extension settings, GPT-5 nano creates structured meeting notes after Stop. It never uses a local model.

## Install locally

1. Open `chrome://extensions` (Edge: `edge://extensions`). Enable **Developer mode**, choose **Load unpacked**, and select this `browser-extension` directory.
2. Open the extension's **Settings**, enter your own Soniox key and choose its matching region. Leave languages empty for automatic detection, or restrict them with codes such as `cs,en,de`.
3. For your own voice, select **Include my microphone**, click **Grant microphone access**, and allow the browser/system prompt. This permission check immediately stops the microphone and sends no audio. Headphones reduce echo and duplicate speech.
4. Optionally enable **GPT-5 nano** and enter your OpenAI key. Save settings for this browser session.
5. Return to the meeting tab. Open the toolbar popup and click **Start this tab**. Inform participants before recording. Reopening the popup provides **Stop**, the live transcript and **Export Markdown**. Closing the popup does not stop recording.

The Mac app's preferences and Keychain entries are not shared with this extension. Browser settings, API keys and the latest result are held in `chrome.storage.session`, restricted to trusted extension contexts. They disappear after browser shutdown, extension reload or removal. Export your result before starting another meeting or ending the browser session. The extension is an unpacked preview; it has not been published to a store.

## Audio, speakers and meeting notes

- Only audio from the selected tab is captured; there is no screen/video capture, page scraping, content script, meeting bot, cross-tab capture or native-app bridge. The captured tab's audio is routed back to the speakers so the meeting remains audible.
- The offscreen document keeps capture and network connections alive while the popup or service worker is closed. Tab and microphone have independent Soniox `stt-rt-v5` streams with diarization enabled. Each stream uses mono PCM Float32 at the AudioContext sample rate.
- Soniox speaker IDs are scoped to a recording source. **Tab · Speaker 1** and **Microphone · Speaker 1** are different labels. They are not known names or persistent voice identities across meetings. People sharing a microphone can also be separated when the model distinguishes them. Echo, overlap and audio quality can cause mistakes; the extension does not promise identity recognition or perfect diarization.
- Provisional text and speaker labels are replaced on each Soniox update. Finalized tokens remain in the transcript. The live view follows the newest text; Markdown keeps the complete received transcript with timestamps. Partial speech after a failure is explicitly marked provisional.
- Stop flushes the last audio chunk, ends both Soniox streams, waits up to eight seconds for final responses, and then releases capture resources. Opening a connection has a ten-second deadline; media setup has a fifteen-second deadline. A network backlog exceeding three seconds of PCM stops capture visibly rather than silently dropping speech. Recordings have a two-hour duration cap and per-source limits of 200,000 characters, 50,000 tokens and 6,000 transcript segments. The received transcript remains exportable after failure; audio is not retained for recovery.
- If GPT-5 nano is enabled, the final speaker-labelled transcript goes to OpenAI's Responses API with `store: false`, low reasoning effort and a 90-second timeout. Notes cover summary, topics, decisions, action items and open questions. The prompt preserves the spoken language, explicit corrections and speaker attribution while removing filler. There is no automatic translation, tool use or local-model fallback.
- Interrupted recordings are exported as partial transcripts and do not automatically trigger AI summaries. An incomplete, refused or failed AI response is not presented as finished notes. The transcript stays available. Inputs beyond 300,000 characters are rejected visibly rather than silently truncated. AI notes are generated text and can contain errors; the raw transcript is always included in the export.

## Privacy and API access

Recording is initiated only by your toolbar popup click. Audio is transmitted directly to the Soniox endpoint for the chosen region (US or EU); that region requires a matching Soniox project key. Enabling notes separately transmits the transcript to OpenAI, whose processing location is not controlled by the Soniox region selector. API usage is billed to your own Soniox/OpenAI accounts; capturing tab and microphone uses two Soniox streams. Soniox/OpenAI service policies still apply; `store: false` does not by itself promise zero provider retention.

No keys are bundled, imported from the Mac app, sent to a Vocaret server, exposed to content scripts, logged or stored in browser sync/local storage. No audio file or telemetry is recorded. Other trusted extension contexts and the browser's developer tools can read session storage. This BYO-key preview is intended for your own browser; a public hosted service should issue short-lived Soniox credentials from its own authenticated backend instead of distributing a shared API key.

Permissions: `activeTab` scopes the chosen tab; `tabCapture` obtains its audio; `offscreen` owns media lifecycle; `storage` holds session data. The only HTTP host permission is `https://api.openai.com/*`; WebSocket destinations are restricted by extension CSP to the two Soniox realtime endpoints. No `<all_urls>` permission is requested.

## Verification

Run from the repository root:

```sh
node --test browser-extension/tests/*.test.mjs
```

Offline tests cover final/provisional speaker updates, track isolation and timestamps, protocol errors, size bounds, FIFO buffering, WebSocket configuration/ordering/disconnect/deadlines, transferable PCM chunks and final flush, summary request and completion validation, export ordering and manifest permissions. No npm install or build step is needed.

Live browser capture, actual microphone permission reuse, background recording, real diarization quality, paid Soniox/OpenAI calls and store installation still require a manual integration test. A useful acceptance run uses two speakers in the tab plus the optional microphone, leaves the popup closed for at least 90 seconds, reopens it to Stop, and checks that the final spoken sentence and all sources appear in the export. Test denied microphone permission and a network interruption separately; the UI must stop and preserve received text rather than claim a complete recording.

## Primary API references

- [Chrome tabCapture: user gesture, stream IDs, preserving playback](https://developer.chrome.com/docs/extensions/reference/api/tabCapture)
- [Chrome offscreen: media context and lifetime](https://developer.chrome.com/docs/extensions/reference/api/offscreen)
- [Chrome session storage and trusted-context access](https://developer.chrome.com/docs/extensions/reference/api/storage)
- [Soniox WebSocket configuration, speaker/timestamp tokens and finalization](https://soniox.com/docs/api-reference/stt/websocket-api)
- [Soniox regional deployments](https://soniox.com/docs/data-residency)
- [OpenAI Responses API](https://platform.openai.com/docs/api-reference/responses)
