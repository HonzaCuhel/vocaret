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

Change the shortcuts in **Settings → Shortcuts**. Open the menu bar app to see your dictation history, meetings, speaking metrics, and Coach.

- **Dictation.** The floating bar shows live words and microphone activity. Allow **Microphone** to record and **Accessibility** to insert text. Without Accessibility, copy the result from the clipboard.
- **Meetings.** Allow **System Audio Recording** to capture the call alongside your microphone. Local transcripts distinguish **Me** and **Them**. Soniox can label individual speakers within a track. Tell everyone before recording and use headphones to reduce echo.
- **Notes and playback.** Choose local Qwen or GPT-5 nano for optional meeting notes. Vocaret can pause Spotify, Music, or supported browser playback while you record. Browser automation permissions are only needed for that option.

## Speech engines and performance

| Engine | Processing | What to expect |
| --- | --- | --- |
| **Nemotron Unified** | Local Core ML | Live dictation. Supports **25 European languages**, including Czech, English, and German. The streaming model uses about **621 MB on disk**. Batch transcription can download a separate encoder. |
| **Parakeet** | Local Core ML | An alternative local engine. Downloads its model on first use. |
| **Soniox Live** | Optional paid cloud service | Live dictation and meetings with a user-supplied API key. Choose Soniox in Settings and select a processing region. A failed stream can use the retained audio for local recovery. |

The first local use downloads and prepares a model. Keeping Nemotron ready leaves it loaded for **up to 60 seconds idle** when enabled. This is a setting. The disk figure above is the sum of model file sizes in the streaming cache on one Apple Silicon Mac.

Local meetings decode passages as they become available and keep recovery audio on disk. The final wait includes any outstanding speech processing and optional AI notes. Turning meeting notes off avoids loading a separate local notes model. More detail on data flow and how to keep or delete audio is in [Privacy](PRIVACY.md).

## Development

```sh
swift build
swift test
.build/debug/Vocaret --transcribe audio.wav --language auto
.build/release/Vocaret --render-window /tmp/ui
.build/release/Vocaret --render-meetings /tmp/meeting-ui
```

Build a release executable with `swift build -c release` before rendering the UI. To verify permissions and real input on a Mac with Vocaret installed, use the [runtime checks](AGENTS.md#build-test-and-development-commands).

Optional local meeting notes use the Qwen model installed by `./scripts/setup_llm.sh`. GPT-5 nano sends transcript text to OpenAI when selected. Dictation inserts the recognized words immediately after recognition without a separate AI formatting request.

<details>
<summary>Remove Vocaret</summary>

Quit Vocaret and move it from Applications to the Trash. To remove saved transcripts, models, or preferences too, review `~/Library/Application Support/Vocaret`, `~/Documents/Vocaret`, and the matching app permissions in **System Settings → Privacy & Security**. Remote provider keys are stored as Vocaret entries in Keychain. Back up recordings and transcripts you want to keep.

</details>

## License

[Apache-2.0](LICENSE) · [Third-party notices](THIRD-PARTY-NOTICES.md) · [Report an issue](https://github.com/HonzaCuhel/vocaret/issues)
