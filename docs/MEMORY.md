# Memory management

Bancai uses separate heaps for agents and names. Single-threaded runs use
local heaps. Parallel runs use work-stealing heaps by default or shared heaps.

## 1. Entries and blocks

An **entry** holds one value or, when free, a pointer to the next free entry.

A **block** is a linked list of free entries. Cores transfer whole blocks.

A **region** owns a contiguous array of entries. It supplies the entries
for one block at a time. As cores free entries, a cache can combine entries
from different regions into a single block.

The VM keeps both heaps and one **MemorySource** together at a stable
address. Each `GlobalPool` keeps a pointer to the source for later growth.
The VM destroys the source after both heaps have released their entry arrays.

`-m N` (`--initial-heap-entries N`) reserves space for `N` agents and
`N` names at startup. The two entry types can differ in size.

The VM passes `--max-heap-size` to the source as a shared byte limit.
For example, `64M`, `65536K` and `67108864` all set a limit of 64 MiB.

Without a limit, the source skips byte accounting. A limit of zero permits
only empty buffers. The budget counts the full entry arrays, including free
entries. Metadata, equation queues and allocator overhead are outside the
limit.

Fixed heaps (`BasicHeap` and `ObjPool`) allocate their entire capacity at
startup through a `std.mem.Allocator`. Single-threaded heaps use
`source.allocator()` and shared heaps use `source.threadSafeAllocator()`.
Work-stealing pools call `alloc`, `allocAtMost` and `free` on the source
directly. All three paths share the same byte budget.

## 2. Work-stealing heap

Each core has two caches per heap.

- **PrivateCache** holds free entries for the owning core. Only the active block
  can be partially full.
- **StealableCache** holds full blocks that other cores can steal.

All cores share one **GlobalPool** per heap.

### 2.1. Allocation

Arrows show memory transfers between two cores and their shared pool.
This example uses three entries per block.

```text
  +-----------------------------+             +-----------------------------+
  |            CORE 0           |             |            CORE 1           |
  |                             |             |                             |
  |          allocOne()         |             |          allocOne()         |
  |              ^              |             |              ^              |
  |              |  o           |             |              |  o           |
  |              |              |             |              |              |
  |  +-----------------------+  |             |  +-----------------------+  |
+--->|     PrivateCache      |  |             |  |     PrivateCache      |<---+
| |  |                       |  |             |  |                       |  | |
| |  |   active   [o o -]    |  |             |  |   active   [o - -]    |  | |
| |  |   reserve  [o o o]    |  |             |  |   reserve  [o o o]    |  | |
| |  +-----------------------+  |             |  +-----------------------+  | |
| |              ^              |             |              ^              | |
| |              |  [o o o]     |             |              |  [o o o]     | |
| |              |              |             |              |              | |
| |  +-----------------------+  |             |  +-----------------------+  | |
| |  |    StealableCache     |  |             |  |    StealableCache     |  | |
| |  |                       |  |             |  |                       |  | |
| |  |        [o o o]        |  |    steal    |  |        [o o o]        |  | |
| |  |        [o o o]        |<----------------->|        [o o o]        |  | |
| |  |        [o o o]        |  |   [o o o]   |  |        [- - -]        |  | |
| |  +-----------------------+  |             |  +-----------------------+  | |
| |                             |             |                             | |
| +-----------------------------+             +-----------------------------+ |
|                                                                             |
|          [o o o]          +---------------------+          [o o o]          |
+---------------------------|      GlobalPool     |---------------------------+
                            +---------------------+
                                       ^
                                       |  []Entry
                                       |
                            +---------------------+      []Entry
                            |     MemorySource    |----> Other heap's
                            +---------------------+      GlobalPool

    o             Free entry
    -             Unavailable entry
    [o o o]       Full block of free entries
    [- - -]       Empty block slot
```

`allocOne()` takes one entry from the private cache. When the cache is empty,
the core looks for a block in the following order.

1. Its own stealable cache.
2. Another core's stealable cache.
3. The global pool.

Stolen blocks go directly into the requesting core's private cache.
If the pool runs out of memory and stealing is enabled, the core checks
all peers before reporting failure.

### 2.2. Deallocation

`freeOne()` returns an entry to the calling core's private cache. When it
fills up, the oldest full block moves to the local stealable cache.

### 2.3. Global pool

For a nonzero initial capacity, the pool creates one region of exactly that
size with `alloc(Entry, count)`. Before workers start, the heap checks that
all private caches fit. It fills them with `reserveInitialBlock(count)`,
which takes entries only from the initial region and requires no lock.
A pool with zero initial capacity starts empty.

During execution, `allocBlock()` reserves entries from the last `Region`
in the list. Each reservation advances the region's offset. A short tail
becomes a partial block. If the pool is empty or the last region is full,
`grow()` requests up to the configured growth step with
`allocAtMost(Entry, count)`.

`--blocks-per-region N` limits each new region to `N × block_size` entries.
Without this option, the pool grows by up to `-m` entries without rounding
to a block boundary. The source uses the entry type to determine how many
whole entries fit in the remaining byte budget. A remainder too small for
an agent may still fit a name.

Each region keeps its original slice and frees it at heap destruction.
`freeOne()` makes space available for reuse within the same heap.

## 3. Synchronization

Only the owning core accesses its `PrivateCache`, so it needs no lock.
Each `StealableCache` has its own mutex. The owner uses `pushBlock()` and
`popBlock()`. Peers use `tryStealBlock()` to skip a busy cache or
`stealBlock()` to wait for the lock. The `GlobalPool` has a separate mutex.

While workers run, each pool can hand out blocks from its existing region
using only its own mutex. During growth, `allocAtMost` holds the source
mutex while choosing the entry count, allocating the buffer and charging
the budget. This keeps both pools within the same limit.

`threadSafeAllocator()` holds the same source mutex during allocation and
free. The plain `allocator()` and direct `alloc` and `free` calls skip
locking and require exclusive access to the source.
