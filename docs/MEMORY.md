# Memory management

Bancai uses separate heaps for agents and names. Single-threaded runs use
local heaps. Parallel runs use work-stealing heaps by default or shared heaps.

## 1. Entries and blocks

An **entry** holds one value or, when free, a pointer to the next free entry.

A **block** is a linked list of free entries. Cores transfer whole blocks.

A **region** is a contiguous range of entries.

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
                                       |  region
                                       |
                            +---------------------+
                            |     MemorySource    |
                            +---------------------+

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

The pool distributes one block at a time. The last block in a region may
be partial. Once the region is exhausted, the pool requests another from
`MemorySource`. Regions remain allocated until heap destruction.

## 3. Synchronization

Only the owning core accesses its `PrivateCache`, so it needs no lock.
Each `StealableCache` has its own mutex. The owner uses `pushBlock()` and
`popBlock()`. Peers use `tryStealBlock()` to skip a busy cache or
`stealBlock()` to wait for the lock. The `GlobalPool` has a separate mutex.
