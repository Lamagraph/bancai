# Parallel execution

## SYNOPSIS

```text
zig build [build-options]
./zig-out/bin/bancai -t <threads> -f <file> [runtime-options]
```

## DESCRIPTION

Bancai runs in parallel when `-t` is greater than one. Equation scheduling
and memory management are independent build options. Both default to work
stealing.

With `zig build run`, place build options before `--` and runtime options
after it.

## RUNTIME OPTIONS

Heap sizes count entries per heap. Agents and names have separate heaps.

| Option | Default | Description |
|---|---|---|
| `-t N`, `--threads N` | `1` | Number of threads, from 1 to 64 |
| `-m N`, `--heap-size N` | `2048` growing, `1024` fixed | Initial capacity of a growing heap or total capacity of a fixed heap |
| `--region-size N` | Value of `-m` | Entries per new region |
| `--max-heap-size N` | Unlimited | Maximum entries per heap |

Only work-stealing heaps use `--region-size` and `--max-heap-size`.

## BUILD OPTIONS

### Equation scheduling

`-Dfetcher=<mode>` selects how workers access equation queues.

| Mode | Queue layout |
|---|---|
| `work_stealing` (default) | Each worker has its own queues and can steal equations from peers. |
| `shared` | All workers share one `ThreeDeque` wrapped by `Locked` (`SharedThreeDeque`). |

`-Dmax-empty-scans=N` sets the number of consecutive empty scans before a
worker requests to go idle. The default is `3`. The minimum is `1`.

### Peer selection

`-Dselection=<strategy>` controls the order in which workers look for
equations and free memory blocks on other workers.

| Strategy | Search order |
|---|---|
| `random_start` (default) | Scan cyclically from a random peer. |
| `round_robin` | Visit peers in cyclic order across searches. |
| `random_permutation` | Shuffle the peers for each search. |

### Memory management

`-Dmulti_heap=<mode>` selects the heap implementation for parallel runs.

| Mode | Heap layout |
|---|---|
| `work_stealing` (default) | Each worker has a `PrivateCache` and a `StealableCache` backed by a shared `GlobalPool`. |
| `shared` | All workers share one fixed-size heap per value type. |

In `shared` mode, `SharedHeap` uses `LockedHeap` to serialize allocations
and frees. Each heap has its own mutex. `-Dheap` selects the underlying
storage.

| Build option | Shared heap | Allocation |
|---|---|---|
| `-Dheap=objpool` (default) | `LockedHeap` + `ObjPool` | Take the first entry from a free list. |
| `-Dheap=basic` | `LockedHeap` + `BasicHeap` | Scan for a free entry. |

Single-threaded runs use the same `-Dheap` setting without `LockedHeap`.

The following options apply only to work-stealing heaps.

| Option | Default | Description |
|---|---|---|
| `-Dblock_size=N` | `8` | Entries per full block (minimum 1) |
| `-Dprivate_capacity=N` | `2` | Full blocks per private cache |
| `-Dstealable_capacity=N` | `16` | Block slots exposed to peers per stealable cache |
| `-Dsteal_attempts=N` | Half the threads, rounded down | Peers checked before requesting a block from the global pool |

`-Dstealable_capacity=0` disables memory stealing. `-Dsteal_attempts=0`
skips only the initial search. With stealing enabled, workers still check
all peers if the global pool runs out of memory.

### Diagnostics

`-Dprint-core-stats` prints the interaction count and percentage for each
core. Profiling with `-Dbenchmark` or `-Dprint-memory-usage` requires `-t 1`.

## LIMITS

Each work-stealing heap must hold all private caches at startup.

```text
min_heap_size = threads * (block_size * (private_capacity + 1) - 1)
```

The defaults reserve 23 entries per worker in each heap. With four workers,
`-m` must be at least 92. The region size must be positive. If set,
`--max-heap-size` must be at least `-m`.

## EXAMPLES

Run with four threads and print per-core statistics.

```sh
zig build run -Dprint-core-stats -- -t 4 -f tests/sorting.in
```

Share equation queues and keep work-stealing heaps.

```sh
zig build run -Dfetcher=shared -- -t 4 -f tests/sorting.in
```

Use shared heaps backed by `ObjPool` and keep worker-local queues.

```sh
zig build run -Dmulti_heap=shared -Dheap=objpool -- -t 4 -f tests/sorting.in
```

Grow each heap in steps of 1024 entries up to 65536 entries.

```sh
zig build run -- -t 8 -m 4096 --region-size 1024 --max-heap-size 65536 \
    -f tests/sorting.in
```

## SEE ALSO

[Memory management](MEMORY.md) · [Profiling and benchmarking](BENCHMARKING.md)
