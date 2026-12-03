import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { graphMcpTools } from "../src/mcp-server";
import {
  graphInprocMaxMb,
  graphTooLargeMb,
  loadGraphNodes,
  searchGraph,
  summarizeGraph,
} from "../src/read-graph";

/**
 * The sidecar OOM (2026-12-02): a 347 MB graph.json was JSON.parsed in-process
 * by several concurrent turns. Over MARVIN_GRAPH_INPROC_MAX_MB nothing may
 * parse it in the sidecar; the graphify CLI does the work in a subprocess.
 */

let dir: string;
let graphPath: string;
const savedLimit = process.env.MARVIN_GRAPH_INPROC_MAX_MB;
const savedBin = process.env.GRAPHIFY_BIN;

/** A fake `graphify` that records its argv (one per line) and runs `script`. */
function fakeGraphify(script: string): string {
  const bin = join(dir, "graphify");
  const argvFile = join(dir, "argv.txt");
  writeFileSync(bin, `#!/bin/sh\nprintf '%s\\n' "$@" > '${argvFile}'\n${script}\n`);
  chmodSync(bin, 0o755);
  process.env.GRAPHIFY_BIN = bin;
  return argvFile;
}

function writeGraph(padMb: number) {
  const nodes = [{ id: "a", label: "OrdersService", source_file: "a.ts", community: 1 }];
  const body = JSON.stringify({ nodes, links: [] });
  // Pad inside a node label so the file is valid JSON of the requested size.
  const pad = "x".repeat(padMb * 1024 * 1024);
  writeFileSync(graphPath, body.replace("OrdersService", `OrdersService${pad}`));
}

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "marvin-big-graph-"));
  mkdirSync(join(dir, "graphify-out"), { recursive: true });
  graphPath = join(dir, "graphify-out", "graph.json");
  process.env.MARVIN_GRAPH_INPROC_MAX_MB = "8";
});

afterEach(() => {
  vi.restoreAllMocks();
  rmSync(dir, { recursive: true, force: true });
  if (savedLimit === undefined) delete process.env.MARVIN_GRAPH_INPROC_MAX_MB;
  else process.env.MARVIN_GRAPH_INPROC_MAX_MB = savedLimit;
  if (savedBin === undefined) delete process.env.GRAPHIFY_BIN;
  else process.env.GRAPHIFY_BIN = savedBin;
});

describe("MARVIN_GRAPH_INPROC_MAX_MB", () => {
  it("defaults to 64 and rejects garbage / out-of-range values", () => {
    expect(graphInprocMaxMb({} as unknown as NodeJS.ProcessEnv)).toBe(64);
    for (const bad of ["", "abc", "7", "1025", "-5", "12.5", "0x20", "1e3"]) {
      expect(graphInprocMaxMb({ MARVIN_GRAPH_INPROC_MAX_MB: bad } as unknown as NodeJS.ProcessEnv)).toBe(64);
    }
    expect(graphInprocMaxMb({ MARVIN_GRAPH_INPROC_MAX_MB: "8" } as unknown as NodeJS.ProcessEnv)).toBe(8);
    expect(graphInprocMaxMb({ MARVIN_GRAPH_INPROC_MAX_MB: "1024" } as unknown as NodeJS.ProcessEnv)).toBe(1024);
  });
});

describe("a graph over the limit is never parsed in-process", () => {
  it("loadGraphNodes / summarizeGraph / searchGraph do not JSON.parse it", () => {
    writeGraph(9);
    expect(graphTooLargeMb(graphPath)).toBeGreaterThanOrEqual(9);
    const parse = vi.spyOn(JSON, "parse");
    expect(loadGraphNodes(graphPath)).toEqual([]);
    expect(searchGraph(graphPath, "orders")).toEqual([]);
    const summary = summarizeGraph(graphPath);
    expect(summary.ok).toBe(false);
    expect(summary.error).toMatch(/graph too large for in-process reads/);
    expect(parse).not.toHaveBeenCalled();
  });

  it("under the limit behaves as before", () => {
    writeGraph(0);
    expect(graphTooLargeMb(graphPath)).toBeNull();
    expect(loadGraphNodes(graphPath)).toHaveLength(1);
    expect(searchGraph(graphPath, "orders")[0]?.id).toBe("a");
    expect(summarizeGraph(graphPath).ok).toBe(true);
  });
});

describe("graph tools on a too-large graph", () => {
  const tools = () => graphMcpTools(dir);
  const run = async (name: string, args: Record<string, unknown>) => {
    const t = tools().find((x) => x.name === name);
    expect(t, name).toBeDefined();
    // biome-ignore lint/suspicious/noExplicitAny: SDK tool handler shape
    return (await (t as any).handler(args, {})) as { isError?: boolean; content: Array<{ text: string }> };
  };

  it("graph_search answers through the graphify CLI with an argv array", async () => {
    writeGraph(9);
    const argvFile = fakeGraphify("echo 'NODE OrdersService'");
    const parse = vi.spyOn(JSON, "parse");
    const r = await run("graph_search", { query: "orders; touch pwned" });
    expect(r.content[0]?.text).toContain("NODE OrdersService");
    expect(parse).not.toHaveBeenCalled();
    const argv = readFileSync(argvFile, "utf-8").split("\n");
    expect(argv.slice(0, 2)).toEqual(["query", "orders; touch pwned"]);
    expect(argv).toContain(graphPath);
    expect(() => readFileSync(join(dir, "pwned"))).toThrow();
  });

  it("graph_search says so clearly when the CLI fails, and does not throw", async () => {
    writeGraph(9);
    fakeGraphify("echo oops >&2; exit 2");
    const r = await run("graph_search", { query: "orders" });
    expect(r.content[0]?.text).toMatch(/graph too large for in-process reads.*graphify CLI/);
  });

  it("neighbors, path, community, affected and change_impact return the clear message", async () => {
    writeGraph(9);
    const parse = vi.spyOn(JSON, "parse");
    for (const [name, args] of [
      ["graph_neighbors", { node: "a" }],
      ["graph_path", { from: "a", to: "b" }],
      ["graph_community", { community: 1 }],
      ["graph_affected", { symbol: "a" }],
      ["graph_change_impact", { files: ["a.ts"] }],
    ] as const) {
      const r = await run(name, { ...args });
      expect(r.content[0]?.text, name).toMatch(/graph too large for in-process reads/);
    }
    expect(parse).not.toHaveBeenCalled();
  });
});
