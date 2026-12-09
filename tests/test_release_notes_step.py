"""
Tests for release.yml's AI release notes step.

The step runs on a release: it lists commits since the previous release,
asks Ollama (gemma4:31b) for notes, and PATCHes the release body. Until
2026-12-09 it failed silently. 10 of the last 30 releases kept GitHub's
generated body, because the call hit `curl --max-time 120`, the step still
passed, and nothing said so:

- v0.20.100, .96 and .89 had an empty compare. gemma4:31b then took
  246-356 s (model-testing release_notes_replay, run 48387298207).
- v0.20.88, .80, .78, .77 and .74 had commits. Each step ran 121 s. Warm,
  the slowest call with commits was 66 s, so the cold load of a 19 GB model
  pushed them over.

These tests run the step's own script, cut out of release.yml, against a
fake `curl` on PATH. They need bash and jq, as the runner has.
"""

from __future__ import annotations

import json
import os
import re
import stat
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
WORKFLOW = (ROOT / ".github" / "workflows" / "release.yml").read_text()


def jobs() -> dict[str, str]:
    """Each top-level job's text, keyed by job id (2-space indent under jobs:)."""
    body = WORKFLOW.split("\njobs:\n", 1)[1]
    parts = re.split(r"(?m)^  ([a-z][a-z0-9_-]*):\n", body)
    return {parts[i]: parts[i + 1] for i in range(1, len(parts), 2)}


def step_script(name: str) -> str:
    """The `run: |` block of the step called `name`, dedented."""
    m = re.search(rf"(?m)^(\s*)- name: {re.escape(name)}\n", WORKFLOW)
    assert m, f"no step named {name!r}"
    indent = len(m.group(1))
    rest = WORKFLOW[m.end():]
    run = re.search(r"(?m)^(\s*)run: \|\n", rest)
    assert run, "step has no run block"
    lines, body_indent = [], None
    for line in rest[run.end():].splitlines():
        if line.strip() and (len(line) - len(line.lstrip())) <= indent + 2:
            break
        if body_indent is None and line.strip():
            body_indent = len(line) - len(line.lstrip())
        lines.append(line[body_indent:] if body_indent and line.strip() else "")
    return "\n".join(lines) + "\n"


FAKE_CURL = r"""#!/usr/bin/env bash
# Records every call; answers by URL. Fixtures come from the environment.
printf '%s\n' "$*" >> "$CURL_LOG"
url=""; maxtime=""; prev=""
for a in "$@"; do
  [ "$prev" = "--max-time" ] && maxtime="$a"
  case "$a" in http*) url="$a" ;; esac
  prev="$a"
done
case "$url" in
  */api/generate) echo "maxtime=$maxtime" >> "$CURL_LOG"; printf '%s' "$FAKE_GENERATE" ;;
  */compare/*) printf '%s' "$FAKE_COMPARE" ;;
  */releases/tags/*) printf '{"id": 7}' ;;
  */releases/7) echo "PATCHED" >> "$CURL_LOG"; printf '{}' ;;
  */releases) printf '[{"tag_name":"v1.2.3"},{"tag_name":"v1.2.2"}]' ;;
  *) echo "unexpected url $url" >&2; exit 22 ;;
esac
"""


def run_step(tmp_path: Path, commits: list[str], generate: str) -> tuple[subprocess.CompletedProcess, str]:
    bindir = tmp_path / "bin"
    bindir.mkdir()
    curl = bindir / "curl"
    curl.write_text(FAKE_CURL)
    curl.chmod(curl.stat().st_mode | stat.S_IEXEC)
    log = tmp_path / "curl.log"
    log.touch()
    env = {
        "PATH": f"{bindir}:{os.environ['PATH']}",
        "CURL_LOG": str(log),
        "FAKE_COMPARE": json.dumps({"commits": [{"commit": {"message": m}} for m in commits]}),
        "FAKE_GENERATE": generate,
        "GITHUB_TOKEN": "t",
        "TAG": "v1.2.3",
        "REPO": "dvystrcil/open-terminal-docker",
    }
    proc = subprocess.run(["bash", "-e", "-c", step_script("Generate AI release notes")],
                          env=env, capture_output=True, text=True, timeout=30)
    return proc, log.read_text()


def test_release_notes_run_in_their_own_job_that_deploy_does_not_wait_for():
    j = jobs()
    assert "Generate AI release notes" not in j["promote"]
    assert "Generate AI release notes" in j["release-notes"]
    assert re.search(r"(?m)^    needs: promote$", j["release-notes"])
    assert "release-notes" not in j["deploy"]
    # The PATCH needs write access to the release.
    assert re.search(r"(?m)^      contents: write$", j["release-notes"])


def test_notes_are_written_when_there_are_commits(tmp_path):
    proc, log = run_step(tmp_path, ["feat: x (#1)\n\nbody"], json.dumps({"response": "## What's Changed\n- x"}))
    assert proc.returncode == 0, proc.stderr
    assert "/api/generate" in log and "PATCHED" in log


def test_the_ollama_call_waits_long_enough_for_a_cold_load(tmp_path):
    _, log = run_step(tmp_path, ["feat: x (#1)"], json.dumps({"response": "notes"}))
    assert int(re.search(r"maxtime=(\d+)", log).group(1)) >= 600


def test_an_empty_compare_skips_the_model_and_keeps_githubs_notes(tmp_path):
    proc, log = run_step(tmp_path, [], json.dumps({"response": "invented"}))
    assert proc.returncode == 0, proc.stderr
    assert "/api/generate" not in log and "PATCHED" not in log
    assert "::notice::" in proc.stdout


def test_no_notes_back_is_a_warning_not_silence(tmp_path):
    proc, log = run_step(tmp_path, ["feat: x (#1)"], "")
    assert proc.returncode == 0, proc.stderr
    assert "PATCHED" not in log
    assert "::warning::" in proc.stdout


@pytest.mark.parametrize("body", ['{"response": ""}', '{"error": "model not found"}',
                                  '{"respo'])  # cut off mid-body
def test_an_empty_or_error_answer_is_also_a_warning(tmp_path, body):
    proc, log = run_step(tmp_path, ["feat: x (#1)"], body)
    assert "PATCHED" not in log
    assert "::warning::" in proc.stdout
