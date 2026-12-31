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

| Option | Default | Description |
|---|---|---|
| `-t N`, `--threads N` | `1` | Number of threads, from 1 to 64 |
| `-m N`, `--initial-heap-entries N` | `2048` | Reserve N agents and N names. |
| `--max-heap-size SIZE` | Unlimited | Combined byte limit for all entry arrays |
| `--blocks-per-region N` | `-m` entries | Maximum blocks per new region in heaps that grow |

`--max-heap-size` takes a whole number of bytes, optionally followed by
`K` (1024 bytes) or `M` (1,048,576 bytes). For example, `64M` and `65536K`
set the same limit. Entry and block counts take plain integers.

`growing` uses blocks of 64 entries. For `work_stealing`, `-Dblock_size`
sets the number of entries per full block.
Without `--blocks-per-region`, the growth step defaults to `-m` entries without
rounding to a whole number of blocks.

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
| `work_stealing` (default) | Each agent class and the name heap have a shared `GlobalPool` and two caches per worker. |
| `shared` | All workers share one heap per agent class and one name heap. |

`-Dheap` selects the storage for single-threaded runs and for `shared`.
In `shared` mode, each heap has its own lock. Parallel runs with
`work_stealing` ignore `-Dheap`.

| Build option | Shared heap | Allocation |
|---|---|---|
| `-Dheap=objpool` (default) | `LockedHeap` + `ObjPool` | Take the first entry from a free list. |
| `-Dheap=basic` | `LockedHeap` + `BasicHeap` | Scan for a free entry. |
| `-Dheap=growing` | `LockedHeap` + `GrowingHeap` | Grow on demand without stealing. |

The following options apply only to work-stealing heaps.

| Option | Default | Description |
|---|---|---|
| `-Dblock_size=N` | `64` | Entries per full block (minimum 1) |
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

In work-stealing mode, the name heap and each [agent class](MEMORY.md)
prefill private caches when their reserve covers every worker. With the
default cache size of 191 entries and four workers, names start in the
global pool for `-m 763` and in private caches for `-m 764`.

`--blocks-per-region` must be positive when set. The product of the block count
and `block_size` must fit in `usize`. Starting with `-m 0` requires an explicit
`--blocks-per-region` for `growing` and `work_stealing`.

`--max-heap-size` applies in all modes and must cover all initial
entry arrays. Entry sizes depend on the heap implementation and build settings.
The limit includes free entries, and excludes metadata and equation queues.
If the remaining budget cannot cover the full growth step, the heap can
still grow by a smaller number of entries.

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

Reserve 4096 agents and 4096 names and grow by up to 128 blocks at a time
(8192 entries at the default block size).

```sh
zig build run -- -t 8 --initial-heap-entries 4096 --blocks-per-region 128 \
    -f tests/sorting.in
```

Grow by up to 16 blocks at a time with a shared limit of 64 MiB.

```sh
zig build run -- -t 4 --blocks-per-region 16 --max-heap-size 64M \
    -f tests/sorting.in
```

## SEE ALSO

[Memory management](MEMORY.md) · [Profiling and benchmarking](BENCHMARKING.md)
