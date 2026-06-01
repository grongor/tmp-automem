# automemlimit test

A tiny experiment to see what [`github.com/KimMachineGun/automemlimit`](https://github.com/KimMachineGun/automemlimit)
actually does under a container memory limit.

`automemlimit` reads the cgroup memory limit at startup and sets Go's
`GOMEMLIMIT` to a fraction of it (90% by default). `GOMEMLIMIT` is a **soft**
limit: as total runtime memory approaches it, the garbage collector runs more
and more aggressively (spending CPU) to stay under it, instead of waiting for
its normal trigger point.

## The workload (`main.go`)

1. Allocates a large **live set** and touches every page so it's actually
   resident. With the default `GOGC=100`, the GC won't fire until the heap grows
   to ~2× this live set — which is *past* the container limit. So the kernel
   OOM-kills the process before the GC ever runs.
2. Continuously churns short-lived **garbage**. It's fully reclaimable, but it
   piles up between GC cycles (it isn't freed "immediately").

This is exactly the situation `automemlimit` is meant to rescue: lots of
collectable garbage that the default GC pacing lets overshoot the limit.

## Run it

```bash
./run.sh                # 2g limit, library ON  -> should SURVIVE (exit 0)
./run.sh 2g off         # 2g limit, library OFF -> should OOM     (exit 137)
./run.sh none on        # NO cgroup limit       -> system fallback engages (see below)
./compare.sh            # runs OFF then ON back-to-back at 2g
./compare.sh 1g         # same comparison at a 1g limit
```

`run.sh [MEM_LIMIT] [MODE]`:

| arg         | default | meaning                                                                 |
|-------------|---------|-------------------------------------------------------------------------|
| `MEM_LIMIT` | `2g`    | docker `--memory` (`--memory-swap` pinned to it, no swap); `none` = no limit |
| `MODE`      | `on`    | `on`=`AUTOMEMLIMIT=0.9`, `off`=disabled, or a ratio like `0.75`          |

Knobs (environment overrides):

| env                       | default            | meaning                                            |
|---------------------------|--------------------|----------------------------------------------------|
| `AUTOMEMLIMIT_EXPERIMENT` | `system`           | `system` = system-memory fallback on; empty = off  |
| `LIVE_MB`                 | 60% of `MEM_LIMIT` | persistent live heap (MiB)                         |
| `CHUNK_MB`                | `4`                | size of each garbage allocation (MiB)              |
| `RATE_MB_PER_SEC`         | `100`              | garbage allocation rate                            |
| `RUN_SECONDS`             | `30`               | run time before a clean exit                       |

## What to look for

- **`AUTOMEMLIMIT=off`**: `startup: GOMEMLIMIT=off (unlimited)`. `heapAlloc`
  climbs steadily until the container is OOM-killed → `exit 137`.
- **`AUTOMEMLIMIT=0.9`**: `startup: GOMEMLIMIT=~1843 MiB` (90% of 2g), and the
  library logs `GOMEMLIMIT is updated`. `heapAlloc` now sawtooths instead of
  climbing — it rises toward `nextGC` (~1781 MiB), the GC fires, it drops, and
  repeats. It stays bounded below the container limit and the process prints
  `SURVIVED … without OOM` → `exit 0`.
  - The "GC works harder" signal is mainly **`numGC`** (collection *frequency*):
    in the baseline it never fires; here it climbs continuously. With the default
    100 MiB/s churn the GC runs every few seconds; bump `RATE_MB_PER_SEC` (e.g.
    `RATE_MB_PER_SEC=4000`) and it fires several times a second.
  - `gcCPU%` stays low for *this* workload because the garbage is trivially
    cheap to collect (zeroed byte slices, no pointers). A real app with complex
    live object graphs would show a much larger CPU cost from the extra cycles —
    that CPU-for-survival trade is the whole point of `GOMEMLIMIT`.

The library logs the limit it picked to stderr on its own (e.g.
`GOMEMLIMIT is updated GOMEMLIMIT=1932735283 previous=...`). This works because
the blank import calls `memlimit.SetGoMemLimitWithOpts(memlimit.WithLogger(slog.Default()))`.
(The old `AUTOMEMLIMIT_DEBUG=true` env var is deprecated and would only add a
warning, so it is intentionally not set.)

> Note: if you set `LIVE_MB` very close to the limit, even the library can't
> help — there's no room for the GC to free anything, so it will thrash on CPU
> and eventually OOM anyway. That's `GOMEMLIMIT`'s documented "death spiral" and
> is itself worth observing.

## Experimental system-memory fallback

`run.sh` sets `AUTOMEMLIMIT_EXPERIMENT=system` by default. This is **orthogonal**
to the blank `import _ ".../automemlimit"` — the import is just how the library
is activated; the env var is read by that same code path and changes the
*provider chain* to:

```go
ApplyFallback(FromCgroup, FromSystem)   // try cgroup limit first, else host memory
```

So when there is **no** cgroup memory limit, it falls back to a fraction of total
**host** memory instead of giving up. Observed here:

| run                                         | what the library logs                                  | resulting `GOMEMLIMIT` |
|---------------------------------------------|--------------------------------------------------------|------------------------|
| `./run.sh 2g on`                            | `system experiment is enabled` + `GOMEMLIMIT is updated` | `1843 MiB` (cgroup wins; fallback configured but unused) |
| `./run.sh none on`                          | `system experiment is enabled` + `GOMEMLIMIT is updated` | `~0.9 × host RAM` (fallback **engaged**) |
| `AUTOMEMLIMIT_EXPERIMENT= ./run.sh none on` | `memory is not limited, skipping`                      | `off` (no fallback → nothing set) |

The middle row is the point of the feature: useful for processes that run on a
bare VM/host without a cgroup limit. In the normal container test (`2g`) the
cgroup provider succeeds, so the fallback is never exercised — it's just
insurance and does not change the OOM-vs-survive result above.
