/**
 * Whole-graph reads for a graph.json too big to JSON.parse in the sidecar
 * (see `readGraphJson` in read-graph.ts). The parse happens in a short-lived
 * `graphify` subprocess instead, so its 2-3 GB lives and dies outside the
 * sidecar heap. argv array, never a shell string; bounded time and output.
 */

import { execFile } from "node:child_process";
import { promisify } from "node:util";

import { graphifyEnv, resolveGraphifyBin } from "./graphify-bin";
import { graphTooLargeMessage } from "./read-graph";

const pExecFile = promisify(execFile);

export const LARGE_GRAPH_QUERY_TIMEOUT_MS = 30_000;
export const LARGE_GRAPH_QUERY_MAX_BUFFER = 1024 * 1024;

export type LargeGraphQueryResult = { ok: true; text: string } | { ok: false; text: string };

/** `graphify query` against a too-large graph, in a subprocess. Never throws. */
export async function queryLargeGraphViaCli(
  graphPath: string,
  question: string,
  mb: number,
  cwd: string,
  budget = 2000,
): Promise<LargeGraphQueryResult> {
  try {
    const { stdout } = await pExecFile(
      resolveGraphifyBin(),
      ["query", question, "--budget", String(budget), "--graph", graphPath],
      {
        cwd,
        env: graphifyEnv(),
        timeout: LARGE_GRAPH_QUERY_TIMEOUT_MS,
        maxBuffer: LARGE_GRAPH_QUERY_MAX_BUFFER,
      },
    );
    const text = String(stdout).trim();
    if (text) return { ok: true, text };
  } catch {
    /* fall through to the clear message */
  }
  return { ok: false, text: graphTooLargeMessage(graphPath, mb) };
}
