import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

import { afterEach, beforeEach, describe, expect, it } from "vitest";

import {
  __sdkSessionIdCacheSizeForTests,
  lastSdkSessionId,
  rememberSdkSessionId,
  SDK_SESSION_ID_CACHE_MAX,
} from "../src/session";

// 2026-12-03 heap audit: the resume-id cache kept one entry per session ever
// resumed in the process, with no eviction. It is now an LRU.

let dataDir: string;
const prev = process.env.MARVIN_DATA_DIR;
beforeEach(() => {
  dataDir = mkdtempSync(path.join(tmpdir(), "marvin-sdkid-"));
  process.env.MARVIN_DATA_DIR = dataDir;
});
afterEach(() => {
  if (prev === undefined) delete process.env.MARVIN_DATA_DIR;
  else process.env.MARVIN_DATA_DIR = prev;
  rmSync(dataDir, { recursive: true, force: true });
});

describe("SDK session id cache", () => {
  it("stays within its cap however many sessions are remembered", () => {
    for (let i = 0; i < SDK_SESSION_ID_CACHE_MAX * 3; i++) rememberSdkSessionId("proj", `s-${i}`, `sdk-${i}`);
    expect(__sdkSessionIdCacheSizeForTests()).toBeLessThanOrEqual(SDK_SESSION_ID_CACHE_MAX);
  });

  it("evicts the least recently used entry, not a recently read one", () => {
    const n = SDK_SESSION_ID_CACHE_MAX;
    for (let i = 0; i < n; i++) rememberSdkSessionId("lru", `s-${i}`, `sdk-${i}`);
    // Read s-0 so it becomes the most recent; then one more insert evicts s-1.
    expect(lastSdkSessionId("lru", "s-0")).toBe("sdk-0");
    rememberSdkSessionId("lru", "s-new", "sdk-new");
    expect(lastSdkSessionId("lru", "s-0")).toBe("sdk-0");
    // No transcript on disk: an evicted entry reads as unknown.
    expect(lastSdkSessionId("lru", "s-1")).toBeNull();
    expect(lastSdkSessionId("lru", "s-new")).toBe("sdk-new");
  });
});
