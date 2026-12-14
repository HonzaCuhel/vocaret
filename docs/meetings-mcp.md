# Use saved Vocaret meetings in Codex

Vocaret saves meeting notes and transcripts as Markdown in `~/Documents/Vocaret/Meetings`. The optional MCP server lets Codex look them up when you ask. Use it only with meetings you are authorized to share with your chosen client and model.

## Enable access

Run these commands from the Vocaret repository. The server needs Python 3.9 or later and uses the standard library.

```sh
mkdir -p "$HOME/Library/Application Support/Vocaret/MCP"
install -m 644 scripts/vocaret_meetings_mcp.py "$HOME/Library/Application Support/Vocaret/MCP/vocaret_meetings_mcp.py"
codex mcp add vocaret-meetings -- /usr/bin/python3 "$HOME/Library/Application Support/Vocaret/MCP/vocaret_meetings_mcp.py"
codex mcp get vocaret-meetings
```

Start a new Codex session after registration. If macOS prompts for Documents access, grant it only if you want this client to read the saved meetings. To use a separate collection, pass `--meetings-dir` and the absolute path to its dedicated folder after the Python script path in the registration command.

Ask Codex directly, for example, “Search my Vocaret meeting notes for the migration plan and summarize the decisions with the meeting dates.” Use a title or meeting ID when you want to scope the request to a particular source.

## Available tools

- `list_meetings` lists saved meeting titles and IDs, newest first.
- `search_meetings` finds an exact phrase with case ignored and returns one short excerpt per matching meeting.
- `read_meeting` returns the original Markdown, including notes and transcript if saved, in pages of up to 12,000 characters. Pass `next_offset` back as `offset` to read the next page.

Pass `next_before` back as `before` to continue listing or searching older meetings. A search page can have no matches and still return `next_before`.

The server reads Vocaret meeting documents up to 2 MiB directly within the configured folder. It does not index meetings, retain copies, access recordings, or use the network. Tool output goes to the connected client. A cloud-backed client may send that text to its configured model and retain it as part of the conversation.

To disable access for new Codex sessions, run `codex mcp remove vocaret-meetings`.
