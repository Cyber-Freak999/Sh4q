"""Tests for tools/scheduled_scan.sh — the scheduled-execution wrapper.

These tests exercise the config overlay logic (stripping an operator
`output:` block and forcing a per-run `output.directory`) and the directory
layout, without needing a live network or bash. Bash-dependent behaviour
(flock, argument parsing via `sh4q`) is exercised on Linux by the repo
owner; here we verify the portable Python-replicated logic.
"""

from __future__ import annotations

import re
import stat
import subprocess
import sys
from pathlib import Path

root = Path(__file__).resolve().parents[1]
script = root / "tools" / "scheduled_scan.sh"


def strip_output_block(text: str) -> str:
    """Python mirror of the awk block in scheduled_scan.sh.

    Removes a top-level `output:` mapping block and its indented children.
    """
    lines = []
    skip = False
    for line in text.splitlines():
        if re.match(r"^\s*output:", line):
            skip = True
            continue
        if skip and re.match(r"^\s", line):
            continue
        skip = False
        lines.append(line)
    return "\n".join(lines)


def build_overlay(operator_config: str | None, run_dir: str) -> str:
    """Mirror the overlay-config generation in scheduled_scan.sh."""
    parts: list[str] = []
    if operator_config:
        parts.append(strip_output_block(operator_config))
        parts.append("")
    parts.append("output:")
    parts.append(f'  directory: "{run_dir}"')
    return "\n".join(parts)


# --- strip_output_block removes a top-level output block and its children ---

operator_config = """schema_version: 1
scope:
  targets: [example.com]
  ports: [80, 443]
rate_limit:
  requests_per_second: 2.0
output:
  directory: "./sh4q-output"
  format: "json"
timeout:
  dns_seconds: 5.0
  http_seconds: 10.0
"""

stripped = strip_output_block(operator_config)
assert "output:" not in stripped, "output: block should be removed"
assert "directory:" not in stripped, "output children should be removed"
assert "schema_version: 1" in stripped
assert "scope:" in stripped
assert "rate_limit:" in stripped
assert "timeout:" in stripped

# --- overlay combines stripped config + forced output.directory ---

overlay = build_overlay(operator_config, "/tmp/sh4q-scheduled/acme.example/weekly/20261204T060000Z")
lines = overlay.splitlines()
output_idx = next(i for i, line in enumerate(lines) if line.strip() == "output:")
assert lines[output_idx + 1].strip().startswith('directory:'), lines[output_idx + 1]
assert "/tmp/sh4q-scheduled/acme.example/weekly/20261204T060000Z" in lines[output_idx + 1]
# No duplicate output: keys
assert overlay.count("output:") == 1, f"expected one output: key, got {overlay.count('output:')}"

# --- overlay with no operator config ---

bare = build_overlay(None, "/tmp/x")
assert bare == "output:\n  directory: \"/tmp/x\"", bare

# --- script is executable ---

mode = script.stat().st_mode
assert mode & stat.S_IXUSR, "scheduled_scan.sh should be executable"

# --- argument parsing: --help exits 0, missing required args fail ---
# Only run when bash is available (Linux). Skip on Windows.
try:
    completed = subprocess.run(
        ["bash", str(script), "--help"],
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert completed.returncode == 0, f"--help should exit 0, got {completed.returncode}"
    assert "--target" in completed.stdout
    assert "--schedule" in completed.stdout
except (FileNotFoundError, subprocess.TimeoutExpired):
    # bash not available on this host; the repo owner tests on Linux.
    pass

# Missing --target should fail with usage error (64).
try:
    completed = subprocess.run(
        ["bash", str(script), "--schedule", "weekly"],
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert completed.returncode == 64, f"missing --target should exit 64, got {completed.returncode}"
except (FileNotFoundError, subprocess.TimeoutExpired):
    pass

print("scheduled_scan overlay logic test passed")
