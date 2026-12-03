import { afterEach, describe, expect, it, vi } from "vitest";

import { sampleMemory, startMemoryTelemetry } from "../src/memory-telemetry";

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
    expect(lines).toHaveLength(1);
    vi.advanceTimersByTime(3000);
    expect(lines).toHaveLength(4);
    expect(lines.every((l) => l.kind === "process.memory")).toBe(true);
  });

  it("is idempotent per process: a second start adds no second timer", () => {
    vi.useFakeTimers();
    const lines: Record<string, unknown>[] = [];
    stop = startMemoryTelemetry({ intervalMs: 1000, log: (f) => lines.push(f) });
    startMemoryTelemetry({ intervalMs: 1000, log: (f) => lines.push(f) });
    vi.advanceTimersByTime(2000);
    expect(lines).toHaveLength(3);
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
    expect(lines).toHaveLength(2);
    expect(lines[1]!.heapPeakMb).toBe(900);
    expect(lines[1]!.rssPeakMb).toBe(1800);
    vi.advanceTimersByTime(4000);
    expect(lines[2]!.heapPeakMb).toBe(120);
  });

  it("stops when asked", () => {
    vi.useFakeTimers();
    const lines: Record<string, unknown>[] = [];
    startMemoryTelemetry({ intervalMs: 1000, log: (f) => lines.push(f) })();
    vi.advanceTimersByTime(5000);
    expect(lines).toHaveLength(1);
  });
});
