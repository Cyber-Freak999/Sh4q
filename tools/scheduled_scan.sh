#!/usr/bin/env bash
#
# sh4q-scheduled-scan — run a Sh4q scan on a schedule, safely.
#
# Designed to be called from cron or a systemd timer. Each run is isolated in
# its own timestamped output directory, guarded by a flock so overlapping
# invocations cannot corrupt the same database, and compared against the
# previous run with `sh4q diff` so operators only hear about change.
#
# Usage:
#   sh4q-scheduled-scan \
#       --target acme-bank.example \
#       --template config/weekly-passive.yaml \
#       --config config/acme-scope.yaml \
#       --schedule acme-passive \
#       --previous-scan-id <id-or-empty>
#
# Environment:
#   SH4Q_OUTPUT_ROOT   default sh4q-output
#   SH4Q_BIN           default sh4q
#   LOCK_TIMEOUT       seconds to wait for the flock (default 0 = fail fast)
#
# Exit codes mirror sh4q: 0 success, 1 scope denied, 2 adapter/config/storage
# failure, 130 interrupted, 64 usage error, 70 lock contention.

set -euo pipefail

SH4Q_BIN="${SH4Q_BIN:-sh4q}"
OUTPUT_ROOT="${SH4Q_OUTPUT_ROOT:-sh4q-output}"
LOCK_TIMEOUT="${LOCK_TIMEOUT:-0}"

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
log() { printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }

die() {
    local code="${1:-1}"
    shift
    log "ERROR: $*"
    exit "$code"
}

usage() {
    cat >&2 <<EOF
Usage: $0 --target TARGET [--template TEMPLATE] [--config CONFIG]
        --schedule SCHEDULE [--previous-scan-id ID]
        [--dry-run-only] [--no-diff]

Options:
  --target TARGET          Hostname to scan (required)
  --template TEMPLATE      Optional scan template path
  --config CONFIG          Optional config file path
  --schedule SCHEDULE      Schedule name, used for output directory layout
  --previous-scan-id ID    Scan ID to diff against (empty = first run)
  --dry-run-only           Stop after sh4q scan --dry-run (validation)
  --no-diff                Skip the sh4q diff step
  --lock-timeout SECONDS   Seconds to wait for the lock (default 0 = fail fast)
EOF
    exit 64
}

# -----------------------------------------------------------------------------
# Parse arguments
# -----------------------------------------------------------------------------
TARGET=""
TEMPLATE=""
CONFIG=""
SCHEDULE=""
PREVIOUS_SCAN_ID=""
DRY_RUN_ONLY=0
NO_DIFF=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --target)            TARGET="$2"; shift 2 ;;
        --template)          TEMPLATE="$2"; shift 2 ;;
        --config)            CONFIG="$2"; shift 2 ;;
        --schedule)          SCHEDULE="$2"; shift 2 ;;
        --previous-scan-id)  PREVIOUS_SCAN_ID="$2"; shift 2 ;;
        --dry-run-only)      DRY_RUN_ONLY=1; shift ;;
        --no-diff)           NO_DIFF=1; shift ;;
        --lock-timeout)      LOCK_TIMEOUT="$2"; shift 2 ;;
        --help|-h)           usage ;;
        *)                   die 64 "unknown option: $1" ;;
    esac
done

[[ -n "$TARGET" ]] || die 64 "--target is required"
[[ -n "$SCHEDULE" ]] || die 64 "--schedule is required"

# -----------------------------------------------------------------------------
# Validate tools
# -----------------------------------------------------------------------------
command -v "$SH4Q_BIN" >/dev/null 2>&1 || die 2 "$SH4Q_BIN not found on PATH"

# -----------------------------------------------------------------------------
# Build output directory: <root>/<target>/<schedule>/<timestamp>/
# -----------------------------------------------------------------------------
TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"
RUN_DIR="$OUTPUT_ROOT/$TARGET/$SCHEDULE/$TIMESTAMP"
mkdir -p "$RUN_DIR"

DB_PATH="$RUN_DIR/sh4q.db"
LOCK_FILE="$RUN_DIR/.lock"

log "starting scheduled scan: target=$TARGET schedule=$SCHEDULE run_dir=$RUN_DIR"

# -----------------------------------------------------------------------------
# Exclusive lock so overlapping invocations cannot share a database path.
# flock releases automatically when this process exits (including crashes).
# -----------------------------------------------------------------------------
exec 9>"$LOCK_FILE"
if ! flock -w "$LOCK_TIMEOUT" 9; then
    die 70 "could not acquire lock on $LOCK_FILE; another scan for $SCHEDULE is running"
fi

# -----------------------------------------------------------------------------
# Pre-flight dry run: Gate 1 + disclosure table, no network.
# -----------------------------------------------------------------------------
DRY_ARGS=(scan "$TARGET" --dry-run --progress quiet)
[[ -n "$TEMPLATE" ]] && DRY_ARGS+=(--template "$TEMPLATE")
[[ -n "$CONFIG"  ]] && DRY_ARGS+=(--config "$CONFIG")

log "pre-flight dry run"
if ! "$SH4Q_BIN" "${DRY_ARGS[@]}"; then
    die 2 "dry run failed; aborting scheduled scan"
fi

# -----------------------------------------------------------------------------
# Real scan. Each run gets its own output directory via --config override.
# We merge the operator's config with an inline output.directory override.
# -----------------------------------------------------------------------------
# Sh4q accepts a single --config file and has no --output-directory flag, so
# each scheduled run needs its own config that forces output.directory into
# this run's isolated directory. The scheduler always owns output location;
# the operator's config contributes scope, rate limits, and timeouts.
#
# We build an overlay config: the operator's config with any top-level
# `output:` block stripped (so there are no duplicate keys), followed by our
# output.directory override, which wins because it comes last.

strip_output_block() {
    # Removes a top-level 'output:' mapping block and its indented children.
    awk '
        /^[[:space:]]*output:/ { skip=1; next }
        skip && /^[[:space:]]/ { next }
        skip { skip=0 }
        { print }
    '
}

OVERLAY_CONFIG="$RUN_DIR/scheduled-config.yaml"
{
    if [[ -n "${CONFIG:-}" ]]; then
        strip_output_block < "$CONFIG"
        echo ""
    fi
    echo "output:"
    echo "  directory: \"$RUN_DIR\""
} > "$OVERLAY_CONFIG"

EFFECTIVE_CONFIG="$OVERLAY_CONFIG"

SCAN_ARGS=(scan "$TARGET" --progress human --config "$EFFECTIVE_CONFIG")
[[ -n "$TEMPLATE" ]] && SCAN_ARGS+=(--template "$TEMPLATE")

log "running sh4q scan"
if ! "$SH4Q_BIN" "${SCAN_ARGS[@]}"; then
    code=$?
    log "scan failed with exit code $code"
    exit "$code"
fi

# -----------------------------------------------------------------------------
# Discover this run's scan ID from the database we just wrote.
# -----------------------------------------------------------------------------
SCAN_ID="$("$SH4Q_BIN" scans --database "$DB_PATH" --limit 1 --format json 2>/dev/null \
    | python3 -c 'import sys,json; print(json.load(sys.stdin)[0]["id"])' 2>/dev/null || true)"

if [[ -z "${SCAN_ID:-}" ]]; then
    log "WARNING: could not read scan ID from $DB_PATH; skipping diff"
    SCAN_ID=""
fi

# -----------------------------------------------------------------------------
# Diff against the previous run, if requested and available.
# -----------------------------------------------------------------------------
if [[ "$NO_DIFF" -eq 0 && -n "$SCAN_ID" && -n "$PREVIOUS_SCAN_ID" ]]; then
    log "diffing $PREVIOUS_SCAN_ID against $SCAN_ID"
    if ! "$SH4Q_BIN" diff --database "$DB_PATH" \
        --before "$PREVIOUS_SCAN_ID" --after "$SCAN_ID" --format text; then
        log "diff completed with changes or non-zero exit"
    fi
elif [[ -n "$SCAN_ID" ]]; then
    log "first run ($SCAN_ID); no previous scan to diff against"
fi

log "scheduled scan complete: target=$TARGET schedule=$SCHEDULE scan_id=${SCAN_ID:-<unknown>} run_dir=$RUN_DIR"
