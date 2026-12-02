import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { preorientHits } from "../src/sdk-runner";

/** Per-turn pre-orientation must never parse a graph over the in-process limit. */

let dir: string;
const savedLimit = process.env.MARVIN_GRAPH_INPROC_MAX_MB;

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "preorient-"));
  mkdirSync(join(dir, "graphify-out"), { recursive: true });
  process.env.MARVIN_GRAPH_INPROC_MAX_MB = "8";
});
afterEach(() => {
  vi.restoreAllMocks();
  rmSync(dir, { recursive: true, force: true });
  if (savedLimit === undefined) delete process.env.MARVIN_GRAPH_INPROC_MAX_MB;
  else process.env.MARVIN_GRAPH_INPROC_MAX_MB = savedLimit;
});

const write = (padMb: number) =>
  writeFileSync(
    join(dir, "graphify-out", "graph.json"),
    JSON.stringify({ nodes: [{ id: "a", label: `Orders${"x".repeat(padMb * 1024 * 1024)}` }], links: [] }),
  );

describe("preorientHits", () => {
  it("skips an over-limit graph with one telemetry line and never parses it", () => {
    write(9);
    const info = vi.spyOn(console, "info").mockImplementation(() => {});
    const parse = vi.spyOn(JSON, "parse");
    expect(preorientHits(dir, "orders")).toEqual([]);
    expect(parse).not.toHaveBeenCalled();
    const lines = info.mock.calls.map((c) => String(c[0]));
    expect(lines).toHaveLength(1);
    const payload = JSON.parse(lines[0]!.replace("[marvin.telemetry] ", ""));
    expect(payload).toMatchObject({ kind: "graph.preorient.skipped", reason: "graph-too-large" });
    expect(payload.mb).toBeGreaterThanOrEqual(9);
  });

  it("still searches a graph under the limit", () => {
    write(0);
    expect(preorientHits(dir, "orders")[0]?.id).toBe("a");
  });
});
