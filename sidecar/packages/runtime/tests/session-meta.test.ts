// ADR-0107 — per-session meta beside the transcript. Pins the store's
// contract the same way plan-state.test.ts does: identity hygiene, atomic
// round-trip, corrupt file reads as "nothing stored", create-or-merge
// semantics, cwd resolution for both tree modes, and lane normalisation.

import { mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

import { afterAll, beforeAll, describe, expect, it } from "vitest";

import {
  CLOSED_META_SKIP_MS,
  listSessionMetas,
  listSessionMetasAsync,
  normaliseLane,
  readSessionMeta,
  resolveSessionCwd,
  type SessionMeta,
  sessionMetaPath,
  updateSessionMeta,
  upsertSessionMeta,
  writeSessionMeta,
} from "../src/session-meta";

let dataDir: string;
let workDir: string;

beforeAll(() => {
  dataDir = mkdtempSync(path.join(tmpdir(), "marvin-session-meta-"));
  workDir = mkdtempSync(path.join(tmpdir(), "marvin-session-meta-proj-"));
  process.env.MARVIN_DATA_DIR = dataDir;
});

afterAll(() => {
  delete process.env.MARVIN_DATA_DIR;
  rmSync(dataDir, { recursive: true, force: true });
  rmSync(workDir, { recursive: true, force: true });
});

const posture = {
  model: "claude-sonnet-5",
  advisorModel: null,
  personality: "ultron" as const,
  permissionStrategy: "auto" as const,
  thinkingMode: "high",
};

function meta(id: string, extra: Partial<SessionMeta> = {}): SessionMeta {
  return {
    version: 1,
    marvinSessionId: id,
    projectId: "proj",
    workDir,
    createdAt: "2026-09-09T00:00:00.000Z",
    updatedAt: "2026-09-09T00:00:00.000Z",
    tree: { mode: "shared" },
    posture,
    ...extra,
  };
}

describe("session meta — store contract", () => {
  it("round-trips a record beside the transcript", () => {
    const m = meta("s1");
    expect(writeSessionMeta(m)).toEqual({ ok: true });
    expect(sessionMetaPath("proj", "s1")).toBe(path.join(dataDir, "sessions", "proj", "s1.meta.json"));
    expect(readSessionMeta("proj", "s1")).toEqual(m);
    // No torn temp file left behind.
    expect(() => readFileSync(`${sessionMetaPath("proj", "s1")}.tmp`)).toThrow();
  });

  it("rejects ids that could escape the sessions directory", () => {
    expect(writeSessionMeta(meta("../evil")).ok).toBe(false);
    expect(writeSessionMeta(meta("a/b")).ok).toBe(false);
    expect(readSessionMeta("proj", "../evil")).toBeNull();
  });

  it("a corrupt file reads as nothing stored", () => {
    mkdirSync(path.dirname(sessionMetaPath("proj", "bad")), { recursive: true });
    writeFileSync(sessionMetaPath("proj", "bad"), "{not json", "utf8");
    expect(readSessionMeta("proj", "bad")).toBeNull();
    writeFileSync(sessionMetaPath("proj", "old"), JSON.stringify({ version: 0 }), "utf8");
    expect(readSessionMeta("proj", "old")).toBeNull();
  });

  it("upsert creates from the seed, then merges patches over the record", () => {
    const created = upsertSessionMeta("proj", "s2", { workDir, tree: { mode: "shared" }, posture });
    expect(created?.tree).toEqual({ mode: "shared" });
    expect(created?.createdAt).toBe(created?.updatedAt);
    const patched = upsertSessionMeta(
      "proj",
      "s2",
      { workDir: "/elsewhere", tree: { mode: "shared", lane: ["x"] }, posture },
      { title: "Renamed", lastTurn: { turnId: "t1", startedAt: "2026-09-09T01:00:00.000Z" } },
    );
    // Seed is ignored once the record exists; only the patch lands.
    expect(patched?.workDir).toBe(workDir);
    expect(patched?.tree).toEqual({ mode: "shared" });
    expect(patched?.title).toBe("Renamed");
    expect(patched?.lastTurn?.turnId).toBe("t1");
    expect(patched?.createdAt).toBe(created?.createdAt);
  });

  it("update patches an existing record and leaves a missing one missing", () => {
    expect(updateSessionMeta("proj", "nope", { title: "x" })).toBeNull();
    const m = updateSessionMeta("proj", "s2", { closedAt: "2026-09-09T02:00:00.000Z" });
    expect(m?.closedAt).toBe("2026-09-09T02:00:00.000Z");
    expect(m?.title).toBe("Renamed");
  });

  it("lists every meta of a project and nothing else", () => {
    const ids = listSessionMetas("proj").map((m) => m.marvinSessionId).sort();
    expect(ids).toEqual(["s1", "s2"]);
    expect(listSessionMetas("other")).toEqual([]);
  });
});

describe("resolveSessionCwd", () => {
  it("shared → the project root", () => {
    expect(resolveSessionCwd(meta("a"))).toEqual({ cwd: workDir, present: true });
  });
  it("worktree → the worktree path, present only when it is on disk", () => {
    const wt = path.join(workDir, ".marvin", "worktrees", "tab-x");
    const m = meta("b", { tree: { mode: "worktree", slug: "x", path: wt, branch: "marvin/tab/x", base: "abc" } });
    expect(resolveSessionCwd(m)).toEqual({ cwd: wt, present: false });
    mkdirSync(wt, { recursive: true });
    expect(resolveSessionCwd(m).present).toBe(true);
  });
});

describe("normaliseLane", () => {
  it("normalises, dedupes and caps", () => {
    expect(normaliseLane(["src/api/", "src/api", "./docs", "docs\\guides"])).toEqual(["src/api", "docs", "docs/guides"]);
    expect(normaliseLane(Array.from({ length: 40 }, (_, i) => `p${i}`))?.length).toBe(32);
  });
  it("rejects absolute and escaping entries", () => {
    expect(normaliseLane(["/etc"])).toBeNull();
    expect(normaliseLane(["../x"])).toBeNull();
    expect(normaliseLane(["a/../../b"])).toBeNull();
  });
  it("the root lane is '.'", () => {
    expect(normaliseLane(["."])).toEqual(["."]);
    expect(normaliseLane("nope")).toBeNull();
    expect(normaliseLane([42, "  "])).toEqual([]);
  });
});

// 2026-12-03 event-loop stall — the watch read every meta synchronously per
// build (2,707 files on a real project). The async listing reads a file again
// only when its (mtime, size) changed. Each test pins the mtime to a whole
// second so "unchanged" is exact.
describe("listSessionMetasAsync", () => {
  const P = "async-proj";
  const T = 1_800_000_000; // a fixed mtime, in seconds
  const pin = (id: string, seconds = T) => utimesSync(sessionMetaPath(P, id), seconds, seconds);
  const sameSizeRewrite = (id: string, title: string) => {
    const p = sessionMetaPath(P, id);
    const before = statSync(p).size;
    const m = JSON.parse(readFileSync(p, "utf8")) as SessionMeta;
    writeFileSync(p, `${JSON.stringify({ ...m, projectId: P, title }, null, 2)}\n`);
    expect(statSync(p).size).toBe(before);
  };

  it("returns what the synchronous listing returns, in the same order", async () => {
    for (const id of ["s1", "s2", "s3"]) writeSessionMeta({ ...meta(id), projectId: P, title: "aaaa" });
    writeFileSync(sessionMetaPath(P, "broken"), "{ nope");
    const sync = listSessionMetas(P);
    expect(await listSessionMetasAsync(P)).toEqual(sync);
    expect(sync.map((m) => m.marvinSessionId).sort()).toEqual(["s1", "s2", "s3"]);
    expect(await listSessionMetasAsync("../etc")).toEqual([]);
    expect(await listSessionMetasAsync("no-such-project")).toEqual([]);
  });

  it("a cache hit does not re-read: an unchanged (mtime, size) serves the cached meta", async () => {
    pin("s1");
    expect((await listSessionMetasAsync(P)).find((m) => m.marvinSessionId === "s1")?.title).toBe("aaaa");
    // Same size, same mtime, different bytes: only a re-read could see "bbbb".
    sameSizeRewrite("s1", "bbbb");
    pin("s1");
    expect((await listSessionMetasAsync(P)).find((m) => m.marvinSessionId === "s1")?.title).toBe("aaaa");
  });

  it("a changed file is re-read", async () => {
    pin("s1", T + 1);
    expect((await listSessionMetasAsync(P)).find((m) => m.marvinSessionId === "s1")?.title).toBe("bbbb");
    // A write through the store is seen at once, whatever the clock says.
    updateSessionMeta(P, "s2", { title: "cccc" });
    expect((await listSessionMetasAsync(P)).find((m) => m.marvinSessionId === "s2")?.title).toBe("cccc");
    // A deleted meta is gone from the listing.
    rmSync(sessionMetaPath(P, "s3"));
    expect((await listSessionMetasAsync(P)).map((m) => m.marvinSessionId).sort()).toEqual(["s1", "s2"]);
  });

  it("skips a meta closed longer ago than the window unless asked for; a reopen is seen at once", async () => {
    const now = Date.parse("2026-12-03T12:00:00.000Z");
    const old = new Date(now - CLOSED_META_SKIP_MS - 60_000).toISOString();
    const recent = new Date(now - 60_000).toISOString();
    writeSessionMeta({ ...meta("old-closed"), projectId: P, closedAt: old });
    writeSessionMeta({ ...meta("new-closed"), projectId: P, closedAt: recent });
    const opts = { skipClosedOlderThanMs: CLOSED_META_SKIP_MS, now };
    const ids = async (o: Parameters<typeof listSessionMetasAsync>[1]) =>
      (await listSessionMetasAsync(P, o)).map((m) => m.marvinSessionId).sort();
    expect(await ids(opts)).toEqual(["new-closed", "s1", "s2"]);
    expect(await ids({ ...opts, include: ["old-closed"] })).toEqual(["new-closed", "old-closed", "s1", "s2"]);
    expect(await ids({})).toEqual(["new-closed", "old-closed", "s1", "s2"]);
    updateSessionMeta(P, "old-closed", { closedAt: undefined });
    expect(await ids(opts)).toEqual(["new-closed", "old-closed", "s1", "s2"]);
  });
});
