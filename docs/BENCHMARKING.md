# Profiling and benchmarking

```shell
zig build run -Doptimize=ReleaseFast -Dcounters -Dtimers -- -t 4 -f tests/arithmetic.in
```

## Statement profiles

- `-Dcounters` counts interactions, queue and heap operations, and worker assignments.
- `-Dtimers` measures worker states and the entire VM run, including thread startup, shutdown and statement reports.
- `-Dprint-core-stats` shows interaction counts by raw core ID. Statement reports use zero-based VM slots.

With either profiling flag, each top-level active pair gets a summary.
`Elapsed` measures the reduction in microseconds (`us`), with three decimal places.
The final `Program` summary adds up these durations. With `-Dtimers`, it also
shows the full run as `Program time`.

With `-Dcounters`, the report includes three tables.

- `Workers` shows the interaction count and each slot's share of the work (`Work`).
- `Fetcher` shows queue operations. `Balance` is pushes minus successful pops.
- `Heap` shows allocations and frees for agents and names.

In parallel runs, `-Dtimers` shows time in each state in nanoseconds in the
`Workers` table, even when counters are disabled. `Average busy` is the average
number of busy workers during reduction. With one thread and only `-Dtimers`,
the report contains just the summaries.

The report omits unavailable columns and ratios with zero denominators.
Statement and program reports go to stderr. Set `BANCAI_QUIET_PROFILE=1` to keep measuring without printing them.
Multithreaded statement profiles do not support `--warmup`.

## Single-threaded analysis

- `-Dbenchmark` reports time and interaction count per active pair.
- `-Dprint-memory-usage` reports used, free and peak entries in each heap.
- Add `-Dheap=basic` to both flags above to see agent counts by type. Use `--profiling-window N` for snapshots every N interactions.
- `--export-csv-dir DIR` saves analysis results as CSV files per active pair.
