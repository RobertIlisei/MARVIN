/**
 * A `process.memory` telemetry line every 10 minutes, with a `process.eventloop`
 * line beside it (see `EVENT_LOOP_STALL_MS`).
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

import { monitorEventLoopDelay } from "node:perf_hooks";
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

/**
 * 2026-12-03 ~12:55: the sidecar stopped answering `/api/health` for ~90 s and
 * recovered on its own; nothing in the log showed it. Synchronous reads on the
 * event loop (every session meta per watch build, a 24 MB cost file per turn
 * end) were the measured suspects. Two lines make the next stall visible:
 *
 * - `process.eventloop` beside every `process.memory` line: the event-loop
 *   delay p50 / p99 / max / mean in ms since the previous line
 *   (`monitorEventLoopDelay`, 20 ms resolution), then the histogram resets.
 * - `process.eventloop.stall` as soon as a stall ends: the peak sampler is a
 *   timer, so a gap between two of its ticks longer than its period plus
 *   `EVENT_LOOP_STALL_MS` is time the loop was blocked — or the Mac slept,
 *   which looks the same from inside; the line says how long (its `at` is
 *   when the stall ended).
 */
export const EVENT_LOOP_STALL_MS = 5_000;
const EVENT_LOOP_RESOLUTION_MS = 20;

/** The part of node's `IntervalHistogram` the line reads (nanoseconds). */
export interface EventLoopHistogram {
  percentile(p: number): number;
  readonly max: number;
  readonly mean: number;
  reset(): void;
  enable(): void;
  disable(): void;
}

const NS_PER_MS = 1e6;
const ms1 = (ns: number) => (Number.isFinite(ns) ? Math.round((ns / NS_PER_MS) * 10) / 10 : 0);

export function sampleEventLoop(h: EventLoopHistogram): Record<string, unknown> {
  return {
    kind: "process.eventloop",
    p50Ms: ms1(h.percentile(50)),
    p99Ms: ms1(h.percentile(99)),
    maxMs: ms1(h.max),
    meanMs: ms1(h.mean),
  };
}

const KEY = "__marvinMemoryTelemetry__";
const g = globalThis as unknown as Record<string, Array<ReturnType<typeof setInterval>> | undefined>;
const HIST_KEY = "__marvinEventLoopHistogram__";
const gh = globalThis as unknown as Record<string, EventLoopHistogram | undefined>;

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
  /** Test seam: the event-loop delay histogram (default: `monitorEventLoopDelay`). */
  eventLoop?: EventLoopHistogram;
  /** Test seam: the clock the stall detector reads (ms). */
  now?: () => number;
} = {}): () => void {
  const stop = () => {
    for (const t of g[KEY] ?? []) clearInterval(t);
    g[KEY] = undefined;
    const h = gh[HIST_KEY];
    gh[HIST_KEY] = undefined;
    try {
      h?.disable();
    } catch {
      /* telemetry must never throw */
    }
  };
  if (g[KEY]) return stop;
  const log = options.log ?? logTelemetry;
  const read = options.readUsage ?? (() => process.memoryUsage());
  const clock = options.now ?? (() => Date.now());
  const peakSampleMs = options.peakSampleMs ?? MEMORY_PEAK_SAMPLE_MS;
  let hist: EventLoopHistogram | undefined;
  try {
    hist = options.eventLoop ?? monitorEventLoopDelay({ resolution: EVENT_LOOP_RESOLUTION_MS });
    hist.enable();
  } catch {
    hist = undefined; /* telemetry must never throw */
  }
  gh[HIST_KEY] = hist;
  let peakHeap = 0;
  let peakRss = 0;
  let lastPeakAt = clock();
  const samplePeak = () => {
    try {
      const u = read();
      peakHeap = Math.max(peakHeap, u.heapUsed);
      peakRss = Math.max(peakRss, u.rss);
    } catch {
      /* telemetry must never throw */
    }
  };
  const peakTick = () => {
    samplePeak();
    try {
      const at = clock();
      const blockedMs = at - lastPeakAt - peakSampleMs;
      lastPeakAt = at;
      if (blockedMs >= EVENT_LOOP_STALL_MS) log({ kind: "process.eventloop.stall", blockedMs: Math.round(blockedMs) });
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
    if (hist) {
      try {
        log(sampleEventLoop(hist));
        hist.reset();
      } catch {
        /* telemetry must never throw */
      }
    }
  };
  tick();
  const line = setInterval(tick, options.intervalMs ?? MEMORY_TELEMETRY_INTERVAL_MS);
  const peaks = setInterval(peakTick, peakSampleMs);
  line.unref?.();
  peaks.unref?.();
  g[KEY] = [line, peaks];
  return stop;
}
