# Privacy

Vocaret is local by default and offers explicit Soniox and OpenAI cloud options.
This document states exactly what leaves the Mac in each mode.

## What leaves your Mac

With **Nemotron or Parakeet selected**, microphone audio and transcripts stay on
the Mac. Speech recognition uses Core ML. Normal dictation makes no additional AI
formatting request. Optional local meeting notes use `llama-server` on `127.0.0.1`.

With **Soniox selected**, Vocaret opens an authenticated WebSocket to the chosen Soniox EU or
US endpoint while cloud dictation is active. **Nemotron · Soniox for meetings**
keeps dictation audio on the Mac while Soniox remains selected for meetings. The API key must belong to a project in
that same region; Soniox notes that regional access may require contacting its
support. Vocaret sends 16 kHz microphone audio plus
language hints and your vocabulary terms, and receives partial/final transcript
tokens using `stt-rt-v6`. With automatic detection and no saved language
preference, cloud dictation restricts recognition to macOS preferred languages
when Czech is among them. Other macOS language lists are soft hints. Choose
**All supported languages** for unrestricted recognition, or select a specific
language or list. Soniox applies language restrictions on a best-effort basis.
Cloud dictation stores a recovery WAV in a unique mode-0700 temporary directory
instead of retaining all audio in RAM. It is removed after completion,
cancellation or orderly termination; a crash can leave a temporary file until
system cleanup. If Vocaret cannot create the recovery file at startup, it uses
local in-memory dictation when the selected language supports local recognition.
Local fallback reads a saved WAV incrementally; a cloud failure
does not upload it elsewhere. If a compatible Nemotron model is already
cached, it can also show local captions while a Soniox connection is slow.
This preview stays on the Mac. Soniox documents no storage for
real-time requests unless storage is explicitly enabled (Vocaret does not enable
it) and separate [EU data residency](https://soniox.com/docs/data-residency).
Review [Soniox security and privacy](https://soniox.com/docs/security-and-privacy)
before opting in.

When a Soniox key is connected, Settings also calls the selected region's
`/v1/usage/summary` endpoint to display the month-to-date real-time speech-model
cost (including both v5 and v6 after an upgrade), request count, and processed audio duration. That request sends the API
key for authentication but no recording or transcript.

By default Vocaret inserts the finalized speech transcript immediately after local
personal-spelling corrections. It does not send the text to OpenAI or start a
local cleanup model, even if an older installation had AI dictation cleanup
enabled. History, Copy Last and insertion share that same final result. Optional
meeting notes can still use GPT-5 nano as described below.

**Type while speaking** is optional and off by default. When enabled, supported
editors receive draft text during recording and can save or sync those edits
before you stop, even if you later cancel. Vocaret checks the original field,
selection and inserted text on this Mac before updating the draft. It uses
Accessibility or targeted Unicode input for live edits. It skips live edits for
selected text and recognized password fields. If the target changes, a draft
may remain in the original editor. The final text is available through Copy Last.

Normal paste may use the clipboard. Vocaret restores the previous contents
after a confirmed paste unless the clipboard has changed. An unconfirmed
paste may leave the transcript on the clipboard. Local performance logs include
timings for recognition, corrections and delivery without the dictated text.

Review the [OpenAI API data controls](https://developers.openai.com/api/docs/guides/your-data)
before opting in.

The Soniox and OpenAI API keys are supplied by you and stored separately in the
macOS Data Protection Keychain when the app has a provisioning profile. Local
ad-hoc builds use `~/Library/Application Support/Vocaret/Secrets/soniox.key`
and `openai.key` instead; the directory is mode `0700`, each file is mode
`0600`, and they are excluded from backups. Keys are never stored in
`UserDefaults`, logs, or repository files.
There is no Vocaret analytics, telemetry, crash reporting, account, or operated
server.

**Model downloads**

1. Nemotron Unified downloads its quantized streaming model from Hugging Face
   ([Core ML conversion](https://huggingface.co/FluidInference/nemotron-labs-unified-asr-0.6b-coreml))
   the first time you dictate. Batch transcription can download a separate
   encoder from the same repository. Soniox recovery can use the batch model
   for supported languages.
2. Parakeet downloads the NVIDIA Parakeet TDT 0.6B v3
   [Core ML model](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml)
   the first time you use that engine.
3. Running `scripts/setup_llm.sh` downloads the optional language model
   (~2.4 GB) from Hugging Face and installs `llama.cpp` via Homebrew.

Models are cached in `~/Library/Application Support/Vocaret/Models/`.
With local Nemotron dictation and model retention enabled, Vocaret prepares the
cached streaming model at launch and keeps it ready between uses. The background
load reads local files only. The stream resets after dictation to clear its audio
and transcript buffers. Switching to Soniox Live releases the idle stream.
Local dictation and meeting notes work offline after the applicable downloads.
Soniox and GPT-5 nano require networking and their own paid API access.

## Live meetings

Meeting transcription follows the selected speech engine. Local engines
stay local and distinguish the microphone from system audio. With Soniox selected,
both tracks stream to the selected Soniox region over separate continuous
connections for live speaker diarization. Each connection is a separate billable
transcription stream. Speaker numbers identify voices within that track and
meeting; they are not real names or voice identities stored across meetings.
Unknown voices remain unidentified. Acoustic echo can appear in both tracks;
headphones reduce this duplication.

The microphone WAV is stored as 16 kHz mono; system audio keeps its native format.
The live audio queue is capped at 120 seconds of mono samples combined across
both tracks (about 7.7 MB), plus the current utterances or network frame.

If the queue fills or a passage fails, Vocaret retries from the recording after
the call. Cancelling while a meeting is being finalized or its notes are being generated also
keeps the WAV files for recovery. If recovery or saving fails, the raw WAV files remain on disk even
when automatic deletion is enabled. A partial transcript is marked as incomplete.
When a cloud track is recovered locally, its text is retained but individual
voice attribution is unavailable and the saved document says so. A cloud failure
does not send the recording to another provider.

Meeting notes use the same AI model selector as dictation. Selecting OpenAI nano
sends the speaker-labeled transcript, in bounded parts for long meetings, to
OpenAI's Responses API with `store: false`. Audio is not sent to OpenAI. Partial
summaries may be sent back to that same provider to produce a final summary.
When the selected provider fails, Vocaret preserves the raw transcript and marks
the summary incomplete; it does not silently switch to local Qwen. Local Qwen is
used only when selected. Turning off meeting notes skips both providers.

The optional [meeting MCP server](docs/meetings-mcp.md) reads saved Markdown
through a local process when the connected client calls it. The MCP server
neither indexes the files nor makes network requests. A client may provide
returned notes to its selected model. Check the client's data handling before
asking it to read a private meeting.

## What is stored on your Mac, and where

| What | Where | Default |
|---|---|---|
| Dictation history (plain text) | `~/Library/Application Support/Vocaret/dictation-history.md` | Kept — turn off with `keepDictationHistory` |
| Meeting transcripts (Markdown) | `~/Documents/Vocaret/Meetings/` | Kept |
| Raw meeting audio (WAV) | `~/Documents/Vocaret/Recordings/` | **Deleted** after transcription — opt in via *Keep Meeting Audio Files* |
| Models | `~/Library/Application Support/Vocaret/Models/` | Kept |
| Settings | `defaults` domain `com.jancuhel.vocaret` | — |
| Soniox/OpenAI API keys (optional) | Data Protection Keychain; separate protected local files for ad-hoc builds | Kept until removed in Settings |

Two consequences worth knowing:

- **`~/Documents` is synced to iCloud Drive** for anyone who enabled "Desktop &
  Documents Folders" in iCloud settings. If that is you, meeting transcripts
  leave your Mac — not to Vocaret, but to Apple. Turn that off, or move the files.
- These files are **not encrypted** beyond whatever FileVault gives you. They
  are indexed by Spotlight and included in Time Machine backups.

To delete everything Vocaret ever wrote:

```bash
rm -rf ~/Library/Application\ Support/Vocaret ~/Documents/Vocaret
defaults delete com.jancuhel.vocaret
security delete-generic-password -s com.jancuhel.vocaret.api-key -a soniox
security delete-generic-password -s com.jancuhel.vocaret.api-key -a openai
```

## Recording other people

Meeting mode records **everyone on the call**, because it captures your Mac's
audio output as well as your microphone.

In many jurisdictions you must inform the other participants; in some (for
example Germany, §201 StGB) recording a private conversation without consent is
a criminal offence, and in the EU the recording is personal data under the GDPR.
Vocaret shows a one-time warning before your first meeting recording, but the
legal responsibility is yours, not the software's.

If you are in the EU and record other people, **you** are the data controller
for those recordings. The author of Vocaret does not receive the data; if you
choose Soniox for dictation, Soniox is the external processor for that audio.

## Permissions Vocaret asks for

- **Microphone** — to record your voice.
- **Accessibility** — to type the transcript where your cursor is. This is a
  powerful permission; the source is public so you can verify how it is used
  (`Sources/VocaretCore/TextInserter.swift`).
- **System Audio Recording** — only for meeting mode, to hear other participants.
- **Automation for Spotify / Music** — only to send *pause* when a recording
  starts and *play* when it ends. Vocaret reads nothing else from these apps.

Vocaret is not sandboxed, because the Core Audio process tap and caret insertion
are not possible inside the App Sandbox.

## Data from earlier versions

Earlier versions could save a conversation and memory document in the local
`Companion` directory under Vocaret's Application Support directory. Updating
Vocaret preserves those files. The current app has no floating conversation
or memory editor and no longer loads those files.

## Media playback

YouTube playback control uses Automation and browser JavaScript through Apple
Events, restricted to YouTube video elements. It reads no page text or browsing
history and sends no browser data to agents. Resume checks the recording's token,
video source and playback position. Closing or navigating a tab discards its
marker. Allow JavaScript from Apple Events must be enabled in the chosen browser;
denied permissions are skipped. Spotify and Music continue to use their native
playback-state controls. Meeting capture never mutes system audio globally.
