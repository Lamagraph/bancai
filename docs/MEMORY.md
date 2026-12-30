# Memory management

An agent's **arity** is the number of auxiliary ports it uses. Its
**port capacity** is the number of ports its heap entry can hold.
For example, a `Tuple3` in an entry with room for four ports uses three.

The compiler derives the heap capacities from `-Dagent_classes` and
`-Dmax_ports` by dividing the port range evenly and rounding up.
The defaults of five classes and ten ports give 2, 4, 6, 8 and 10.
Three classes with ten ports give 4, 7 and 10. Allocation starts with
the smallest capacity that fits the agent's arity.

`-Dmax_ports` ranges from 10 (required by `Tuple10`) to 255.
`-Dagent_classes` ranges from 1 to 15 and cannot exceed `-Dmax_ports`.
With multiple classes, the agent header records the actual port capacity
so the entry returns to the heap that supplied it. With one class every
entry holds `max_ports` ports and the capacity takes no space in the header.

## 1. Entries and blocks

An **entry** holds one value or, when free, a pointer to the next free entry.

A **block** is a linked list of free entries. Cores transfer whole blocks.

A **region** owns a contiguous array of entries. It supplies the entries
for one block at a time. As cores free entries, a cache can combine entries
from different regions into a single block.

The VM keeps all heaps and one **MemorySource** together at a stable
address. Each `GlobalPool` keeps a pointer to the source for later growth.
The VM destroys the source after all heaps have released their entry arrays.

`-m N` (`--initial-heap-entries N`) reserves `N` agents and `N` names.
`N` defaults to 2048 for every heap type and thread count.

`BasicHeap` and `ObjPool` split the agent reserve evenly among the
classes, giving any extra entries to the largest classes first. If a
class is full, an agent can use a free entry in a larger class.

`GrowingHeap` and `WorkStealingHeap` divide `N` entries among the first
`-Dinitial_agent_classes` classes (default 3, capped by `-Dagent_classes`).
Integer weights approximate the inverse of each class's port capacity.
Each share rounds down, and the smallest class gets all remaining entries.
With the defaults, `-m 1000` reserves 547, 272, 181, 0 and 0 entries.

All classes can grow within the shared budget. Each agent can use only
its own class. When that class cannot grow or reuse an entry, allocation
fails with `OutOfMemory` even if other classes have free entries.

The VM passes `--max-heap-size` to the source as a shared byte limit.
For example, `64M`, `65536K` and `67108864` all set a limit of 64 MiB.

Without a limit, the source skips byte accounting. A limit of zero permits
only empty buffers. The budget counts the full entry arrays, including free
entries. Metadata, equation queues and allocator overhead are outside the
limit.

`BasicHeap` and `ObjPool` allocate their entire capacity at startup through
`source.allocator()` or `source.threadSafeAllocator()` in shared mode.
Growing heaps allocate and free regions directly through the same source.
All heaps share the same byte budget.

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
all peers in the same class before reporting failure.

### 2.2. Deallocation

`freeOne()` returns an entry to the calling core's private cache. When it
fills up, the oldest full block moves to the local stealable cache.

### 2.3. Global pool

For a nonzero initial capacity, the pool creates one region of exactly that
size with `alloc(Entry, count)`. The name heap and each agent class prefill
private caches only when their own reserve covers every worker. Smaller
reserves stay in the global pool. A heap with no reserve allocates its first
region on demand.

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
Growing an agent class can leave too little budget for names or other classes.

## 3. Synchronization

With `-Dheap=growing`, the single-threaded VM uses `allocAtMostUnlocked`
and takes no pool or source lock. In shared mode, `LockedHeap` serializes
access to each pool. Growth still takes the source lock because other
heaps can grow concurrently.

In work-stealing mode, only the owning core accesses its `PrivateCache`.
Each `StealableCache` has its own mutex. The owner uses `pushBlock()` and
`popBlock()`. Peers use `tryStealBlock()` to skip a busy cache or
`stealBlock()` to wait for the lock. The `GlobalPool` has a separate mutex.

While workers run, each pool can hand out blocks from its existing region
using only its own mutex. During growth, `allocAtMost` holds the source
mutex while choosing the entry count, allocating the buffer and charging
the budget. This keeps all pools within the same limit.

`threadSafeAllocator()` holds the same source mutex during allocation and
free. The plain `allocator()` and direct `alloc` and `free` calls skip
locking and require exclusive access to the source.
