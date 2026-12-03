/**
 * A `process.memory` telemetry line every 10 minutes.
 *
 * The bundled sidecar died on 2026-12-03 04:50 with "Reached heap limit" after
 * the heap had sat at V8's ~4 GB ceiling (Mark-Compact 4036 -> 4030 MB: retained,
 * not garbage). Nothing in the log said when the growth started or how fast it
 * ran: the only number on record was an outside RSS sample. This line makes the
 * next growth visible in `sidecar.log` itself, minute-precise to the interval,
 * with the heap split from the external (Buffer / ArrayBuffer) memory so a
 * retained-object leak and a buffer pile-up read differently.
 *
 * Pinned on `globalThis`: Next.js can load this module twice (instrumentation
 * and a route chunk), and two timers would print every line twice.
 */

import { getHeapStatistics } from "node:v8";

import { logTelemetry } from "./telemetry";

export const MEMORY_TELEMETRY_INTERVAL_MS = 10 * 60_000;

const MB = 1024 * 1024;
const mb = (n: number) => Math.round(n / MB);

export interface MemorySample {
  kind: "process.memory";
  rssMb: number;
  heapUsedMb: number;
  heapTotalMb: number;
  externalMb: number;
  arrayBuffersMb: number;
  /** V8's old-space ceiling (`--max-old-space-size`), the line OOM dies at. */
  heapLimitMb: number;
  /** heapUsed / heapLimit, 0..1, two decimals. */
  heapShare: number;
  uptimeMin: number;
}

export function sampleMemory(): MemorySample {
  const m = process.memoryUsage();
  const limit = getHeapStatistics().heap_size_limit;
  return {
    kind: "process.memory",
    rssMb: mb(m.rss),
    heapUsedMb: mb(m.heapUsed),
    heapTotalMb: mb(m.heapTotal),
    externalMb: mb(m.external),
    arrayBuffersMb: mb(m.arrayBuffers),
    heapLimitMb: mb(limit),
    heapShare: limit > 0 ? Math.round((m.heapUsed / limit) * 100) / 100 : 0,
    uptimeMin: Math.round(process.uptime() / 60),
  };
}

/**
 * Peaks between lines. Measured on the live sidecar right after the 04:50
 * restart: RSS swung 0.2 -> 1.4 GB -> 0.4 GB from one minute to the next, so a
 * 10-minute snapshot alone would alias the spikes that can stack into an OOM.
 */
export const MEMORY_PEAK_SAMPLE_MS = 15_000;

const KEY = "__marvinMemoryTelemetry__";
const g = globalThis as unknown as Record<string, Array<ReturnType<typeof setInterval>> | undefined>;

/**
 * Start the periodic line (one now, then every `intervalMs`), carrying the
 * heap and RSS peaks sampled every `peakSampleMs` since the previous line.
 * Idempotent per process. Returns a stop function. The timers are unref'd:
 * they never keep the process alive on their own.
 */
export function startMemoryTelemetry(options: {
  intervalMs?: number;
  peakSampleMs?: number;
  log?: (fields: Record<string, unknown>) => void;
  /** Test seam: what a peak sample reads. */
  readUsage?: () => { heapUsed: number; rss: number };
} = {}): () => void {
  const stop = () => {
    for (const t of g[KEY] ?? []) clearInterval(t);
    g[KEY] = undefined;
  };
  if (g[KEY]) return stop;
  const log = options.log ?? logTelemetry;
  const read = options.readUsage ?? (() => process.memoryUsage());
  let peakHeap = 0;
  let peakRss = 0;
  const samplePeak = () => {
    try {
      const u = read();
      peakHeap = Math.max(peakHeap, u.heapUsed);
      peakRss = Math.max(peakRss, u.rss);
    } catch {
      /* telemetry must never throw */
    }
  };
  const tick = () => {
    try {
      samplePeak();
      log({ ...sampleMemory(), heapPeakMb: mb(peakHeap), rssPeakMb: mb(peakRss) });
    } catch {
      /* telemetry must never throw */
    }
    peakHeap = 0;
    peakRss = 0;
  };
  tick();
  const line = setInterval(tick, options.intervalMs ?? MEMORY_TELEMETRY_INTERVAL_MS);
  const peaks = setInterval(samplePeak, options.peakSampleMs ?? MEMORY_PEAK_SAMPLE_MS);
  line.unref?.();
  peaks.unref?.();
  g[KEY] = [line, peaks];
  return stop;
}
