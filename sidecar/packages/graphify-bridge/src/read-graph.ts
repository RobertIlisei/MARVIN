/**
 * Read-side of the graphify bridge. Loads a per-project graph JSON file and
 * surfaces summaries / search / neighbour queries.
 *
 * Graph location is parametrised — pass the full path to graph.json. The
 * helper `graphPathForScope(workDir, scope)` resolves the canonical paths
 * MARVIN uses for the two-graph topology (ADR-0028):
 *
 *   scope "code"      → <workDir>/graphify-out/graph.json
 *   scope "knowledge" → <workDir>/graphify-out/knowledge/graph.json
 *
 * Default scope is "code" — every existing call site keeps working without
 * change.
 */

import { existsSync, readFileSync, statSync } from "node:fs";
import { join, resolve } from "node:path";

export type GraphScope = "code" | "knowledge";

export function graphPathForScope(workDir: string, scope: GraphScope = "code"): string {
  const root = resolve(workDir);
  return scope === "knowledge"
    ? join(root, "graphify-out", "knowledge", "graph.json")
    : join(root, "graphify-out", "graph.json");
}

export interface GraphNode {
  id: string;
  label?: string;
  community?: number;
  /**
   * Semantic community name from `graphify label` ("Backlog Service Types").
   * Absent, or the literal "Community N" placeholder, on an unlabelled graph.
   */
  community_name?: string;
  file_type?: string;
  source_file?: string;
}

/**
 * graphify writes "Community 12" when a community has never been named. That
 * is a placeholder, not a name — surfacing it costs context and tells MARVIN
 * nothing it can't read off the id.
 */
function realCommunityName(raw: string | undefined): string | null {
  if (!raw) return null;
  const trimmed = raw.trim();
  if (!trimmed || /^community\s+\d+$/i.test(trimmed)) return null;
  return trimmed;
}

export interface GraphLink {
  source: string;
  target: string;
  relation?: string;
  confidence?: string;
}

interface RawNodeLink {
  directed?: boolean;
  multigraph?: boolean;
  graph?: Record<string, unknown>;
  nodes?: GraphNode[];
  links?: GraphLink[];
  edges?: GraphLink[];
}


// ── In-process size guard ───────────────────────────────────────────────
// A real project's graph.json reached 347 MB; JSON.parse of it costs 2-3 GB
// of heap, and several concurrent turns exhausted the sidecar's 8 GB limit
// (four crashes in 24 h, 2026-12-02). Every whole-graph parse goes through
// `readGraphJson`, which refuses a file above this limit; the heavy work then
// happens in a short-lived `graphify` subprocess (see large-graph.ts).
export const GRAPH_INPROC_DEFAULT_MB = 64;

/** `MARVIN_GRAPH_INPROC_MAX_MB`: integer 8..1024, anything else → default. */
export function graphInprocMaxMb(env: NodeJS.ProcessEnv = process.env): number {
  const raw = env.MARVIN_GRAPH_INPROC_MAX_MB?.trim();
  if (!raw || !/^\d+$/.test(raw)) return GRAPH_INPROC_DEFAULT_MB;
  const n = Number(raw);
  return n >= 8 && n <= 1024 ? n : GRAPH_INPROC_DEFAULT_MB;
}

/** Size in whole MB when the file exceeds the in-process limit, else null. */
export function graphTooLargeMb(graphPath: string): number | null {
  try {
    const bytes = statSync(graphPath).size;
    return bytes > graphInprocMaxMb() * 1024 * 1024 ? Math.ceil(bytes / (1024 * 1024)) : null;
  } catch {
    return null;
  }
}

export class GraphTooLargeError extends Error {
  constructor(
    readonly graphPath: string,
    readonly mb: number,
  ) {
    super(graphTooLargeMessage(graphPath, mb));
    this.name = "GraphTooLargeError";
  }
}

export function graphTooLargeMessage(graphPath: string, mb: number): string {
  return (
    `graph too large for in-process reads (${mb} MB > ${graphInprocMaxMb()} MB limit, ${graphPath}); ` +
    "use the graphify CLI (graph_query, or `graphify query`/`graphify path`/`graphify explain` in a shell)."
  );
}

/** The one place a graph file is parsed in-process. Throws GraphTooLargeError over the limit. */
export function readGraphJson<T = RawNodeLink>(graphPath: string): T {
  const mb = graphTooLargeMb(graphPath);
  if (mb !== null) throw new GraphTooLargeError(graphPath, mb);
  return JSON.parse(readFileSync(graphPath, "utf-8")) as T;
}

export interface GraphSummary {
  ok: boolean;
  path: string;
  exists: boolean;
  updatedAt: string | null;
  error: string | null;
  stats: {
    nodes: number;
    edges: number;
    communities: number;
  };
  /** Top nodes by degree ("god nodes"). */
  godNodes: Array<{ id: string; label: string; degree: number }>;
  /** Community id → member count + semantic name (if labelled) + samples. */
  communities: Array<{
    id: number;
    size: number;
    /** From `graphify label`; null when the graph is unlabelled. */
    name: string | null;
    sampleLabels: string[];
  }>;
}

function emptySummary(path: string, error: string | null): GraphSummary {
  return {
    ok: false,
    path,
    exists: false,
    updatedAt: null,
    error,
    stats: { nodes: 0, edges: 0, communities: 0 },
    godNodes: [],
    communities: [],
  };
}

/**
 * Every node in the graph, or `[]` when it is absent/unreadable/over the
 * in-process limit. The whole file is parsed each call (under the limit) — the
 * callers are per-turn tools, so a cache would go stale on every refresh.
 */
export function loadGraphNodes(graphPath: string): GraphNode[] {
  if (!existsSync(graphPath)) return [];
  try {
    const raw = readGraphJson(graphPath);
    return Array.isArray(raw.nodes) ? raw.nodes : [];
  } catch {
    return [];
  }
}

export function summarizeGraph(graphPath: string): GraphSummary {
  if (!existsSync(graphPath)) {
    return emptySummary(graphPath, `No graph at ${graphPath}.`);
  }
  let raw: RawNodeLink;
  let updatedAt: string;
  try {
    const st = statSync(graphPath);
    updatedAt = new Date(st.mtimeMs).toISOString();
    raw = readGraphJson(graphPath);
  } catch (err) {
    return emptySummary(graphPath, err instanceof Error ? err.message : String(err));
  }

  const nodes = Array.isArray(raw.nodes) ? raw.nodes : [];
  const links = Array.isArray(raw.links)
    ? raw.links
    : Array.isArray(raw.edges)
      ? raw.edges
      : [];

  const degree = new Map<string, number>();
  for (const l of links) {
    if (typeof l.source === "string") {
      degree.set(l.source, (degree.get(l.source) ?? 0) + 1);
    }
    if (typeof l.target === "string") {
      degree.set(l.target, (degree.get(l.target) ?? 0) + 1);
    }
  }

  const byId = new Map<string, GraphNode>();
  for (const n of nodes) byId.set(n.id, n);

  const godNodes = Array.from(degree.entries())
    .sort((a, b) => b[1] - a[1])
    .slice(0, 10)
    .map(([id, deg]) => ({
      id,
      label: byId.get(id)?.label ?? id,
      degree: deg,
    }));

  const byCommunity = new Map<number, { labels: string[]; name: string | null }>();
  for (const n of nodes) {
    if (typeof n.community !== "number") continue;
    const cur = byCommunity.get(n.community) ?? { labels: [], name: null };
    cur.labels.push(n.label ?? n.id);
    // Every node in a community carries the same name; first real one wins.
    if (!cur.name) cur.name = realCommunityName(n.community_name);
    byCommunity.set(n.community, cur);
  }

  const communities = Array.from(byCommunity.entries())
    .map(([id, v]) => ({
      id,
      size: v.labels.length,
      name: v.name,
      sampleLabels: v.labels.slice(0, 5),
    }))
    .sort((a, b) => b.size - a.size)
    .slice(0, 20);

  return {
    ok: true,
    path: graphPath,
    exists: true,
    updatedAt,
    error: null,
    stats: {
      nodes: nodes.length,
      edges: links.length,
      communities: byCommunity.size,
    },
    godNodes,
    communities,
  };
}

export interface SearchHit {
  id: string;
  label: string;
  sourceFile: string | null;
  degree: number;
  community: number | null;
}

/**
 * Resolve a node either by exact id or by best label match (case-insensitive,
 * sum of term-hits weighted by degree). Returns the resolved GraphNode +
 * computed degree, or null when nothing matches.
 */
export interface ResolvedNode {
  node: GraphNode;
  degree: number;
}

function loadRaw(graphPath: string): { raw: RawNodeLink; nodes: GraphNode[]; links: GraphLink[] } | null {
  if (!existsSync(graphPath)) return null;
  try {
    const raw = readGraphJson(graphPath);
    const nodes = Array.isArray(raw.nodes) ? raw.nodes : [];
    const links = Array.isArray(raw.links)
      ? raw.links
      : Array.isArray(raw.edges)
        ? raw.edges
        : [];
    return { raw, nodes, links };
  } catch {
    return null;
  }
}

/**
 * Resolve a CALL-CACHE node id to a graph label, tolerating graphify's two id
 * schemes.
 *
 * The AST cache keys callers as `<file-stem>_<class>_<member>`; graph.json
 * keys the same node as `<full-path-slug>_<class>_<member>`. On a real repo
 * (agri, 2026-08-29) exact lookup hit **8 of 17,142** cache ids, so
 * `graph_affected` had been printing ids like
 * `tenanterasureservice_tenanterasureservice_lockouttenant` instead of names
 * since ADR-0066 landed. The path slug ends with the file stem, so the graph
 * id ends with the whole cache id: exact match first, then `endsWith("_" +
 * nid)` among the nodes sharing the id's last segment (the member name), which
 * keeps the scan to a handful of candidates. A tie (two files with the same
 * stem, class and member) resolves to nothing rather than to a guess.
 */
const labelResolverMemo = new Map<
  string,
  { mtimeMs: number; exact: Map<string, string>; byTail: Map<string, Array<[string, string]>> }
>();

export function nodeLabelResolver(graphPath: string): (nid: string) => string | undefined {
  if (!existsSync(graphPath)) return () => undefined;
  let mtimeMs: number;
  try {
    mtimeMs = statSync(graphPath).mtimeMs;
  } catch {
    return () => undefined;
  }
  let entry = labelResolverMemo.get(graphPath);
  if (!entry || entry.mtimeMs !== mtimeMs) {
    const exact = new Map<string, string>();
    const byTail = new Map<string, Array<[string, string]>>();
    for (const n of loadRaw(graphPath)?.nodes ?? []) {
      if (typeof n.id !== "string" || typeof n.label !== "string") continue;
      exact.set(n.id, n.label);
      const tail = n.id.slice(n.id.lastIndexOf("_") + 1);
      const list = byTail.get(tail);
      if (list) list.push([n.id, n.label]);
      else byTail.set(tail, [[n.id, n.label]]);
    }
    entry = { mtimeMs, exact, byTail };
    labelResolverMemo.set(graphPath, entry);
  }
  const { exact, byTail } = entry;
  return (nid: string) => {
    const direct = exact.get(nid);
    if (direct !== undefined) return direct;
    const tail = nid.slice(nid.lastIndexOf("_") + 1);
    const candidates = byTail.get(tail);
    if (!candidates) return undefined;
    const suffix = `_${nid}`;
    let found: string | undefined;
    for (const [id, label] of candidates) {
      if (!id.endsWith(suffix)) continue;
      if (found !== undefined) return undefined; // ambiguous — say nothing rather than guess
      found = label;
    }
    return found;
  };
}

/**
 * node id → label, memoised on the graph file's mtime.
 *
 * Needed by the directed call index (`call-index.ts`), which knows callers only
 * as node ids and must recover a symbol name to walk another hop back. Memoised
 * because `loadRaw` re-parses a multi-megabyte graph.json on every call, and a
 * depth-2 traversal would otherwise pay that repeatedly within one tool call.
 */
const labelIndexMemo = new Map<string, { mtimeMs: number; index: Map<string, string> }>();

export function nodeLabelIndex(graphPath: string): Map<string, string> {
  if (!existsSync(graphPath)) return new Map();
  let mtimeMs: number;
  try {
    mtimeMs = statSync(graphPath).mtimeMs;
  } catch {
    return new Map();
  }
  const hit = labelIndexMemo.get(graphPath);
  if (hit && hit.mtimeMs === mtimeMs) return hit.index;

  const loaded = loadRaw(graphPath);
  const index = new Map<string, string>();
  for (const n of loaded?.nodes ?? []) {
    if (typeof n.id === "string" && typeof n.label === "string") {
      index.set(n.id, n.label);
    }
  }
  labelIndexMemo.set(graphPath, { mtimeMs, index });
  return index;
}

function computeDegrees(links: GraphLink[]): Map<string, number> {
  const degree = new Map<string, number>();
  for (const l of links) {
    if (typeof l.source === "string") degree.set(l.source, (degree.get(l.source) ?? 0) + 1);
    if (typeof l.target === "string") degree.set(l.target, (degree.get(l.target) ?? 0) + 1);
  }
  return degree;
}

export function resolveNode(
  graphPath: string,
  queryOrId: string,
): ResolvedNode | null {
  const data = loadRaw(graphPath);
  if (!data) return null;
  const direct = data.nodes.find((n) => n.id === queryOrId);
  const degree = computeDegrees(data.links);
  if (direct) return { node: direct, degree: degree.get(direct.id) ?? 0 };
  const q = queryOrId.toLowerCase().trim();
  const terms = q.split(/\s+/).filter(Boolean);
  let best: { node: GraphNode; score: number; degree: number } | null = null;
  for (const n of data.nodes) {
    const label = (n.label ?? n.id).toLowerCase();
    let score = 0;
    for (const t of terms) if (label.includes(t)) score += 1;
    if (score === 0) continue;
    const deg = degree.get(n.id) ?? 0;
    const effective = score * 10 + deg / 100;
    if (!best || effective > best.score) {
      best = { node: n, score: effective, degree: deg };
    }
  }
  return best ? { node: best.node, degree: best.degree } : null;
}

export interface Neighbor {
  id: string;
  label: string;
  relation: string;
  direction: "out" | "in";
  confidence: string;
  sourceFile: string | null;
}

export function getNeighbors(
  graphPath: string,
  nodeQueryOrId: string,
  limit = 20,
): { node: GraphNode; neighbors: Neighbor[] } | null {
  const data = loadRaw(graphPath);
  if (!data) return null;
  const resolved = resolveNode(graphPath, nodeQueryOrId);
  if (!resolved) return null;
  const id = resolved.node.id;
  const byId = new Map<string, GraphNode>();
  for (const n of data.nodes) byId.set(n.id, n);
  const out: Neighbor[] = [];
  for (const l of data.links) {
    if (l.source === id && l.target) {
      const other = byId.get(l.target);
      out.push({
        id: l.target,
        label: other?.label ?? l.target,
        relation: l.relation ?? "related",
        direction: "out",
        confidence: l.confidence ?? "EXTRACTED",
        sourceFile: other?.source_file ?? null,
      });
    } else if (l.target === id && l.source) {
      const other = byId.get(l.source);
      out.push({
        id: l.source,
        label: other?.label ?? l.source,
        relation: l.relation ?? "related",
        direction: "in",
        confidence: l.confidence ?? "EXTRACTED",
        sourceFile: other?.source_file ?? null,
      });
    }
  }
  return { node: resolved.node, neighbors: out.slice(0, limit) };
}

export interface PathHop {
  id: string;
  label: string;
  relation?: string;
  confidence?: string;
  /** The node's file, so a path reads as "files a change must touch". */
  sourceFile: string | null;
}

export interface PathOptions {
  /** Only walk edges whose `relation` is one of these (e.g. `["calls",
   *  "imports", "imports_from", "method", "contains"]` for a structural
   *  path). Omit to walk every edge, `references` included. */
  relations?: string[];
}

export function shortestPath(
  graphPath: string,
  fromQueryOrId: string,
  toQueryOrId: string,
  opts: PathOptions = {},
): PathHop[] | null {
  const data = loadRaw(graphPath);
  if (!data) return null;
  const from = resolveNode(graphPath, fromQueryOrId);
  const to = resolveNode(graphPath, toQueryOrId);
  if (!from || !to) return null;
  if (from.node.id === to.node.id) {
    return [{ id: from.node.id, label: from.node.label ?? from.node.id, sourceFile: from.node.source_file ?? null }];
  }
  const allowed = opts.relations && opts.relations.length > 0 ? new Set(opts.relations) : null;

  // Undirected BFS. Neighbour map keyed by node id; value is list of
  // {other, relation, confidence} tuples so we can reconstruct edges.
  const adj = new Map<
    string,
    Array<{ other: string; relation: string; confidence: string }>
  >();
  const push = (a: string, b: string, rel: string, conf: string) => {
    const cur = adj.get(a) ?? [];
    cur.push({ other: b, relation: rel, confidence: conf });
    adj.set(a, cur);
  };
  for (const l of data.links) {
    if (typeof l.source !== "string" || typeof l.target !== "string") continue;
    const rel = l.relation ?? "related";
    if (allowed && !allowed.has(rel)) continue;
    const conf = l.confidence ?? "EXTRACTED";
    push(l.source, l.target, rel, conf);
    push(l.target, l.source, rel, conf);
  }

  const byId = new Map<string, GraphNode>();
  for (const n of data.nodes) byId.set(n.id, n);

  const parent = new Map<string, { prev: string; relation: string; confidence: string }>();
  const visited = new Set<string>([from.node.id]);
  const queue: string[] = [from.node.id];
  while (queue.length > 0) {
    const cur = queue.shift()!;
    if (cur === to.node.id) break;
    for (const n of adj.get(cur) ?? []) {
      if (visited.has(n.other)) continue;
      visited.add(n.other);
      parent.set(n.other, { prev: cur, relation: n.relation, confidence: n.confidence });
      queue.push(n.other);
    }
  }
  if (!parent.has(to.node.id)) return null;

  const reversed: PathHop[] = [
    { id: to.node.id, label: byId.get(to.node.id)?.label ?? to.node.id, sourceFile: byId.get(to.node.id)?.source_file ?? null },
  ];
  let cursor = to.node.id;
  while (cursor !== from.node.id) {
    const p = parent.get(cursor);
    if (!p) break;
    reversed.push({
      id: p.prev,
      label: byId.get(p.prev)?.label ?? p.prev,
      relation: p.relation,
      confidence: p.confidence,
      sourceFile: byId.get(p.prev)?.source_file ?? null,
    });
    cursor = p.prev;
  }
  return reversed.reverse();
}

export function searchGraph(graphPath: string, query: string, limit = 20): SearchHit[] {
  const data = loadRaw(graphPath);
  if (!data) return [];
  const degree = computeDegrees(data.links);
  const q = query.trim().toLowerCase();
  if (!q) return [];
  const terms = q.split(/\s+/).filter(Boolean);
  const hits: SearchHit[] = [];
  for (const n of data.nodes) {
    const label = (n.label ?? n.id).toLowerCase();
    const score = terms.reduce((acc, t) => acc + (label.includes(t) ? 1 : 0), 0);
    if (score === 0) continue;
    hits.push({
      id: n.id,
      label: n.label ?? n.id,
      sourceFile: n.source_file ?? null,
      degree: degree.get(n.id) ?? 0,
      community: typeof n.community === "number" ? n.community : null,
    });
  }
  return hits
    .sort((a, b) => b.degree - a.degree)
    .slice(0, limit);
}
