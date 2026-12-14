# Dictation and meeting access test plan

Use synthetic audio and scratch editors for repeatable checks. Review recent real dictation history locally for missing context, wrong-language spans and broken terms. Keep its text out of fixtures, logs and pull requests. The original audio is needed to calculate word error rate. Record the model used, engine settings, warm or cold cache, macOS version and available memory for every replay.

| Area | Normal use and edge cases | Evidence to record |
| --- | --- | --- |
| Speech accuracy | Czech-only instructions, English-only instructions, Czech with English product names, a sentence that switches languages, Polish when explicitly allowed, German, short requests, long sentences, numbers, abbreviations, self-corrections and pauses. Include silence and a blocked microphone. | Compare against the spoken script. Track missing words, unintended language switches, substitutions, negations, numbers and named terms. Preserve ordinary bilingual speech. |
| Speech routing | Local-only mode, Soniox with preferred Czech and English, an explicitly selected language, a restricted list, and unrestricted detection. Simulate missing credentials, slow connection, failed writes, disconnect, Esc, and stopping while the first connection is pending. | Check the chosen engine, the actual request parameters, live captions before release, the final result and whether retained audio is preserved. Use a paid service only after approval and send synthetic audio only. |
| Response time | Record a short cold and warm sample, then a long dictation with pauses. Use both hold-to-talk and tap-to-toggle. Check idle after the model unloads. | Record time to microphone feedback, first caption, completion after release, active RAM and idle RAM separately. |
| Insert at caret | Insert into an AppKit editor and a browser input. Test insertion inside a line, selection replacement, accented text, multiline input, held modifiers, app switch, a different field in the same app, an unavailable app and revoked Accessibility. | Use a scratch target. Verify fields outside the original focus stay unchanged. Verify the transcript remains accessible, a newer clipboard write survives, and failed insertion has visible feedback. |
| Meeting MCP | Start the server over stdio, list in reverse order, search case-insensitively, read across page boundaries, and test empty results and folders. Try traversal, symlinks, special files, wrong filenames, oversized files and malformed tool requests. | Check the registered tools with the local Codex client. Use synthetic documents to exercise content retrieval. Confirm that recording files are outside the tool scope. |

Distinguish unit tests, end-to-end replays, and actual microphone and desktop app checks in the report. Any missed gate should show the actual measurement and the test environment.

## Repeatable checks

```sh
swift test -c release
python3 scripts/test_vocaret_meetings_mcp.py
bash scripts/generate_nemotron_accuracy_fixtures.sh /tmp/vocaret-dictation-fixtures
VOCARET_NEMOTRON_ACCURACY_FIXTURES=/tmp/vocaret-dictation-fixtures \
  swift test -c release --filter NemotronAccuracyReplayTests
```

The replay uses macOS speech voices and a cached Core ML streaming model. Its cases cover Czech, English, a Czech voice reading English, and a Czech-to-English switch with short and long pauses. The short-pause case must retain both clauses. Run the packaged app's `--selftest keys` and `--selftest mic-capture` with macOS permissions to verify desktop input and the native recording path.
