/**
 * Per-session metadata (ADR-0107) — the tree a chat session runs in and the
 * posture its turns use, persisted NEXT TO the transcript it belongs to:
 *
 *   <dataDir>/sessions/<projectId>/<sessionId>.meta.json
 *
 * Same file discipline as `plan-state.ts` (ADR-0052): identity whitelist,
 * atomic tmp+rename, a small size cap, and a corrupt file reads as "nothing
 * stored" so it can never brick a turn.
 *
 * Why a sidecar file and not a field on the transcript: the transcript is
 * append-only JSONL and the tree can change mid-session (a tab switched from
 * its worktree to the shared checkout). A mutable record beside it is the
 * shape that already exists for plan state.
 *
 * `projectId` stays the PROJECT. Only `tree` — hence the cwd a turn runs in —
 * varies per session. Transcripts, cost, wakeups and checkpoints remain keyed
 * by project (see the research note under docs/research, 2026-09-09).
 */

import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { readdir, readFile, stat } from "node:fs/promises";
import { dirname, join, posix } from "node:path";

import { marvinPaths } from "./paths";

export const SESSION_META_MAX_BYTES = 64 * 1024;

const SAFE_ID = /^[A-Za-z0-9._-]{1,128}$/;

function isSafeId(id: string): boolean {
  return SAFE_ID.test(id) && !id.includes("..");
}

/** Which checkout a session's turns run in. */
export type SessionTree =
  | {
      mode: "worktree";
      slug: string;
      /** Absolute path of the session's checkout. */
      path: string;
      branch: string;
      /** Commit the branch was cut from. */
      base: string;
      /** Branch HEAD was on at the cut — what `base` is a sha of. */
      baseRef?: string;
    }
  | {
      mode: "shared";
      /** Repo-relative path prefixes this tab owns (ADR-0107 lanes). */
      lane?: string[];
    };

/** The model / permission posture a session's turns run with. Captured on
 *  every turn start so a server-initiated resume can rebuild the turn exactly. */
export interface SessionPosture {
  model: string;
  advisorModel: string | null;
  personality: "marvin" | "neutral" | "ultron";
  permissionStrategy: "auto" | "gated" | "full";
  playwrightEnabled?: boolean;
  thinkingMode: string;
  advisorThinkingMode?: string;
  mode?: "agent" | "ask" | "plan";
}

export interface SessionLastTurn {
  turnId: string;
  startedAt: string;
  endedAt?: string;
  /** `stopped` = the user pressed Stop. Not a failure, and not resumable. */
  outcome?: "completed" | "error" | "interrupted" | "stopped";
  /** ADR-0127 milestone 4 — a `stopped` turn the supervisor cancelled, not the user. Absent: the user. */
  stoppedBy?: "supervisor";
  error?: string;
}

export interface SessionMeta {
  version: 1;
  marvinSessionId: string;
  projectId: string;
  /** The project root — never the worktree. */
  workDir: string;
  createdAt: string;
  updatedAt: string;
  tree: SessionTree;
  posture: SessionPosture;
  title?: string;
  lastTurn?: SessionLastTurn;
  /** Set when the tab was closed through `/api/sessions/close`. */
  closedAt?: string;
  /** What `prepareSessionWorktree` did for this tab's worktree (ADR-0107 addendum). */
  setup?: { symlinked: string[]; copied: string[]; skipped: number; detected: boolean; sparseExclude?: string[] };
  /** ADR-0124 — the tab's brief carried a checklist and MARVIN seeded a plan
   *  from it. Outlives the spine file, so "no spine at all" in a checklist tab
   *  is known to be a gap, not a chore. */
  checklist?: { planId: string; steps: number; seededAt: string };
  /** ADR-0138 — the skills the brief named (a `Skills:` line), recorded by the
   *  sidecar when the first message arrived. `blocks` counts the scope-met
   *  closes refused for want of them (the ADR-0104 brake: two, then through).
   *  `first` (ADR-0138 addendum) is the subset the brief or the project marked
   *  as start skills; absent on a meta written before it existed, which means
   *  none. `firstBlocks` counts the mutations refused for want of them, with
   *  the same brake. */
  skills?: { required: string[]; seededAt: string; blocks?: number; first?: string[]; firstBlocks?: number };
  /** ADR-0138 — every skill this session has run, by normalised name. Persisted
   *  so a session resumed after a MARVIN restart does not forget what ran. */
  skillsRun?: string[];
  /** ADR-0138 addendum: when each skill last ran (ISO, by normalised name), and
   *  when the session last edited a file. For `after_last_edit`: a closing
   *  review that ran before the last edit does not count. */
  skillsRunAt?: Record<string, string>;
  lastEditAt?: string;
  /** ADR-0121 addendum — scope-met closes each own-change backlog item has
   *  refused, by item id: the ADR-0104 brake (two, then the close is allowed).
   *  On the meta so a restart does not reset it. */
  ownConsequenceBlocks?: Record<string, number>;
  /**
   * ADR-0127 §9 — a posture set through `PUT /api/sessions/posture`, without a
   * turn. `postureRevision` counts those changes; `postureOverride` holds the
   * fields they set, which the chat route keeps over what the app posts until
   * the app sends `postureRevision` back (`postureAck`). Absent on a session
   * that never used the route — it behaves exactly as before.
   */
  postureRevision?: number;
  postureSource?: "user" | "supervisor";
  /** When the posture route last changed it (brief §10.7; milestone 4). */
  postureSetAt?: string;
  /**
   * Milestone 4 — the value each field had before the supervisor first
   * narrowed it: what is still the supervisor's narrowing. A field the user
   * sets (restoring it, or since milestone 6 widening past it) drops out.
   */
  postureBeforeSupervisor?: { model?: string; thinkingMode?: string; permissionStrategy?: SessionPosture["permissionStrategy"]; mode?: NonNullable<SessionPosture["mode"]> };
  /**
   * ADR-0127 milestone 4 — when a turn last closed its scope with the
   * scope-met marker. Cleared when a user or supervisor-authored turn starts
   * (new scope); a machine turn — a job completion, a wakeup, a resume, a
   * guard — never clears it, so a completion arriving after the close is
   * recognisably superseded by it. The supervisor neither wakes for nor
   * nudges a tab while it is set (`nextScopeMetAt`).
   */
  scopeMetAt?: string;
  postureOverride?: { model?: string; thinkingMode?: string; permissionStrategy?: SessionPosture["permissionStrategy"]; mode?: NonNullable<SessionPosture["mode"]> };
  postureAck?: number;
  /**
   * ADR-0127 §5 — the last turn the supervisor touched: it started the turn
   * (`message`) or answered a question in it (`answer`). Kept here, not only
   * in memory, so a resume after a restart inherits the touch instead of
   * laundering it, and the watch row reads it without the live turn.
   */
  supervisorTouched?: { turnId: string; at: string; by: "message" | "answer" | "confirm" };
  /**
   * ADR-0127 §6 — turns in a row that ended in `error`; absent after a
   * completed turn. The supervisor escalates instead of messaging a tab whose
   * turns keep failing (`FAILED_TURNS_BEFORE_ESCALATION`).
   */
  failedTurnsInARow?: number;
  /**
   * ADR-0130 — why a session that is not running is waiting on the user: its
   * last turn ended on a question in prose, or was refused a background job or
   * wakeup by the chain cap. Cleared when any turn starts or the user dismisses it.
   */
  attention?: SessionAttention;
  /** ADR-0130 — when a turn the user started last began (not a machine or supervisor turn). */
  lastUserTurnAt?: string;
  /**
   * ADR-0130 addendum (2026-11-24) — where the session's current unbroken wait
   * began. Written by `wait-stretch.ts` at turn boundaries and by restart
   * recovery; read through `readWaitStretch`, which validates it.
   */
  waitStretch?: WaitStretch;
}

/** Why a wait exists, as a field a client can switch on (never the free-text reason). Room for more causes. */
export type WaitCause = "restart";
export const WAIT_CAUSES: readonly WaitCause[] = ["restart"];

export interface WaitStretch {
  /** ISO time: the start of the unbroken stretch in which the session has been waiting. */
  since: string;
  /** Set when restart recovery re-queued the wait; dropped when the stretch restarts. */
  cause?: WaitCause;
}

export interface SessionAttention {
  kind: "prose-question" | "chain-cap";
  excerpt: string;
  since: string;
  turnId: string;
}

/**
 * The `failedTurnsInARow` transition: an error adds one, a completed turn
 * clears it. An interruption (the app quit) or a Stop says nothing about
 * whether the work fails, so it leaves the count where it was.
 */
export function nextFailedTurnsInARow(prev: number | undefined, outcome: NonNullable<SessionLastTurn["outcome"]>): number | undefined {
  if (outcome === "completed") return undefined;
  if (outcome === "error") return (prev ?? 0) + 1;
  return prev;
}

/**
 * The `scopeMetAt` transition (milestone 4). A turn that STARTS clears it only
 * when a person or the supervisor wrote its message; a turn that ENDS sets it
 * when its final text carried the scope-met marker, and otherwise leaves it.
 * Returns the patch to apply, or null for no change.
 */
export function nextScopeMetAt(
  e: { phase: "start"; kind: "human" | "machine"; author?: "user" | "supervisor" } | { phase: "end"; scopeMet: boolean; at?: string },
): { scopeMetAt: string | undefined } | null {
  if (e.phase === "start") return e.kind === "human" || e.author === "supervisor" ? { scopeMetAt: undefined } : null;
  return e.scopeMet ? { scopeMetAt: e.at ?? new Date().toISOString() } : null;
}

/**
 * The `attention` transition (ADR-0130). ANY turn start clears it — a message,
 * a wakeup, a resume all mean the session moved; a turn end sets it when it
 * raised one and otherwise leaves it. A start by the user (a human turn the
 * supervisor did not author) also stamps `lastUserTurnAt`, which the
 * supervisor's one-restart bound for a chain-cap item counts from.
 * Returns the patch, or null for no change.
 */
export function nextAttention(
  e:
    | { phase: "start"; kind?: "human" | "machine"; author?: "user" | "supervisor"; at?: string }
    | { phase: "end"; raised: Omit<SessionAttention, "since"> | null; at?: string },
): { attention: SessionAttention | undefined; lastUserTurnAt?: string } | null {
  if (e.phase === "start") {
    const byUser = e.kind === "human" && e.author !== "supervisor";
    return { attention: undefined, ...(byUser ? { lastUserTurnAt: e.at ?? new Date().toISOString() } : {}) };
  }
  return e.raised ? { attention: { ...e.raised, since: e.at ?? new Date().toISOString() } } : null;
}

export function sessionMetaPath(projectId: string, sessionId: string): string {
  return marvinPaths.sessionMetaFile(projectId, sessionId);
}

export function readSessionMeta(projectId: string, sessionId: string): SessionMeta | null {
  if (!isSafeId(projectId) || !isSafeId(sessionId)) return null;
  const p = sessionMetaPath(projectId, sessionId);
  if (!existsSync(p)) return null;
  try {
    return parseSessionMeta(readFileSync(p, "utf8"));
  } catch {
    return null;
  }
}

/** The one validation every reader applies; null for anything that is not a v1 meta. */
function parseSessionMeta(raw: string): SessionMeta | null {
  try {
    const parsed = JSON.parse(raw) as Partial<SessionMeta>;
    if (!parsed || typeof parsed !== "object" || parsed.version !== 1) return null;
    if (!parsed.tree || !parsed.posture || typeof parsed.workDir !== "string") return null;
    return parsed as SessionMeta;
  } catch {
    // A corrupt file must not brick a turn — the caller treats "no meta" as
    // a shared-tree session with the posture the request carries.
    return null;
  }
}

export type WriteSessionMetaResult = { ok: true } | { ok: false; error: string };

export function writeSessionMeta(meta: SessionMeta): WriteSessionMetaResult {
  if (!isSafeId(meta.projectId) || !isSafeId(meta.marvinSessionId)) {
    return { ok: false, error: "invalid projectId or sessionId" };
  }
  let serialized: string;
  try {
    serialized = JSON.stringify(meta, null, 2);
  } catch {
    return { ok: false, error: "meta is not serializable" };
  }
  if (Buffer.byteLength(serialized, "utf8") > SESSION_META_MAX_BYTES) {
    return { ok: false, error: `meta exceeds ${SESSION_META_MAX_BYTES} bytes` };
  }
  const p = sessionMetaPath(meta.projectId, meta.marvinSessionId);
  try {
    mkdirSync(dirname(p), { recursive: true });
    const tmp = `${p}.tmp`;
    writeFileSync(tmp, `${serialized}\n`, "utf8");
    renameSync(tmp, p);
    // The async listing may skip stat-ing a long-closed meta; a write in this
    // process (a reopen clears `closedAt`) must never be hidden behind that.
    metaCache().delete(p);
    return { ok: true };
  } catch (err) {
    return { ok: false, error: String((err as Error)?.message ?? err) };
  }
}

/**
 * Create-or-merge. A missing record is created from `seed` (the fields a
 * turn start always knows); an existing one gets `patch` merged over it.
 * `updatedAt` is stamped on every write.
 */
export function upsertSessionMeta(
  projectId: string,
  sessionId: string,
  seed: { workDir: string; tree: SessionTree; posture: SessionPosture },
  patch: Partial<Omit<SessionMeta, "version" | "marvinSessionId" | "projectId" | "createdAt">> = {},
): SessionMeta | null {
  const now = new Date().toISOString();
  const existing = readSessionMeta(projectId, sessionId);
  const next: SessionMeta = existing
    ? { ...existing, ...patch, updatedAt: now }
    : {
        version: 1,
        marvinSessionId: sessionId,
        projectId,
        workDir: seed.workDir,
        createdAt: now,
        updatedAt: now,
        tree: seed.tree,
        posture: seed.posture,
        ...patch,
      };
  const res = writeSessionMeta(next);
  return res.ok ? next : null;
}

/** Patch an existing record only; a missing record is left missing. */
export function updateSessionMeta(
  projectId: string,
  sessionId: string,
  patch: Partial<Omit<SessionMeta, "version" | "marvinSessionId" | "projectId" | "createdAt">>,
): SessionMeta | null {
  const existing = readSessionMeta(projectId, sessionId);
  if (!existing) return null;
  const next: SessionMeta = { ...existing, ...patch, updatedAt: new Date().toISOString() };
  return writeSessionMeta(next).ok ? next : null;
}

export function listSessionMetas(projectId: string): SessionMeta[] {
  if (!isSafeId(projectId)) return [];
  const dir = marvinPaths.sessionsDir(projectId);
  if (!existsSync(dir)) return [];
  const out: SessionMeta[] = [];
  for (const name of readdirSync(dir)) {
    if (!name.endsWith(".meta.json")) continue;
    const sessionId = name.slice(0, -".meta.json".length);
    const meta = readSessionMeta(projectId, sessionId);
    if (meta) out.push(meta);
  }
  return out;
}

// ── Async, cached listing for the watch (2026-12-03 event-loop stall) ──
//
// `GET /api/sessions/watch` is polled by several clients, and each build read
// every `.meta.json` of the project synchronously — 2,707 files on the real
// agri-saas project, all on the event loop, per build per client. With ~10
// tabs the sidecar stopped answering `/api/health` for ~90 s. Same remedy as
// the session list's summaries (ADR-0072): a file whose (mtime, size) has not
// changed cannot hold a different meta, so it is never read again; and the
// reads that remain are async, so they never block the loop.
//
// The cache is pinned on `globalThis`: Next.js can load this module twice
// (instrumentation and a route chunk), and the write path's eviction below
// must reach the copy the watch reads.

interface CachedMeta {
  mtimeMs: number;
  size: number;
  meta: SessionMeta | null;
}

const META_CACHE_KEY = "__marvinSessionMetaCache__";
function metaCache(): Map<string, CachedMeta> {
  const g = globalThis as unknown as Record<string, Map<string, CachedMeta> | undefined>;
  g[META_CACHE_KEY] ??= new Map();
  return g[META_CACHE_KEY];
}

/** Closed sessions older than this are left out of the watch's listing unless asked for. */
export const CLOSED_META_SKIP_MS = 7 * 24 * 3600 * 1000;

const META_READ_CONCURRENCY = 64;

export interface ListSessionMetasAsyncOptions {
  /**
   * A meta already known to be closed longer ago than this is neither
   * stat-ed, read nor returned — unless its id is in `include`. Unset: every
   * meta is returned, exactly like `listSessionMetas`.
   */
  skipClosedOlderThanMs?: number | undefined;
  /** Session ids always checked and returned (when a valid meta exists). */
  include?: Iterable<string> | undefined;
  now?: number | undefined;
}

function closedLongAgo(meta: SessionMeta | null, now: number, ms: number): boolean {
  if (!meta?.closedAt) return false;
  const at = Date.parse(meta.closedAt);
  return Number.isFinite(at) && now - at > ms;
}

/**
 * `listSessionMetas` without blocking the event loop: directory listing, stat
 * and read are async, and a file is re-read only when its (mtime, size)
 * changed. Same validation, same readdir order. The returned metas are shared
 * with the cache: callers must not mutate them.
 */
export async function listSessionMetasAsync(projectId: string, opts: ListSessionMetasAsyncOptions = {}): Promise<SessionMeta[]> {
  if (!isSafeId(projectId)) return [];
  const dir = marvinPaths.sessionsDir(projectId);
  let names: string[];
  try {
    names = await readdir(dir);
  } catch {
    return [];
  }
  const cache = metaCache();
  const now = opts.now ?? Date.now();
  const include = new Set(opts.include ?? []);
  const skipMs = opts.skipClosedOlderThanMs;
  const files = names.filter((n) => n.endsWith(".meta.json"));
  const present = new Set(files.map((n) => join(dir, n)));
  const out: Array<SessionMeta | null> = new Array(files.length).fill(null);

  const one = async (i: number): Promise<void> => {
    const name = files[i]!;
    const sessionId = name.slice(0, -".meta.json".length);
    if (!isSafeId(sessionId)) return;
    const p = join(dir, name);
    const hit = cache.get(p);
    if (hit && skipMs !== undefined && !include.has(sessionId) && closedLongAgo(hit.meta, now, skipMs)) return;
    let st: { mtimeMs: number; size: number };
    try {
      st = await stat(p);
    } catch {
      cache.delete(p);
      return;
    }
    if (hit && hit.mtimeMs === st.mtimeMs && hit.size === st.size) {
      out[i] = hit.meta;
      return;
    }
    let meta: SessionMeta | null = null;
    try {
      meta = parseSessionMeta(await readFile(p, "utf8"));
    } catch {
      meta = null; // vanished between stat and read: same as "no meta"
    }
    cache.set(p, { mtimeMs: st.mtimeMs, size: st.size, meta });
    out[i] = skipMs !== undefined && !include.has(sessionId) && closedLongAgo(meta, now, skipMs) ? null : meta;
  };

  let next = 0;
  const worker = async () => {
    while (next < files.length) await one(next++);
  };
  await Promise.all(Array.from({ length: Math.min(META_READ_CONCURRENCY, files.length) }, worker));

  // A deleted meta must not linger in the cache.
  const prefix = join(dir, "/");
  for (const key of cache.keys()) if (key.startsWith(prefix) && !present.has(key)) cache.delete(key);
  return out.filter((m): m is SessionMeta => m !== null);
}

/** The cwd a session's turns should run in, and whether it is on disk. */
export function resolveSessionCwd(meta: SessionMeta): { cwd: string; present: boolean } {
  if (meta.tree.mode === "worktree") {
    return { cwd: meta.tree.path, present: existsSync(meta.tree.path) };
  }
  return { cwd: meta.workDir, present: existsSync(meta.workDir) };
}

/** Lane entries are repo-relative prefixes: normalised, no `..`, no leading
 *  `/`, deduplicated, capped. `null` when the input is not a usable list. */
export function normaliseLane(lane: unknown): string[] | null {
  if (!Array.isArray(lane)) return null;
  const out: string[] = [];
  for (const raw of lane) {
    if (typeof raw !== "string") continue;
    let s = raw.trim().replace(/\\/g, "/");
    if (!s) continue;
    if (s.startsWith("/")) return null;
    s = posix.normalize(s).replace(/\/+$/, "");
    if (s === "" || s === "." ) {
      s = ".";
    } else if (s === ".." || s.startsWith("../") || s.includes("/../")) {
      return null;
    }
    if (!out.includes(s)) out.push(s);
    if (out.length >= 32) break;
  }
  return out;
}

/** Test seam: the directory a project's metas live in. */
export function sessionMetaDir(projectId: string): string {
  return join(marvinPaths.sessionsDir(projectId));
}
