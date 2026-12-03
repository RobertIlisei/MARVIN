// 2026-12-03 event-loop stall — `~/.marvin/cost-tracker.json` had grown to
// 24 MB and was parsed again on every turn end, every rate-limit event and
// every `/api/sessions/watch` build. The parsed file is now cached by its
// (mtime, size): these tests count the reads of that one file.

import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";

const reads = vi.hoisted(() => ({ n: 0 }));
vi.mock("node:fs", async (importOriginal) => {
  const fs = await importOriginal<typeof import("node:fs")>();
  return {
    ...fs,
    readFileSync: ((p: Parameters<typeof fs.readFileSync>[0], ...rest: unknown[]) => {
      if (String(p).endsWith("cost-tracker.json")) reads.n += 1;
      return (fs.readFileSync as (...a: unknown[]) => unknown)(p, ...rest);
    }) as typeof fs.readFileSync,
  };
});

// vitest runs with `isolate: false`: another file may already have loaded
// cost-tracker against the real fs, so reset the registry before importing it
// under the counting mock above.
vi.resetModules();
const { recordClaudeRateLimit, recordTurnCost, sessionCostTotals, summarizeCost } = await import("../src/cost-tracker");

let dataDir: string;
const file = () => path.join(dataDir, "cost-tracker.json");

beforeAll(() => {
  dataDir = mkdtempSync(path.join(tmpdir(), "marvin-cost-cache-"));
  process.env.MARVIN_DATA_DIR = dataDir;
});

afterAll(() => {
  delete process.env.MARVIN_DATA_DIR;
  rmSync(dataDir, { recursive: true, force: true });
});

beforeEach(() => {
  reads.n = 0;
});

describe("cost file cache", () => {
  it("our own writes and the reads after them never re-parse the file", () => {
    recordTurnCost({ projectId: "p", marvinSessionId: "a", costUsd: 0.25, tokenUsage: { input_tokens: 1 } });
    recordTurnCost({ projectId: "p", marvinSessionId: "a", costUsd: 0.5, tokenUsage: { input_tokens: 1 } });
    recordClaudeRateLimit({ status: "allowed", rateLimitType: "five_hour", utilization: 0.4 });
    recordTurnCost({ projectId: "p", marvinSessionId: "b", costUsd: 1, tokenUsage: { input_tokens: 1 } });
    for (let i = 0; i < 5; i++) sessionCostTotals("p");
    summarizeCost({ projectId: "p" });
    expect(reads.n).toBe(0);
    // Unchanged response: the same totals the ledger holds.
    expect(sessionCostTotals("p").get("a")).toEqual({ turns: 2, costUsd: 0.75 });
    expect(sessionCostTotals("p").get("b")).toEqual({ turns: 1, costUsd: 1 });
    expect(summarizeCost({ projectId: "p" }).lifetime.turns).toBe(3);
    expect(summarizeCost().claudeRateLimits.map((w) => w.type)).toEqual(["five_hour"]);
  });

  it("a file changed by another writer is re-read once, then served from the cache", () => {
    const entry = { id: "x", v: 2, at: new Date().toISOString(), projectId: "p", marvinSessionId: "z", costUsd: 3, inputTokens: 1, outputTokens: 0, cacheCreationTokens: 0, cacheReadTokens: 0 };
    writeFileSync(file(), JSON.stringify({ entries: [entry] }));
    expect(sessionCostTotals("p").get("z")).toEqual({ turns: 1, costUsd: 3 });
    expect(sessionCostTotals("p").get("a")).toBeUndefined();
    sessionCostTotals("p");
    summarizeCost({ projectId: "p" });
    expect(reads.n).toBe(1);
    // A write after an external change builds on the external content.
    recordTurnCost({ projectId: "p", marvinSessionId: "z", costUsd: 1, tokenUsage: { input_tokens: 1 } });
    expect(sessionCostTotals("p").get("z")).toEqual({ turns: 2, costUsd: 4 });
    expect(reads.n).toBe(1);
  });

  it("a missing file reads as empty and is not served from a stale cache", () => {
    rmSync(file());
    expect(sessionCostTotals("p").size).toBe(0);
    expect(reads.n).toBe(0);
  });
});
