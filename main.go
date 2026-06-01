// Command balloon is a tiny stress program used to observe how
// github.com/KimMachineGun/automemlimit interacts with a container memory
// limit (cgroup).
//
// The blank import below makes automemlimit read the cgroup memory limit at
// startup and set GOMEMLIMIT to a fraction of it (90% by default). GOMEMLIMIT
// is a *soft* limit: as total Go runtime memory approaches it, the GC runs more
// and more aggressively (burning CPU) to keep memory under the limit instead of
// letting the heap grow to its usual ~2x-live-set trigger point.
//
// The workload below:
//  1. Allocates a large, genuinely-live set and touches every page so it is
//     resident (counts against the cgroup). With GOGC=100 the default GC won't
//     run until the heap reaches ~2x this live set -- which is *past* the
//     container limit, so the kernel OOM-kills the process first.
//  2. Continuously churns short-lived garbage. This garbage is fully reclaimable
//     by the GC, but it piles up between GC cycles ("not immediately" freed).
//
// Expected outcome:
//   - AUTOMEMLIMIT=off  -> GOMEMLIMIT stays unlimited; garbage piles past the
//     cgroup limit before the GC fires -> OOM kill (exit 137).
//   - AUTOMEMLIMIT=0.9  -> GOMEMLIMIT ~= 90% of the limit; the GC fires earlier
//     and more often (watch gcCPU climb) -> the process stays under the limit
//     and survives.
package main

import (
	"fmt"
	"math"
	"os"
	"runtime"
	"runtime/debug"
	"strconv"
	"time"

	// Side-effect import: sets GOMEMLIMIT from the cgroup limit on init.
	_ "github.com/KimMachineGun/automemlimit"
)

const MiB = 1 << 20

func main() {
	liveMB := envInt("LIVE_MB", 1200)          // persistent, genuinely-live heap (MiB)
	chunkMB := envInt("CHUNK_MB", 4)           // size of each churn allocation (MiB)
	rateMBs := envInt("RATE_MB_PER_SEC", 100)  // target garbage allocation rate (MiB/s)
	runSeconds := envInt("RUN_SECONDS", 60)    // run time before a clean exit (s)

	// debug.SetMemoryLimit(-1) reads the current limit without changing it, so
	// we can see what automemlimit decided on (or that it stayed unlimited).
	limit := debug.SetMemoryLimit(-1)
	fmt.Printf("startup:  GOMEMLIMIT=%s  GOGC=%s  AUTOMEMLIMIT=%q\n",
		humanLimit(limit), envOr("GOGC", "100 (default)"), os.Getenv("AUTOMEMLIMIT"))
	fmt.Printf("config:   LIVE_MB=%d  CHUNK_MB=%d  RATE_MB_PER_SEC=%d  RUN_SECONDS=%d\n",
		liveMB, chunkMB, rateMBs, runSeconds)

	// 1) Allocate the persistent live set and touch every page so it is actually
	//    resident in RAM (otherwise the pages are reserved but not committed and
	//    wouldn't count against the cgroup).
	live := make([][]byte, 0, liveMB)
	for i := 0; i < liveMB; i++ {
		b := make([]byte, MiB)
		for j := 0; j < len(b); j += 4096 {
			b[j] = 1
		}
		live = append(live, b)
	}
	fmt.Printf("allocated live set: %d MiB (held for the whole run)\n", liveMB)

	go printStats()

	// 2) Churn garbage: allocate a chunk, touch it, keep only the newest one.
	//    Everything older becomes unreachable and waits for the GC.
	chunkBytes := chunkMB * MiB
	perChunk := time.Duration(0)
	if rateMBs > 0 {
		perChunk = time.Duration(float64(time.Second) * float64(chunkMB) / float64(rateMBs))
	}
	deadline := time.Now().Add(time.Duration(runSeconds) * time.Second)

	var sink []byte
	for time.Now().Before(deadline) {
		b := make([]byte, chunkBytes)
		for j := 0; j < len(b); j += 4096 {
			b[j] = 1
		}
		sink = b // only the most recent chunk stays reachable
		if perChunk > 0 {
			time.Sleep(perChunk)
		}
	}
	runtime.KeepAlive(sink)
	runtime.KeepAlive(live)

	var m runtime.MemStats
	runtime.ReadMemStats(&m)
	fmt.Printf("SURVIVED %d seconds without OOM (numGC=%d, gcCPU=%.2f%%)\n",
		runSeconds, m.NumGC, m.GCCPUFraction*100)
}

func printStats() {
	var m runtime.MemStats
	start := time.Now()
	t := time.NewTicker(500 * time.Millisecond)
	defer t.Stop()
	for range t.C {
		runtime.ReadMemStats(&m)
		fmt.Printf("[%5.1fs] heapAlloc=%4dMiB heapSys=%4dMiB nextGC=%4dMiB numGC=%-4d gcCPU=%5.2f%%\n",
			time.Since(start).Seconds(),
			m.HeapAlloc/MiB, m.HeapSys/MiB, m.NextGC/MiB, m.NumGC, m.GCCPUFraction*100)
	}
}

func humanLimit(n int64) string {
	if n == math.MaxInt64 {
		return "off (unlimited)"
	}
	return fmt.Sprintf("%d MiB", n/MiB)
}

func envInt(key string, def int) int {
	if v := os.Getenv(key); v != "" {
		if n, err := strconv.Atoi(v); err == nil {
			return n
		}
	}
	return def
}

func envOr(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}
