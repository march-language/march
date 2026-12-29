# Scratch code of experiment S2: not for merging

Report: `specs/plans/audits/2026-12-29-tir-reuse-between-builds.md`.

- `lib/tir/reuse_probe.ml`: the probe; its header lists the modes (`REUSE_PROBE=time|digest|cost|chain|dump`).
- `edit.py`: the eight edits. `run.sh`: one compile. `dig.sh`, `dig1.sh`: digest builds, in parallel.
  `time2.sh`: the timed builds. `chain.sh`: key cost. Paths in them are those of the session that ran them.
- `reuse_report.py`: two builds compared, per loop. `reuse_table.py`: the table of the report.
- `reuse_store/`: size, read, write, hash and compare times of the stored results.
