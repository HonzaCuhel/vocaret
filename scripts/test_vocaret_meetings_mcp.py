import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SERVER = Path(__file__).with_name("vocaret_meetings_mcp.py")
RECENT = "2026-12-04-093001-6211DA5F-E5C7-451A-A6B2-45AE5FC1110D.md"
LEGACY = "2026-12-02-154000.md"
MARKER = "> Recorded with Vocaret. This transcript contains other people's speech;"


def meeting(title, body):
    return f"# Meeting {title}\n\n{MARKER}\nhandle it accordingly.\n\n{body}"


def request(request_id, method, params=None):
    return {"jsonrpc": "2.0", "id": request_id, "method": method, "params": params or {}}


def call(request_id, name, **arguments):
    return request(request_id, "tools/call", {"name": name, "arguments": arguments})


def content(response):
    return json.loads(response["result"]["content"][0]["text"])


class MeetingMCPTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.root = Path(root.name)
        self.folder = self.root / "Meetings"
        self.folder.mkdir()

    def write(self, filename, body):
        (self.folder / filename).write_text(body, encoding="utf-8")

    def run_mcp(self, *messages, folder=None):
        initialize = request(1, "initialize", {
            "protocolVersion": "2025-11-25",
            "capabilities": {},
            "clientInfo": {"name": "test", "version": "1.0"},
        })
        initialized = {"jsonrpc": "2.0", "method": "notifications/initialized"}
        lines = [json.dumps(message) if isinstance(message, dict) else message
                 for message in (initialize, initialized, *messages)]
        process = subprocess.run(
            [sys.executable, str(SERVER), "--meetings-dir", str(folder or self.folder)],
            input="\n".join(lines) + "\n", capture_output=True, text=True, timeout=5,
        )
        self.assertEqual(process.returncode, 0, process.stderr)
        self.assertEqual(process.stderr, "")
        return [json.loads(line) for line in process.stdout.splitlines()]

    def test_negotiates_and_discovers_only_read_only_tools(self):
        hello, listing, ping = self.run_mcp(request(2, "tools/list"), request(3, "ping"))
        self.assertEqual(hello["result"]["protocolVersion"], "2025-11-25")
        self.assertEqual(hello["result"]["capabilities"], {"tools": {}})
        tools = listing["result"]["tools"]
        self.assertEqual({tool["name"] for tool in tools}, {
            "list_meetings", "search_meetings", "read_meeting",
        })
        self.assertTrue(all(tool["annotations"]["readOnlyHint"] for tool in tools))
        self.assertEqual(ping["result"], {})

    def test_lists_paged_metadata_and_searches_czech_notes_and_transcript(self):
        self.write(RECENT, meeting("Dec 4", "## Notes\n\nPŘÍŠTÍ krok: revize návrhu."))
        self.write(LEGACY, meeting("Dec 2", "## Transcript\n\nPříští týden dokončíme návrh."))
        _, first, second, search, missing = self.run_mcp(
            call(2, "list_meetings", limit=1),
            call(3, "list_meetings", before=RECENT),
            call(4, "search_meetings", query="příští"),
            call(5, "search_meetings", query="mimo záznam"),
        )
        self.assertEqual(content(first), {
            "meetings": [{"id": RECENT, "title": "Meeting Dec 4"}], "next_before": RECENT,
        })
        self.assertEqual(content(second), {"meetings": [{"id": LEGACY, "title": "Meeting Dec 2"}]})
        hits = content(search)["matches"]
        self.assertEqual([hit["id"] for hit in hits], [RECENT, LEGACY])
        self.assertIn("PŘÍŠTÍ krok", hits[0]["excerpt"])
        self.assertIn("dokončíme návrh", hits[1]["excerpt"])
        self.assertEqual(content(missing), {"matches": []})

    def test_reads_an_exact_page_of_original_markdown(self):
        document = meeting("Dec 4", "## Transcript\n\nŽluťoučký kůň\n" * 700)
        self.write(RECENT, document)
        _, first, second = self.run_mcp(
            call(2, "read_meeting", id=RECENT),
            call(3, "read_meeting", id=RECENT, offset=12000),
        )
        self.assertEqual(content(first)["next_offset"], 12000)
        self.assertLessEqual(len(content(second)["markdown"]), 12000)
        self.assertEqual(content(first)["markdown"] + content(second)["markdown"], document)
        self.assertNotIn("next_offset", content(second))

    def test_search_can_continue_after_a_page_without_matches(self):
        self.write(LEGACY, meeting("Dec 2", "Only hit"))
        for index in range(100):
            self.write(f"2026-12-03-130000-00000000-0000-4000-8000-{index:012d}.md",
                       meeting("Dec 3", "Synthetic transcript"))
        _, first = self.run_mcp(call(2, "search_meetings", query="only hit"))
        self.assertEqual(content(first)["matches"], [])
        _, second = self.run_mcp(call(2, "search_meetings", query="only hit",
                                      before=content(first)["next_before"]))
        self.assertEqual([match["id"] for match in content(second)["matches"]], [LEGACY])
        self.assertNotIn("next_before", content(second))

    def test_rejects_paths_links_non_meetings_and_large_or_invalid_documents(self):
        private = self.root / "private.md"
        private.write_text(meeting("private", "synthetic secret"), encoding="utf-8")
        symlink = "2026-11-01-111111.md"
        hardlink = "2026-11-01-111112.md"
        named_only = "2026-11-01-111113.md"
        huge = "2026-11-01-111114.md"
        invalid = "2026-11-01-111115.md"
        fifo = "2026-11-01-111116.md"
        (self.folder / symlink).symlink_to(private)
        os.link(private, self.folder / hardlink)
        os.mkfifo(self.folder / fifo)
        self.write(named_only, "# Meeting looks real\n\nBut it is unrelated")
        self.write(huge, meeting("large", "x" * (4 * 1024 * 1024)))
        (self.folder / invalid).write_bytes(meeting("invalid", "").encode() + b"\xff")
        self.write("unrelated.md", private.read_text(encoding="utf-8"))
        self.write(RECENT.removesuffix(".md") + ".wav", "synthetic audio marker")

        denied = ["../private.md", str(private), "unrelated.md", symlink, hardlink, named_only,
                  huge, invalid, fifo, RECENT.removesuffix(".md") + ".wav"]
        _, listing, search, *errors = self.run_mcp(
            call(2, "list_meetings"), call(3, "search_meetings", query="synthetic secret"),
            *(call(index, "read_meeting", id=value) for index, value in enumerate(denied, 4)),
        )
        self.assertEqual(content(listing), {"meetings": []})
        self.assertEqual(content(search), {"matches": []})
        self.assertEqual(len(errors), len(denied))
        self.assertTrue(all(error["result"]["isError"] for error in errors))
        self.assertNotIn("synthetic secret", json.dumps(errors))

    def test_handles_missing_and_refuses_a_symlinked_meetings_folder(self):
        self.write(RECENT, meeting("Dec 4", "synthetic content"))
        link = self.root / "linked"
        link.symlink_to(self.folder, target_is_directory=True)
        _, missing = self.run_mcp(call(2, "list_meetings"), folder=self.root / "missing")
        _, blocked = self.run_mcp(call(2, "list_meetings"), folder=link)
        self.assertEqual(content(missing), {"meetings": []})
        self.assertTrue(blocked["result"]["isError"])

    def test_rejects_invalid_arguments_and_recovers_from_invalid_or_large_lines(self):
        _, malformed, oversized, search, reading, listing = self.run_mcp(
            "[broken", "x" * (70 * 1024),
            call(2, "search_meetings", query=" "), call(3, "read_meeting", id=RECENT, offset=True),
            call(4, "list_meetings", limit=0),
        )
        self.assertEqual(malformed["error"]["code"], -32700)
        self.assertEqual(oversized["error"]["code"], -32700)
        self.assertTrue(all(item["result"]["isError"] for item in [search, reading, listing]))


if __name__ == "__main__":
    unittest.main()
