# Profiling and benchmarking

```shell
zig build run -Doptimize=ReleaseFast -Dcounters -Dtimers -- -t 4 -f tests/arithmetic.in
```

## Statement profiles

- `-Dcounters` counts interactions, queue and heap operations, and worker assignments.
- `-Dtimers` measures worker states and `program_ns` for the entire VM run, including thread startup, shutdown and statement reports.
- `-Dprint-core-stats` shows interaction counts by raw core ID. Statement reports use zero-based VM slots.

With `-Dcounters` or `-Dtimers`, `elapsed_ns` measures the reduction of one top-level active pair statement.
Statement and program reports go to stderr. Set `BANCAI_QUIET_PROFILE=1` to keep measuring without printing them.
Multithreaded statement profiles do not support `--warmup`.

## Single-threaded analysis

- `-Dbenchmark` reports time and interaction count per active pair.
- `-Dprint-memory-usage` reports used, free and peak entries in each heap.
- Add `-Dheap=basic` to both flags above to see agent counts by type. Use `--profiling-window N` for snapshots every N interactions.
- `--export-csv-dir DIR` saves analysis results as CSV files per active pair.
