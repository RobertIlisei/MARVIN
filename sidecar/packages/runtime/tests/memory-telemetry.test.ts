import { afterEach, describe, expect, it, vi } from "vitest";

import { EVENT_LOOP_STALL_MS, type EventLoopHistogram, sampleMemory, startMemoryTelemetry } from "../src/memory-telemetry";

const memoryLines = (lines: Record<string, unknown>[]) => lines.filter((l) => l.kind === "process.memory");

// 2026-12-03 heap OOM: the sidecar log carried no memory figure at all, so the
// growth that ended in "Reached heap limit" had no start time and no rate.

let stop: (() => void) | null = null;
afterEach(() => {
  stop?.();
  stop = null;
  vi.useRealTimers();
});

describe("memory telemetry", () => {
  it("samples the heap, its V8 ceiling and the external memory, in MB", () => {
    const s = sampleMemory();
    expect(s.kind).toBe("process.memory");
    expect(s.heapUsedMb).toBeGreaterThan(0);
    expect(s.heapLimitMb).toBeGreaterThanOrEqual(s.heapUsedMb);
    expect(s.heapShare).toBeGreaterThanOrEqual(0);
    expect(s.heapShare).toBeLessThanOrEqual(1);
    for (const k of ["rssMb", "heapTotalMb", "externalMb", "arrayBuffersMb", "uptimeMin"] as const) {
      expect(Number.isInteger(s[k])).toBe(true);
    }
  });

  it("logs once at start and once per interval", () => {
    vi.useFakeTimers();
    const lines: Record<string, unknown>[] = [];
    stop = startMemoryTelemetry({ intervalMs: 1000, log: (f) => lines.push(f) });
    expect(memoryLines(lines)).toHaveLength(1);
    vi.advanceTimersByTime(3000);
    expect(memoryLines(lines)).toHaveLength(4);
  });

  it("is idempotent per process: a second start adds no second timer", () => {
    vi.useFakeTimers();
    const lines: Record<string, unknown>[] = [];
    stop = startMemoryTelemetry({ intervalMs: 1000, log: (f) => lines.push(f) });
    startMemoryTelemetry({ intervalMs: 1000, log: (f) => lines.push(f) });
    vi.advanceTimersByTime(2000);
    expect(memoryLines(lines)).toHaveLength(3);
  });

  it("carries the peak between lines, not only the value at the line, and resets it", () => {
    vi.useFakeTimers();
    const MB = 1024 * 1024;
    const heaps = [100, 900, 200, 150, 120]; // a spike between two lines
    let i = 0;
    const lines: Record<string, unknown>[] = [];
    stop = startMemoryTelemetry({
      intervalMs: 4000,
      peakSampleMs: 1000,
      log: (f) => lines.push(f),
      readUsage: () => {
        const h = heaps[Math.min(i++, heaps.length - 1)]! * MB;
        return { heapUsed: h, rss: h * 2 };
      },
    });
    vi.advanceTimersByTime(4000);
    expect(memoryLines(lines)).toHaveLength(2);
    expect(memoryLines(lines)[1]!.heapPeakMb).toBe(900);
    expect(memoryLines(lines)[1]!.rssPeakMb).toBe(1800);
    vi.advanceTimersByTime(4000);
    expect(memoryLines(lines)[2]!.heapPeakMb).toBe(120);
  });

  it("stops when asked", () => {
    vi.useFakeTimers();
    const lines: Record<string, unknown>[] = [];
    startMemoryTelemetry({ intervalMs: 1000, log: (f) => lines.push(f) })();
    vi.advanceTimersByTime(5000);
    expect(memoryLines(lines)).toHaveLength(1);
  });

  // 2026-12-03 ~12:55 — a ~90 s stall with no trace in the log.
  it("logs the event-loop delay beside every memory line, in ms, and resets the histogram", () => {
    vi.useFakeTimers();
    let resets = 0;
    const hist: EventLoopHistogram = {
      percentile: (p) => (p === 99 ? 2_500e6 : 12e6),
      max: 90_000e6,
      mean: 15.04e6,
      reset: () => {
        resets += 1;
      },
      enable: () => {},
      disable: () => {},
    };
    const lines: Record<string, unknown>[] = [];
    stop = startMemoryTelemetry({ intervalMs: 1000, log: (f) => lines.push(f), eventLoop: hist });
    vi.advanceTimersByTime(1000);
    const loop = lines.filter((l) => l.kind === "process.eventloop");
    expect(loop).toHaveLength(2);
    expect(loop[0]).toEqual({ kind: "process.eventloop", p50Ms: 12, p99Ms: 2500, maxMs: 90000, meanMs: 15 });
    expect(lines.map((l) => l.kind)).toEqual(["process.memory", "process.eventloop", "process.memory", "process.eventloop"]);
    expect(resets).toBe(2);
  });

  it("logs a stall as soon as it ends: a peak-sampler gap past its period plus the threshold", () => {
    vi.useFakeTimers();
    let t = 0;
    const lines: Record<string, unknown>[] = [];
    stop = startMemoryTelemetry({ intervalMs: 600_000, peakSampleMs: 15_000, log: (f) => lines.push(f), now: () => t });
    const stalls = () => lines.filter((l) => l.kind === "process.eventloop.stall");
    t += 15_000;
    vi.advanceTimersByTime(15_000); // on time
    t += 15_000 + EVENT_LOOP_STALL_MS - 1;
    vi.advanceTimersByTime(15_000); // late, under the threshold
    expect(stalls()).toHaveLength(0);
    t += 15_000 + 90_000;
    vi.advanceTimersByTime(15_000); // the loop was blocked for 90 s
    expect(stalls()).toEqual([{ kind: "process.eventloop.stall", blockedMs: 90_000 }]);
  });
});
