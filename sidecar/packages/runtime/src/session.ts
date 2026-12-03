/**
 * Session persistence for MARVIN.
 *
 * Each conversation is a JSONL file under
 * `<MARVIN_DATA_DIR>/sessions/<projectId>/<sessionId>.jsonl`. One JSON object
 * per line, append-only. We never edit past turns — if the user forks the
 * conversation, we fork the file (new session id, copy-on-write).
 *
 * The stored events are a superset of what the CLI emits — we record the
 * user's original prompt as a `turn.user` event, every `ClaudeStreamEvent`
 * from the CLI (so tool calls + results are preserved), and a
 * `turn.completed` event with aggregated totals.
 */

import { appendFileSync, chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import type { ClaudeStreamEvent, TokenUsage } from "./claude-cli";
import { marvinPaths } from "./paths";

/** ADR-0127 §5 — what a supervisor-authored message carries beside its text (brief §10.7). */
export interface SupervisorMessageTag {
  /** `first-message` — the opening message of a tab the user confirmed from the inbox (ADR-0127 §4 item 7). */
  kind: "nudge" | "instruction" | "first-message";
  ledgerId: string | null;
  grounds: Array<{ kind: string; ref: string; provenance: string }>;
  /** The user edited the first message before opening the tab (brief open decision 2: it stays the supervisor's). */
  editedByUser?: boolean;
}

export type SessionTurn =
  | {
      type: "turn.user";
      at: string;
      message: string;
      /** ADR-0127 §5 — absent means the user. A supervisor message is never rendered as the user's. */
      author?: "user" | "supervisor";
      supervisor?: SupervisorMessageTag;
    }
  | {
      /**
       * Turn-start event recorded once per turn. Carries the model
       * routing + permission posture in effect at dispatch so the
       * transcript replay can reconstruct what was running.
       *
       * Audit finding #27 — previously the chat route logged this via
       * `as unknown as "turn.user"`; the cast is gone now that the
       * union admits the shape.
       */
      type: "turn.started";
      at: string;
      marvinSessionId: string;
      projectId: string;
      model: string;
      advisorModel: string | null;
      runtimeMode: "opus" | "advisor";
      personality: "marvin" | "neutral" | "ultron";
      permissionStrategy: "auto" | "gated" | "full";
      turnId: string;
      /** ADR-0107 — the checkout this turn ran in (a session worktree or the
       *  project root) and the tree mode. Optional: pre-0107 records have neither. */
      cwd?: string;
      tree?: { mode: "worktree"; slug: string; path: string; branch: string; base: string; baseRef?: string }
        | { mode: "shared"; lane?: string[] };
      /** ADR-0127 §9 — the autonomy mode the turn ran in. Optional: older records lack it. */
      mode?: "agent" | "ask" | "plan";
      /** ADR-0127 §9 — fields the posture route held over what the client posted, and who set them. */
      postureHeld?: { model?: string; thinkingMode?: string; permissionStrategy?: "auto" | "gated" | "full"; mode?: "agent" | "ask" | "plan" };
      postureSource?: "user" | "supervisor";
      /** ADR-0127 §5 — who started the turn; absent means the user. */
      author?: "user" | "supervisor";
    }
  | {
      /** ADR-0127 §5 — the supervisor touched this turn; §4 acts in it are the user's alone from here. */
      type: "turn.supervisor-touched";
      at: string;
      turnId: string;
      by: "message" | "answer" | "confirm";
    }
  | { type: "cli.event"; at: string; event: ClaudeStreamEvent | Record<string, unknown> }
  | {
      type: "turn.completed";
      at: string;
      durationMs: number | null;
      costUsd: number | null;
      tokenUsage: TokenUsage | null;
      sessionId: string | null;
    }
  | {
      type: "turn.error";
      at: string;
      error: string;
      /** ADR-0107 — appended at sidecar boot for a turn that was cut off by a
       *  crash or restart (no terminal record followed its `turn.started`). */
      interrupted?: true;
      code?: string;
    }
  | {
      type: "confirm.request";
      at: string;
      payload: {
        turnId: string;
        toolUseId: string;
        toolName: string;
        input: Record<string, unknown>;
        reason: string;
        title?: string;
        description?: string;
        displayName?: string;
      };
    }
  | {
      type: "confirm.decision";
      at: string;
      turnId: string;
      toolUseId: string;
      decision: "allow" | "deny";
      message?: string;
      /** ADR-0127 — who answered. Absent on records written before the field. */
      answeredBy?: "user" | "supervisor";
      /** ADR-0127 §5 — what a supervisor answer rested on, and its ledger line. */
      grounds?: Array<{ kind: string; ref: string; provenance: string }>;
      ledgerId?: string;
    }
  /**
   * An implementer subagent finished and left a branch behind (ADR-0103).
   * Persisted rather than merely streamed: whether the user ever heard that
   * a branch was ready used to depend on the model remembering to mention
   * it, and a reload lost even that.
   */
  | {
      type: "worktree.finished";
      at: string;
      payload: {
        slug: string;
        branch: string;
        state: string;
        commits: number;
        filesChanged: number;
        base: string;
        task: string;
        reclaimed: boolean;
      };
    };

export interface SessionRecord {
  sessionId: string;
  projectId: string;
  /** JSONL turns in order. */
  turns: SessionTurn[];
}

function ensureDir(path: string): void {
  if (!existsSync(path)) {
    mkdirSync(path, { recursive: true });
    // Tighten dir mode to 0700. Audit 🟠 #7: ~/.marvin/sessions/
    // contains every chat turn including tool I/O — secret-file
    // reads, `printenv` output, etc. World-readable session dirs
    // are a real exfiltration surface on shared Macs + iCloud
    // Drive sync. chmod is best-effort (some filesystems don't
    // honour mode bits; we don't fail the write if it doesn't
    // stick).
    try {
      chmodSync(path, 0o700);
    } catch {
      /* non-fatal */
    }
  }
}

/**
 * Regex patterns for known secret shapes. Best-effort, not
 * defence-in-depth — a regex pass can't reliably detect every
 * possible secret, and the right defence against persisted secrets
 * is "don't read .env-like files in MARVIN sessions." But this
 * catches the common cases (Anthropic key shapes, AWS access keys,
 * GitHub PATs, Slack tokens, JWTs) when they slip into a tool
 * input/result and would otherwise land verbatim in the JSONL.
 *
 * Each pattern replaces the secret with the same `[REDACTED]` token
 * so the structure of the payload is preserved (length will change,
 * but that's acceptable — the JSONL is for replay, not byte-exact
 * reconstruction).
 */
const SECRET_PATTERNS: RegExp[] = [
  // Anthropic API keys (live + console)
  /sk-ant-[a-zA-Z0-9_-]{20,}/g,
  // Generic Stripe-style keys
  /sk_live_[a-zA-Z0-9]{20,}/g,
  /sk_test_[a-zA-Z0-9]{20,}/g,
  /pk_live_[a-zA-Z0-9]{20,}/g,
  // GitHub personal access tokens
  /ghp_[a-zA-Z0-9]{30,}/g,
  /gho_[a-zA-Z0-9]{30,}/g,
  /ghu_[a-zA-Z0-9]{30,}/g,
  /ghs_[a-zA-Z0-9]{30,}/g,
  /ghr_[a-zA-Z0-9]{30,}/g,
  // AWS access key IDs (always 20 chars, AKIA/ASIA prefix)
  /\bA[KS]IA[A-Z0-9]{16}\b/g,
  // Slack bot/user tokens
  /xox[abprs]-[a-zA-Z0-9-]{10,}/g,
  // JWT (header.payload.signature, all base64url)
  /\beyJ[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]{6,}\b/g,
  // PEM private key blobs (multi-line; the BEGIN line alone is enough
  // signal that secrets follow, and downstream readers will see
  // [REDACTED] mid-block).
  /-----BEGIN [A-Z ]*PRIVATE KEY-----/g,
];

/** ADR-0127 §6 — a supervisor `send` / `answer` carrying a secret-shaped string is refused. Same patterns as the redactor: one list. */
export function containsSecretShape(s: string): boolean {
  return SECRET_PATTERNS.some((p) => new RegExp(p.source, p.flags.replace("g", "")).test(s));
}

function redactSecrets(s: string): string {
  let out = s;
  for (const pat of SECRET_PATTERNS) {
    out = out.replace(pat, "[REDACTED]");
  }
  return out;
}

/**
 * Walk a JSON-shaped value and run `redactSecrets` over every
 * string field. Preserves the structure (keys, nested objects,
 * arrays) so downstream JSONL replay still understands the payload —
 * only the string leaves change.
 */
function redactDeep(value: unknown): unknown {
  if (typeof value === "string") return redactSecrets(value);
  if (Array.isArray(value)) return value.map(redactDeep);
  if (value !== null && typeof value === "object") {
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
      out[k] = redactDeep(v);
    }
    return out;
  }
  return value;
}

/**
 * Replace a lone UTF-16 surrogate escape in serialised JSON with U+FFFD.
 *
 * `JSON.stringify` is well-formed since Node 12: a paired surrogate is written
 * as the literal character, an UNPAIRED one as a `\uXXXX` escape — so on the
 * serialised text an escaped surrogate IS a lone surrogate. Swift's
 * `JSONDecoder` rejects the entire document over one of them (session
 * `8927baf0`, 2026-09-03: "Invalid unicode scalar value '0xde4f' … column
 * 233434" and the app could not hydrate the session at all). Applied on
 * write, so no new transcript can carry one, and on read, so an existing one
 * still loads. The even-backslash lookbehind keeps a literal `\\ud83d` in
 * someone's content alone.
 */
export function scrubLoneSurrogates(json: string): string {
  return json.replace(/(?<!\\)((?:\\\\)*)\\u[dD][89a-fA-F][0-9a-fA-F]{2}/g, "$1\\ufffd");
}

/** Append one event. Guarantees the parent dir exists. Synchronous on purpose
 *  — these are tiny writes and we want ordering. Persisted payload is
 *  passed through a secret-pattern redactor (audit 🟠 #7) so secrets
 *  that slip into tool I/O don't end up world-readable on disk. */
export function appendSessionTurn(
  projectId: string,
  sessionId: string,
  turn: SessionTurn,
): void {
  const path = marvinPaths.sessionFile(projectId, sessionId);
  const dir = dirname(path);
  ensureDir(dir);
  const isFirstWrite = !existsSync(path);
  const redacted = redactDeep(turn) as SessionTurn;
  appendFileSync(path, `${scrubLoneSurrogates(JSON.stringify(redacted))}\n`, "utf-8");
  if (isFirstWrite) {
    // Match the directory's 0700 with the file's 0600. Same
    // best-effort contract — non-fatal if the underlying filesystem
    // doesn't honour mode bits.
    try {
      chmodSync(path, 0o600);
    } catch {
      /* non-fatal */
    }
  }
}

/**
 * Load only the LAST `tail` turns of a transcript, plus the true turn count.
 *
 * `loadSession` reads the file as UTF-8 and `JSON.parse`s every line, which
 * the tail-capped hydrate then throws almost all of away. Measured on a real
 * 122 MB / 36,356-turn transcript (2026-09-09):
 *
 * | path | cost |
 * |---|---|
 * | `loadSession` — utf-8 read + parse all 36,356 lines | **528 ms** |
 * | this — buffer read, count newlines, parse the last 200 | **105 ms** |
 *
 * The saving is mostly the UTF-8 decode of 122 MB into a JS string (251 ms of
 * it) and the 36,156 `JSON.parse` calls whose results are discarded. Reading
 * into a Buffer and slicing from the last newline avoids both. The newline
 * count is kept because the client needs the true total to offer "show
 * earlier"; counting bytes is 85 ms against the 273 ms the parse costs.
 *
 * Returns `null` when the file doesn't exist, so callers branch the same way
 * they do on `loadSession`.
 */
/** Graph and file-read tool calls in a whole transcript — the status bar's
 *  `graph N · reads M` chip. Main session and subagents alike. */
export interface SessionToolCounts {
  graphCalls: number;
  graphSummaryCalls: number;
  fileReadCalls: number;
}

/**
 * Count tool_use names over the raw JSONL, without parsing it. A transcript
 * line is compact `JSON.stringify` output, so a call's name appears as
 * `"name":"<tool>"`; the same text quoted inside a tool input is escaped
 * (`\"name\":\"…`) and never matches. Pinned against a full parse on four real
 * agri-saas transcripts (14/15, 97/119, 20/55, 12/11 — identical).
 *
 * Whole file, because the client rebuilds a tab from its last 200 lines and
 * counted only those: 3 graph calls on a session that had made 14, below the
 * chip's 5-call threshold, so after a relaunch the chip vanished (2026-10-01).
 */
export function countToolUse(raw: string): SessionToolCounts {
  const count = (re: RegExp) => raw.match(re)?.length ?? 0;
  return {
    graphCalls: count(/"name":"mcp__marvin-graph__/g),
    graphSummaryCalls: count(/"name":"mcp__marvin-graph__graph_summary"/g),
    fileReadCalls: count(/"name":"(?:Read|Grep|Glob)"/g),
  };
}

/** `countToolUse` for one session on disk; zeros when it does not exist. */
export function sessionToolCounts(projectId: string, sessionId: string): SessionToolCounts {
  const path = marvinPaths.sessionFile(projectId, sessionId);
  if (!existsSync(path)) return { graphCalls: 0, graphSummaryCalls: 0, fileReadCalls: 0 };
  return countToolUse(readFileSync(path, "utf-8"));
}

export function loadSessionTail(
  projectId: string,
  sessionId: string,
  tail: number,
): { record: SessionRecord; totalTurns: number; truncated: boolean; toolCounts: SessionToolCounts } | null {
  const path = marvinPaths.sessionFile(projectId, sessionId);
  if (!existsSync(path)) return null;
  const buf = readFileSync(path);

  // Total lines, so the client can say how much history is behind the tail.
  // A trailing newline does not open a line, so only count what precedes one.
  let totalTurns = 0;
  for (let i = 0; i < buf.length; i += 1) {
    if (buf[i] === 0x0a) totalTurns += 1;
  }
  if (buf.length > 0 && buf[buf.length - 1] !== 0x0a) totalTurns += 1;

  // Walk back over `tail` newlines. Each newline OPENS the line after it, so
  // the n-th one going backwards is the start of the n-th line from the end.
  // The file's own trailing newline terminates the last line rather than
  // opening one, so the search starts before it.
  let searchEnd = buf.length;
  if (searchEnd > 0 && buf[searchEnd - 1] === 0x0a) searchEnd -= 1;
  let from = 0;
  let found = 0;
  let pos = searchEnd;
  while (pos > 0) {
    const prev = buf.lastIndexOf(0x0a, pos - 1);
    if (prev < 0) break; // fewer lines than asked for: the whole file is the tail
    found += 1;
    if (found === tail) {
      from = prev + 1;
      break;
    }
    pos = prev;
  }

  const turns: SessionTurn[] = [];
  for (const line of buf.subarray(from).toString("utf-8").split("\n")) {
    const t = line.trim();
    if (!t) continue;
    try {
      turns.push(JSON.parse(scrubLoneSurrogates(t)) as SessionTurn);
    } catch {
      // skip malformed line
    }
  }
  return {
    record: { sessionId, projectId, turns },
    totalTurns,
    truncated: totalTurns > turns.length,
    toolCounts: countToolUse(buf.toString("utf-8")),
  };
}

/** Load a session transcript from disk. Returns `null` when the file doesn't exist. */
export function loadSession(
  projectId: string,
  sessionId: string,
): SessionRecord | null {
  const path = marvinPaths.sessionFile(projectId, sessionId);
  if (!existsSync(path)) return null;
  const raw = readFileSync(path, "utf-8");
  const turns: SessionTurn[] = [];
  for (const line of raw.split("\n")) {
    const t = line.trim();
    if (!t) continue;
    try {
      turns.push(JSON.parse(scrubLoneSurrogates(t)) as SessionTurn);
    } catch {
      // skip malformed line
    }
  }
  return { sessionId, projectId, turns };
}

/**
 * Find the last SDK session id recorded in a MARVIN session's transcript.
 *
 * Two distinct ids exist in MARVIN:
 *   - `marvinSessionId` — the JSONL filename, the transcript identity.
 *   - `sessionId` (SDK) — the Claude Agent SDK's internal session id, what
 *     `runAgent` needs as `resume` so the agent keeps its context across turns.
 *
 * The client only tracks `marvinSessionId`; the SDK's id is captured into
 * `turn.completed.sessionId` after each turn but never round-tripped to the
 * client. Without this lookup the SDK has no way to resume — every turn looks
 * like a fresh conversation to the model. /api/chat calls this to translate
 * `marvinSessionId → resume sessionId` automatically.
 *
 * Cached in-process: once a turn completes we know the SDK id and stash it,
 * so subsequent turns in the same session don't re-read the JSONL (a 123 MB
 * outlier in the wild was costing ~300 ms per /api/chat). Falls back to a
 * disk scan on cache miss (cold start, sidecar restart, unfamiliar session).
 *
 * Returns `null` for unknown sessions or transcripts whose turns all completed
 * with `sessionId: null` (rare — usually means the SDK errored before init).
 *
 * ## A turn that never completed still has an SDK session (2026-09-01)
 *
 * `turn.completed` is written when a turn ENDS. A turn that was killed
 * mid-flight — the app crashed, the process was signalled — never writes one,
 * so the scan used to walk straight past it into the previous turn, or off the
 * top of the file. The next message then resumed nothing and started a fresh
 * SDK conversation with none of the killed turn's context.
 *
 * Measured on `a7382d02` after the ADR-0062 crash of 2026-09-01: the killed
 * turn's 67 `cli.event`s all carried SDK session `7a83431d…`, the transcript
 * had no `turn.completed` for it, and the user's next message opened
 * `42eef37c…` instead. Two SDK ids in one transcript, an hour of context
 * dropped.
 *
 * So the scan also accepts a `cli.event` carrying the SDK's own `session_id`.
 * Reverse order means whichever marker is newest wins, and resuming a session
 * whose turn was interrupted is precisely what `claude --resume` does after a
 * crash — the SDK keeps its own transcript, and it is still there.
 */
const sdkSessionIdCache = new Map<string, string>();
const cacheKey = (projectId: string, marvinSessionId: string) =>
  `${projectId}::${marvinSessionId}`;

/**
 * LRU bound on the cache above. It had none: every session resumed in the
 * process kept its entry for the process's life (2026-12-03 heap audit; a real
 * project has 5,000+ sessions). Entries are small, so this is hygiene rather
 * than the OOM's cause; an evicted session pays one transcript scan again.
 */
export const SDK_SESSION_ID_CACHE_MAX = 512;

function cacheSdkSessionId(key: string, sdkSessionId: string): void {
  sdkSessionIdCache.delete(key);
  sdkSessionIdCache.set(key, sdkSessionId);
  while (sdkSessionIdCache.size > SDK_SESSION_ID_CACHE_MAX) {
    const oldest = sdkSessionIdCache.keys().next().value;
    if (oldest === undefined) break;
    sdkSessionIdCache.delete(oldest);
  }
}

/** Test seam. */
export function __sdkSessionIdCacheSizeForTests(): number {
  return sdkSessionIdCache.size;
}

export function lastSdkSessionId(
  projectId: string,
  marvinSessionId: string,
): string | null {
  const key = cacheKey(projectId, marvinSessionId);
  const cached = sdkSessionIdCache.get(key);
  if (cached) {
    cacheSdkSessionId(key, cached); // refresh recency
    return cached;
  }
  const path = marvinPaths.sessionFile(projectId, marvinSessionId);
  if (!existsSync(path)) return null;
  const raw = readFileSync(path, "utf-8");
  const lines = raw.split("\n");
  // Reverse scan — the newest marker wins, whether it is a completed turn or
  // a live event from a turn that never finished. Reading the whole file is
  // cheap for typical sessions; the cache shields the 100+ MB outliers from
  // re-reading on every turn.
  for (let i = lines.length - 1; i >= 0; i--) {
    const line = lines[i];
    if (!line) continue;
    const t = line.trim();
    if (!t) continue;
    try {
      const turn = JSON.parse(t) as SessionTurn;
      if (turn.type === "turn.completed" && turn.sessionId) {
        cacheSdkSessionId(key, turn.sessionId);
        return turn.sessionId;
      }
      if (turn.type === "cli.event") {
        const id = sdkSessionIdOfEvent(turn.event);
        if (id) {
          cacheSdkSessionId(key, id);
          return id;
        }
      }
    } catch {
      // skip malformed line
    }
  }
  return null;
}

/**
 * The SDK stamps its `session_id` on every stream event, including the
 * `system/init` that opens a turn. Read it defensively — the union admits
 * `Record<string, unknown>` for events the typed shape doesn't cover, and a
 * malformed value must not be handed back as a resume id.
 */
function sdkSessionIdOfEvent(event: unknown): string | null {
  if (!event || typeof event !== "object") return null;
  const id = (event as { session_id?: unknown }).session_id;
  return typeof id === "string" && id.length > 0 ? id : null;
}

/**
 * Eagerly populate the SDK-id cache from a freshly-completed turn. /api/chat
 * calls this after `runAgent` returns so the next turn never has to scan
 * the JSONL — and so a turn that never went through `lastSdkSessionId` (e.g.
 * the very first turn of a session) still primes the cache.
 */
export function rememberSdkSessionId(
  projectId: string,
  marvinSessionId: string,
  sdkSessionId: string,
): void {
  if (!sdkSessionId) return;
  cacheSdkSessionId(cacheKey(projectId, marvinSessionId), sdkSessionId);
}

/** List sessions for a project, newest first (by mtime of the .jsonl). */
export function listSessions(projectId: string): Array<{
  sessionId: string;
  updatedAt: string;
  bytes: number;
}> {
  const dir = marvinPaths.sessionsDir(projectId);
  if (!existsSync(dir)) return [];
  const out: Array<{ sessionId: string; updatedAt: string; bytes: number; mtime: number }> = [];
  for (const name of readdirSync(dir)) {
    if (!name.endsWith(".jsonl")) continue;
    try {
      const full = `${dir}/${name}`;
      const st = statSync(full);
      out.push({
        sessionId: name.replace(/\.jsonl$/, ""),
        updatedAt: new Date(st.mtimeMs).toISOString(),
        bytes: st.size,
        mtime: st.mtimeMs,
      });
    } catch {
      /* skip */
    }
  }
  return out
    .sort((a, b) => b.mtime - a.mtime)
    .map(({ sessionId, updatedAt, bytes }) => ({ sessionId, updatedAt, bytes }));
}

// ── Cheap session summaries for the picker (ADR-0072) ──────────────────

/**
 * Per-session preview data for the history list.
 *
 * `GET /api/sessions` used to build this by calling `loadSession` on every
 * transcript — a full `JSON.parse` of every line of every file. On a project
 * with 347 sessions / 2.6 GB that measured **23 seconds**, which is long
 * enough that the client's fetch is cancelled and restarted (by a SwiftUI
 * rebuild re-firing `.onAppear`) before it can ever complete. The list then
 * stays empty forever, and because `autoHydrate` gates hydration on the list,
 * the whole chat renders blank even though the transcript itself loads in
 * ~96 ms. See ADR-0072.
 *
 * Two changes make it cheap:
 *
 *  1. **No JSON parsing for the count.** `turnCount` is the number of
 *     `turn.user` records, which is a byte-level substring count — no
 *     allocation per line, no object graph. Only the ONE line holding the
 *     first user message is parsed.
 *  2. **Cache keyed on (mtime, size).** A transcript that hasn't changed
 *     cannot have a different summary. Since sessions are append-only and
 *     all but the active one are immutable, near every entry is a cache hit
 *     after the first pass — including across restarts, because the cache is
 *     persisted next to the transcripts.
 */
export interface SessionSummaryData {
  firstUserMessage: string | null;
  turnCount: number;
}

interface CachedSummary extends SessionSummaryData {
  mtimeMs: number;
  bytes: number;
}

/** Marker we count to derive `turnCount` without parsing. Kept in lockstep
 *  with the `turn.user` record written by `appendTurn` — the test pins that
 *  a real transcript's scan count equals the parsed count. */
const USER_TURN_MARKER = '"type":"turn.user"';

/** Bytes of the file head scanned for the first user message. The first
 *  `turn.user` is the opening record of a transcript, so this is generous;
 *  a transcript whose head somehow holds no user turn just gets a null
 *  preview rather than paying a full read. */
const HEAD_SCAN_BYTES = 256 * 1024;

function summaryCachePath(projectId: string): string {
  return `${marvinPaths.sessionsDir(projectId)}/.summaries.json`;
}

function readSummaryCache(projectId: string): Record<string, CachedSummary> {
  try {
    const raw = readFileSync(summaryCachePath(projectId), "utf-8");
    const parsed = JSON.parse(raw) as Record<string, CachedSummary>;
    return parsed && typeof parsed === "object" ? parsed : {};
  } catch {
    return {};
  }
}

function writeSummaryCache(
  projectId: string,
  cache: Record<string, CachedSummary>,
): void {
  try {
    const p = summaryCachePath(projectId);
    mkdirSync(dirname(p), { recursive: true });
    writeFileSync(p, JSON.stringify(cache), "utf-8");
  } catch {
    /* the cache is an optimisation — a failure must not fail the listing */
  }
}

/**
 * Compute one session's summary by scanning rather than parsing.
 * Exported for tests.
 */
export function scanSessionSummary(path: string): SessionSummaryData {
  let firstUserMessage: string | null = null;
  let turnCount = 0;
  try {
    const buf = readFileSync(path);
    // Count markers over the raw bytes. `indexOf` on a Buffer walks memory
    // without materialising strings, which is what makes this ~2 orders of
    // magnitude cheaper than JSON.parse per line.
    let idx = buf.indexOf(USER_TURN_MARKER, 0, "utf-8");
    while (idx !== -1) {
      turnCount += 1;
      idx = buf.indexOf(USER_TURN_MARKER, idx + USER_TURN_MARKER.length, "utf-8");
    }
    // Parse only the first user-turn line, from a bounded head slice.
    const head = buf.subarray(0, HEAD_SCAN_BYTES).toString("utf-8");
    for (const line of head.split("\n")) {
      if (!line.includes(USER_TURN_MARKER)) continue;
      try {
        const rec = JSON.parse(line) as { message?: unknown };
        if (typeof rec.message === "string") {
          firstUserMessage = rec.message.slice(0, 120);
        }
      } catch {
        // A truncated final line in the head slice is expected — the next
        // matching line (if any) still gets a chance.
        continue;
      }
      break;
    }
  } catch {
    /* unreadable → empty summary, same as the old loadSession(null) path */
  }
  return { firstUserMessage, turnCount };
}

/**
 * Summaries for every session in a project, newest first — the read model
 * behind `GET /api/sessions`. Cache hits cost a `statSync`; misses cost one
 * buffer scan of that transcript alone.
 */
export function listSessionSummaries(projectId: string): Array<{
  sessionId: string;
  updatedAt: string;
  bytes: number;
  firstUserMessage: string | null;
  turnCount: number;
}> {
  const base = listSessions(projectId);
  const cache = readSummaryCache(projectId);
  const next: Record<string, CachedSummary> = {};
  let dirty = false;

  const out = base.map((s) => {
    const path = marvinPaths.sessionFile(projectId, s.sessionId);
    const mtimeMs = new Date(s.updatedAt).getTime();
    const hit = cache[s.sessionId];
    // Size AND mtime must both match. Size alone would miss an in-place
    // rewrite; mtime alone is coarse on some filesystems.
    const fresh = hit && hit.mtimeMs === mtimeMs && hit.bytes === s.bytes;
    const summary: SessionSummaryData = fresh
      ? { firstUserMessage: hit.firstUserMessage, turnCount: hit.turnCount }
      : scanSessionSummary(path);
    if (!fresh) dirty = true;
    next[s.sessionId] = { ...summary, mtimeMs, bytes: s.bytes };
    return {
      sessionId: s.sessionId,
      updatedAt: s.updatedAt,
      bytes: s.bytes,
      firstUserMessage: summary.firstUserMessage,
      turnCount: summary.turnCount,
    };
  });

  // Rewrite when anything was recomputed OR when sessions disappeared, so a
  // deleted transcript's entry doesn't linger forever.
  if (dirty || Object.keys(cache).length !== Object.keys(next).length) {
    writeSummaryCache(projectId, next);
  }
  return out;
}
