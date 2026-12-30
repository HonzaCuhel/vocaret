# Vocaret

**Local-first dictation and meeting transcripts for Apple Silicon Macs.**

Hold a shortcut, speak, and release to insert text at your cursor. Follow live meeting transcripts with audio from both sides of the call.

[Download the latest release](https://github.com/HonzaCuhel/vocaret/releases/latest) · [Try the interactive demo](https://honzacuhel.github.io/vocaret/#demo) · [Privacy](PRIVACY.md)

[![Vocaret demo poster showing a live caption in the floating recorder](docs/assets/vocaret-product-poster.jpg)](https://honzacuhel.github.io/vocaret/#demo)

[Watch the 16-second promo (MP4)](docs/assets/vocaret-product-demo.mp4) · [Edit the HyperFrames source or refresh the image](promo/README.md#landing-page-and-readme-demo)

## Install

Requires **Apple Silicon and macOS 14.4 or later**. The prebuilt release may lag behind the source shown above.

**Download.** Open the Apple Silicon DMG from [Releases](https://github.com/HonzaCuhel/vocaret/releases/latest), drag Vocaret into Applications, and launch it. The prebuilt preview is ad-hoc signed. macOS may ask you to approve it in **System Settings → Privacy & Security**. To update, download the newer DMG and replace the app.

**Build the current source.** Install Swift 6 or later via Xcode or the Command Line Tools, then run:

```sh
git clone https://github.com/HonzaCuhel/vocaret.git
cd vocaret
./scripts/build_app.sh --install
```

The script installs and launches `~/Applications/Vocaret.app`. To update a source install, run `git pull --ff-only` in the same checkout and repeat the install command. macOS may ask for Accessibility again after an ad-hoc rebuild.

## Use

| Task | Default shortcut |
| --- | --- |
| Dictate | Hold `⌃⌥D`, speak, and release to insert. Tap once to start and again to stop. |
| Record a meeting | Press `⌃⌥M` to start or stop. |
| Cancel a dictation | Press `Esc`. |

Change the shortcuts in **Settings → Dictation** or **Meetings**. Changes apply immediately. Open Vocaret from the menu bar for history, meetings, and Coach tips in the app’s language.

![Vocaret’s floating recorder showing a Czech live caption, with Cancel and Stop controls](assets/floating-recorder.png)

- **Dictation.** The floating bar shows live words and microphone activity. Allow **Microphone** to record and **Accessibility** to insert text. Without Accessibility, copy the result from the clipboard.
- **Type while speaking.** Enable this in Settings → Dictation to see draft words at the cursor with Soniox Live or streaming Nemotron. Start with a caret in an editable field. Moving the caret or changing fields interrupts live typing. Use **Copy Last** for the final text if Vocaret cannot confirm an edit. Esc removes a draft only while its original field, text and caret still match. Fields without live editing support use normal insertion on release.
- **Meetings.** Allow **System Audio Recording** to capture the call alongside your microphone. Local transcripts distinguish **Me** and **Them**. Soniox can label individual speakers within a track. Tell everyone before recording and use headphones to reduce echo.
- **Notes and playback.** Choose local Qwen or GPT-6 Luna in [meeting notes settings](assets/meeting-notes-settings.png). Vocaret can pause Spotify, Music, or supported browser playback while you record. Browser automation permissions are only needed for that option.
- **Meetings in Codex.** The optional [read-only MCP server](docs/meetings-mcp.md) can list, search, and read saved meeting notes and transcripts.

## Speech engines and performance

| Engine | Processing | What to expect |
| --- | --- | --- |
| **Nemotron Unified** | Local Core ML | Live dictation. Supports **25 European languages**, including Czech, English, and German. The streaming model uses about **621 MB on disk**. Batch transcription can download a separate encoder. |
| **Parakeet** | Local Core ML | An alternative local engine. Downloads its model on first use. |
| **Soniox Live** | Optional paid cloud service | Live dictation and meetings with a user-supplied API key. Choose Soniox in Settings and select a processing region. A failed stream can use the retained audio for local recovery. |

Choose a fixed spoken language in **Settings → Dictation** for single-language dictation. Auto-detect supports switching languages as you speak. Meetings have their own language setting.

Choose **Soniox Live** to stream dictation and meetings to Soniox. Choose **Nemotron · Soniox for meetings** for local dictation and cloud meetings. Existing offline dictation settings keep that split on upgrade.

The first local use downloads and prepares a model. With **Keep Nemotron ready for live dictation** enabled, Vocaret loads the cached streaming model in the background and keeps it ready between dictations. Cold preparation can still take time after launch. Turn this off to release it after dictation. The disk figure above is the sum of model file sizes in the streaming cache on one Apple Silicon Mac.

Local meetings decode passages as they become available and keep recovery audio on disk. The final wait includes any outstanding speech processing and optional AI notes. Turning meeting notes off avoids loading a separate local notes model. More detail on data flow and how to keep or delete audio is in [Privacy](PRIVACY.md).

**60-minute replays on an M3 Pro with 18 GB RAM**

| Replay | Result |
| --- | --- |
| Local Nemotron from a single WAV | **240/240** synthetic phrases detected, **625 MiB** peak process RSS, **168 s** decoding plus **137 s** cold model load |
| Simulated Soniox responses, two tracks | **28,800/28,800** tokens preserved, correct 60-minute timestamps, **107 MiB** highest sampled process RSS |

The local fixture repeats about 5.5 seconds of speech every 15 seconds. The cloud fixture uses a simulated transport. Neither replay measures a live call or AI notes. [Reproduce the local run](scripts/benchmark_meeting.sh).

## Development

```sh
swift build
swift test
.build/debug/Vocaret --transcribe audio.wav --language auto
.build/release/Vocaret --render-window /tmp/ui
.build/release/Vocaret --render-meetings /tmp/meeting-ui
```

Build a release executable with `swift build -c release` before rendering the UI. To refresh the recorder image, run `swift run Vocaret --selftest hud --out /tmp/vocaret-hud.log` and copy `/tmp/hud-recording.png` to `assets/floating-recorder.png`. To verify permissions and real input on a Mac with Vocaret installed, use the [runtime checks](AGENTS.md#build-test-and-development-commands).

Optional local meeting notes use the Qwen model installed by `./scripts/setup_llm.sh`. GPT-6 Luna sends transcript text to OpenAI when selected. Dictation inserts the recognized words immediately after recognition without a separate AI formatting request.

<details>
<summary>Remove Vocaret</summary>

Quit Vocaret and move it from Applications to the Trash. To remove saved transcripts, models, or preferences too, review `~/Library/Application Support/Vocaret`, `~/Documents/Vocaret`, and the matching app permissions in **System Settings → Privacy & Security**. Remote provider keys are stored as Vocaret entries in Keychain. Back up recordings and transcripts you want to keep.

</details>

## License

[Apache-2.0](LICENSE) · [Third-party notices](THIRD-PARTY-NOTICES.md) · [Report an issue](https://github.com/HonzaCuhel/vocaret/issues)
