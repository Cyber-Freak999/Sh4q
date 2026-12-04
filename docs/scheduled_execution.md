# Scheduled Execution

Sh4q is a local, single-user CLI. It does not ship a daemon, a worker queue, or
a built-in cron daemon. Scheduled scans are therefore driven by the operator's
own scheduler — `cron`, `systemd` timers, or whatever the host already runs —
with Sh4q invoked once per schedule using a [scan template](operator_reference.md#scan-templates)
and an explicit output directory.

This document covers the recommended pattern, the wrapper script in
`tools/scheduled_scan.sh`, and the open questions Sh4q deliberately does not
answer yet.

## Why templates and `--dry-run` matter here

A scheduled job should be deterministic. A template owns stage selection, so a
scheduled command is simply:

```bash
sh4q scan your-authorised-target.example \
    --template config/weekly-passive.yaml \
    --config config/your-scope.yaml
```

Before wiring anything into a scheduler, validate it with `--dry-run`. This
performs Gate 1, prints the resolved scope, the stage disclosure table, the
worst-case request budget, and the planned third-party disclosures — then exits
without a single network request:

```bash
sh4q scan your-authorised-target.example \
    --template config/weekly-passive.yaml \
    --config config/your-scope.yaml \
    --dry-run
```

Only add it to the scheduler once the dry run shows the scope, stages, and
disclosures you expect.

## Recommended pattern

Every scheduled run should:

1. Use a **per-run output directory** so scans never clobber each other's
   database or evidence.
2. Acquire an **exclusive lock** so a long-running scan cannot collide with the
   next scheduled invocation.
3. Run `--dry-run` as pre-flight, then the real scan.
4. On success, compare against the previous run with `sh4q diff` and report only
   if something changed.
5. On failure, surface the exit code and logs.

The `tools/scheduled_scan.sh` wrapper implements this pattern:

```bash
# Weekly passive inventory, every Monday at 06:00.
0 6 * * 1 sh4q-scheduled-scan \
    --target acme-bank.example \
    --template config/weekly-passive.yaml \
    --config config/acme-scope.yaml \
    --schedule weekly-passive \
    --previous-scan-id PREVIOUS_SCAN_ID \
    >> /var/log/sh4q/weekly-passive.log 2>&1
```

The wrapper writes each run into `sh4q-output/<target>/<schedule>/<timestamp>/`,
so the database, HTML report, and adapter working directories for every run
remain isolated. See the script itself for the exact layout.

## Examples

### Cron (Linux)

Install into the operator's crontab or `/etc/cron.d/`:

```cron
# /etc/cron.d/sh4q-acme
# Run a passive inventory every six hours.
0 */6 * * * acme-op /usr/local/bin/sh4q-scheduled-scan \
    --target acme-bank.example \
    --template config/weekly-passive.yaml \
    --config config/acme-scope.yaml \
    --schedule acme-passive \
    --previous-scan-id "$(sh4q scans --target acme-bank.example --format json | jq -r '.[0].id // empty')" \
    >> /var/log/sh4q/acme-passive.log 2>&1
```

Capturing stdout/stderr to a dated log file is important: Sh4q prints JSONL
progress with `--progress jsonl`, stage attempts, retries, timeouts, and the
final summary, all of which are useful for post-run review.

### systemd timer

For hosts that use systemd, pair a service unit with a timer:

`/etc/systemd/system/sh4q-acme.service`:
```ini
[Unit]
Description=Sh4q scheduled scan for acme-bank.example

[Service]
Type=oneshot
User=acme-op
WorkingDirectory=/opt/sh4q
ExecStart=/usr/local/bin/sh4q-scheduled-scan \
    --target acme-bank.example \
    --template config/weekly-passive.yaml \
    --config config/acme-scope.yaml \
    --schedule acme-passive
```

`/etc/systemd/system/sh4q-acme.timer`:
```ini
[Unit]
Description=Run Sh4q acme scan every six hours

[Timer]
OnCalendar=*/6:00:00
Persistent=true

[Install]
WantedBy=timers.target
```

Then:

```bash
sudo systemctl enable --now sh4q-acme.timer
```

The `Persistent=true` flag ensures a missed run (host was off) fires on boot.

## Output layout

With `--schedule acme-passive` and target `acme-bank.example`, the wrapper
writes:

```
sh4q-output/
  acme-bank.example/
    acme-passive/
      20261204T060000Z/
        sh4q.db            # this run's SQLite database
        report.html        # exported HTML report
        httpx-home/        # adapter working directories (isolated)
        katana-home/
      20261204T120000Z/
        sh4q.db
        ...
```

Each run is self-contained. To inspect a past run:

```bash
sh4q show --scan <scan-id> --database sh4q-output/acme-bank.example/acme-passive/20261204T060000Z/sh4q.db
sh4q results --scan <scan-id> --type url --database .../sh4q.db
```

## What Sh4q does not do (yet)

The roadmap keeps scheduled execution deliberately light. Sh4q does not
currently:

- **Start scans on a schedule.** The operator's cron/systemd does that.
- **Prevent concurrent writers globally.** A `flock` guard protects one
  database path; two different databases on the same machine can still run at
  once. This is acceptable for a single-operator machine but would need
  revisiting for shared hosts.
- **Retain or prune old runs.** Evidence is append-only by design. Disk growth
  from scheduled scans is the operator's responsibility (rotate
  `sh4q-output/` directories, back up, prune as you would logs).
- **Send notifications.** Exit codes and JSONL progress are the signal.
  Wrap the command with your own mail/webhook hook if you need alerting.

## Open questions

These are tracked as design decisions for a future version:

1. **Overlap protection.** `flock` per database is the current guard. A
   database-level `scheduled_locks` row (schema migration) would allow
   cross-database awareness and stale-run cleanup, but adds migration surface.
2. **Schedule identity.** A `schedule_name` column on `scan_runs` (schema v6)
   would let `sh4q show` surface which scheduled job produced a run. Not yet
   implemented; manual runs would store `NULL`.
3. **Retention.** No built-in pruning. A future option could mark old scan runs
   as `ARCHIVED` rather than deleting evidence.
4. **Notifications.** No built-in webhook or email. The wrapper script pattern
   keeps this out of Sh4q entirely.

These are intentionally out of scope for v1. Sh4q remains a local, operator-
controlled tool; scheduled execution is a wrapper around it, not a feature
inside it.