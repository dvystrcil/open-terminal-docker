"""The image must not start, or ship, the retired story-bible HTTP bridge.

A deployment may still set BRIDGE_TOKEN, BRIDGE_PORT and BIBLE_ROOT and expose
port 8765 for a while. The entrypoint has to ignore those, so the check is that
it never mentions them. The image-level check is tests/no-bridge-test.sh.
"""

from __future__ import annotations

import re
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
ENTRYPOINT = (REPO / "entrypoint.sh").read_text()
BRIDGE = re.compile(r"bible|bridge|8765", re.I)


def test_entrypoint_does_not_mention_the_bridge():
    hits = [line for line in ENTRYPOINT.splitlines() if BRIDGE.search(line)]
    assert hits == []


def test_no_shipped_helper_mentions_the_bridge():
    # COPY helpers/ /app/helpers/ puts every file here in the image
    files = [p for p in (REPO / "helpers").rglob("*") if p.is_file() and "__pycache__" not in p.parts]
    assert len(files) >= 5, "helpers/ looks empty, so this check would prove nothing"
    hits = [p.name for p in files if BRIDGE.search(p.name) or BRIDGE.search(p.read_text())]
    assert hits == []


def test_every_exec_path_still_starts_the_server():
    # no iptables, egress firewall, default
    execs = re.findall(r"^\s*exec (?:open-terminal|capsh) .*$", ENTRYPOINT, re.M)
    assert [e.strip() for e in execs] == [
        'exec open-terminal "$@"',
        'exec capsh --drop=cap_net_admin -- -c "exec open-terminal $*"',
        'exec open-terminal "$@"',
    ]
