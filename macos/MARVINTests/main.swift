// MARVINTests — small executable test runner for the pure helpers
// that ADR-0022 introduces. We don't use XCTest / Swift Testing
// because the user's local toolchain (Command Line Tools, no
// Xcode.app) doesn't link those frameworks via SPM. A plain
// executable with hand-rolled assertions runs cleanly via
// `swift run MARVINTests`.
//
// Exit code 0 = all tests passed. Any failure prints the test name
// and exits non-zero so CI can gate on the run.
//
// New tests: declare them with `test("name") { ... }`. Inside the
// closure call `expect(actual, equals: expected, "label")` or
// `expect(condition, "label")` to record an assertion. Both flow
// through the same accumulator so a single failure doesn't stop
// the run — every test reports.

import Foundation
import MARVINLogic

/// Minimal box for values written from the watcher's queue and read from the
/// test thread. `@State`-free, lock-based — the tests are not @MainActor.
/// Runs the main run loop for `seconds` instead of blocking it. Anything that
/// delivers via `DispatchQueue.main.async` — which is every callback aimed at
/// SwiftUI — is invisible to a test that sleeps or waits on a semaphore.
func pumpRunLoop(for seconds: TimeInterval) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
}

final class Locked<T>: @unchecked Sendable {
    private var value: T
    private let lock = NSLock()
    init(_ v: T) { value = v }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
}


// MARK: - Tiny test harness

private struct TestFailure {
    let suite: String
    let test: String
    let label: String
    let detail: String
}

private final class TestRunner {
    var currentSuite: String = ""
    var currentTest: String = ""
    var failures: [TestFailure] = []
    var passedAssertions: Int = 0

    func test(_ name: String, _ body: () -> Void) {
        currentTest = name
        body()
    }

    func suite(_ name: String, _ body: () -> Void) {
        currentSuite = name
        body()
        currentSuite = ""
    }

    func expect<T: Equatable>(_ actual: T, equals expected: T, _ label: String) {
        if actual == expected {
            passedAssertions += 1
        } else {
            failures.append(TestFailure(
                suite: currentSuite,
                test: currentTest,
                label: label,
                detail: "expected \(expected) but got \(actual)"
            ))
        }
    }

    func expect(_ condition: Bool, _ label: String) {
        if condition {
            passedAssertions += 1
        } else {
            failures.append(TestFailure(
                suite: currentSuite,
                test: currentTest,
                label: label,
                detail: "condition was false"
            ))
        }
    }
}

private let runner = TestRunner()

// MARK: - watch feed: the honest wait clock and the restart mark (ADR-0130 addendum, 2026-11-24)
//
// `waitingOn` gains `waitingSince` (the unbroken stretch), `jobs` (how many waits)
// and `cause` (`restart`); the snapshot gains `sidecarStartedAt`. All optional:
// a row or a response from an older sidecar still decodes, and nothing is guessed.

runner.suite("watch-feed-wait-clock") {
    runner.test("a waitingOn with the new fields decodes them") {
        let json = #"{"rows":[{"marvinSessionId":"w","state":"waiting","waitingOn":{"kind":"wakeup","label":"gated commit rerun after restart: baseline","since":"2026-11-24T20:37:07.000Z","waitingSince":"2026-11-24T20:27:54.000Z","jobs":3,"cause":"restart"}}],"sidecarStartedAt":"2026-11-24T19:49:00.000Z"}"#
        let w = SessionWatchRowWire.decodeSnapshot(Data(json.utf8))?.first?.waitingOn
        runner.expect(w?.waitingSince, equals: "2026-11-24T20:27:54.000Z", "the stretch's start")
        runner.expect(w?.jobs, equals: 3, "how many waits")
        runner.expect(w?.cause, equals: "restart", "the structural cause")
        runner.expect(w?.since, equals: "2026-11-24T20:37:07.000Z", "this wait's own start is kept")
        runner.expect(SessionWatchRowWire.decodeSidecarStartedAt(Data(json.utf8)), equals: "2026-11-24T19:49:00.000Z", "the sidecar's start")
    }

    runner.test("a waitingOn from an older sidecar, and a response without sidecarStartedAt, still decode") {
        let json = #"{"rows":[{"marvinSessionId":"w","state":"waiting","waitingOn":{"kind":"job","label":"build","since":"2026-11-11T10:00:00.000Z"}}]}"#
        let w = SessionWatchRowWire.decodeSnapshot(Data(json.utf8))?.first?.waitingOn
        runner.expect(w?.kind, equals: "job", "kind")
        runner.expect(w?.since, equals: "2026-11-11T10:00:00.000Z", "since")
        runner.expect(w?.waitingSince == nil, "no waitingSince")
        runner.expect(w?.jobs == nil, "no jobs")
        runner.expect(w?.cause == nil, "no cause")
        runner.expect(SessionWatchRowWire.decodeSidecarStartedAt(Data(json.utf8)) == nil, "no start time")
    }

    runner.test("the new fields reach the ledger entry the pane reads") {
        var l = SessionLedger()
        let json = #"{"rows":[{"marvinSessionId":"w","state":"waiting","waitingOn":{"kind":"job","since":"2026-11-24T20:37:07.000Z","waitingSince":"2026-11-24T20:27:54.000Z","jobs":2}}]}"#
        l.apply(snapshot: SessionWatchRowWire.decodeSnapshot(Data(json.utf8))!, now: Date())
        runner.expect(l["w"]?.waitingOn?.waitingSince, equals: "2026-11-24T20:27:54.000Z", "kept on the entry")
        runner.expect(l["w"]?.waitingOn?.jobs, equals: 2, "kept on the entry")
    }

    runner.test("the wait every surface shows is the unbroken stretch, not the last re-arm (R2-04: 13 minutes read as 3)") {
        var l = SessionLedger()
        let json = #"{"rows":[{"marvinSessionId":"w","state":"waiting","waitingOn":{"kind":"job","since":"2026-11-24T20:37:07.000Z","waitingSince":"2026-11-24T20:27:54.000Z"}},{"marvinSessionId":"old","state":"waiting","waitingOn":{"kind":"job","since":"2026-11-24T20:37:07.000Z"}}]}"#
        l.apply(snapshot: SessionWatchRowWire.decodeSnapshot(Data(json.utf8))!, now: Date())
        runner.expect(l["w"]?.waitSince, equals: SessionLedger.parseISO("2026-11-24T20:27:54.000Z"), "the stretch's start")
        runner.expect(l["old"]?.waitSince, equals: SessionLedger.parseISO("2026-11-24T20:37:07.000Z"), "an older sidecar: this wait's start")
        let now = SessionLedger.parseISO("2026-11-24T20:44:00.000Z")!
        runner.expect(l["w"]?.isLongWait(now: now), equals: true, "16 minutes unbroken is a long wait though the last re-arm was 7 minutes ago")
        runner.expect(l["w"]?.waitCause == nil, "no cause given")
    }

    runner.test("a wait re-queued by a restart says so in its label") {
        runner.expect(SessionWait.label(kind: "wakeup", label: "gated commit", cause: "restart"), equals: "gated commit (re-queued by a restart)", "structural cause, not the text")
        runner.expect(SessionWait.label(kind: "job", label: "gated commit", cause: nil), equals: "gated commit", "no cause")
        runner.expect(SessionWait.label(kind: "job", label: "gated commit", cause: "something-new"), equals: "gated commit", "an unknown cause is ignored")
    }
}

// MARK: - pane standard (kit agent, 2026-11-25)
//
// One standard for every side pane: the type scale, the group disclosure state,
// the row action rule, filter, keyboard movement, and the guards that keep a
// pane from growing a private header, row or section header again. Rules live in
// `MARVINLogic/PaneStandard.swift` (+ `PaneSourceScan.swift`, `InstalledGrouping.swift`,
// `PracticeScoreBand.swift`); `docs/design/pane-standard.md` is the prose. The two
// guards at the end read `macos/MARVIN/*.swift` from disk.

private let paneStdSources = PaneSourceScan.loadPaneSources(
    macosDir: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path)

private let heightGuardSources = PaneSourceScan.loadHeightGuardSources(
    macosDir: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path)

runner.suite("pane standard") {
    runner.test("nothing a person must read is below 11 pt") {
        for (name, pt) in PaneTypeScale.tokens {
            runner.expect(pt >= PaneTypeScale.minimumPoints, "\(name) is \(pt) pt")
        }
        runner.expect(PaneTypeScale.minimumPoints, equals: 11, "the floor")
    }

    runner.test("the spacing scale only climbs") {
        let s = PaneSpacing.scale
        runner.expect(s == s.sorted(), "ascending")
        runner.expect(Set(s).count, equals: s.count, "no duplicate steps")
        runner.expect(PaneSpacing.gutter, equals: 10, "the gutter every header, group and row shares")
    }

    runner.test("a filter matches every word, in any field, ignoring case and accents") {
        runner.expect(PaneFilter.matches("", in: ["anything"]), "an empty query keeps everything")
        runner.expect(PaneFilter.matches("  ", in: ["anything"]), "so does a blank one")
        runner.expect(PaneFilter.matches("graph first", in: ["graphify", "Query the graph first"]), "both words, across fields")
        runner.expect(!PaneFilter.matches("graph zebra", in: ["graphify", "Query the graph first"]), "one missing word excludes")
        runner.expect(PaneFilter.matches("CAFE", in: ["Café menu"]), "accents and case fold")
        runner.expect(PaneFilter.isActive(" x "), "a word is a filter")
        runner.expect(!PaneFilter.isActive("   "), "blank is not")
    }

    runner.test("a group is open unless the person closed it, and remembers") {
        var s = PaneCollapseState()
        runner.expect(!s.isCollapsed("finished", default: false), "open by default")
        runner.expect(s.isCollapsed("suggested", default: true), "a group can start closed")
        s = s.toggled("finished", default: false)
        runner.expect(s.isCollapsed("finished", default: false), "closed by the person")
        s = s.toggled("suggested", default: true)
        runner.expect(!s.isCollapsed("suggested", default: true), "opened by the person")
        let again = PaneCollapseState(storage: s.storage)
        runner.expect(again, equals: s, "survives a round trip through its storage")
        s = s.toggled("finished", default: false)
        runner.expect(s.storage["finished"] == nil, "back at the default leaves no override behind")
    }

    runner.test("an active filter shows its matches even in a closed group") {
        runner.expect(PaneCollapseState.isShown(collapsed: true, filterActive: true), "search opens it")
        runner.expect(!PaneCollapseState.isShown(collapsed: true, filterActive: false), "closed stays closed")
        runner.expect(PaneCollapseState.isShown(collapsed: false, filterActive: false), "open is open")
        runner.expect(PaneCollapseState.defaultsKey(pane: "skills"), equals: "marvin.pane.skills.collapsedGroups", "one key per pane")
    }

    runner.test("a row shows at most one action; the rest wait in the menu") {
        let plan = PaneRowActionPlan.plan([
            PaneRowAction(id: "view", role: .normal),
            PaneRowAction(id: "update", role: .primary),
            PaneRowAction(id: "remove", role: .destructive),
            PaneRowAction(id: "copy", role: .normal),
            PaneRowAction(id: "build", role: .primary),
        ])
        runner.expect(plan.visible, equals: "update", "the first primary is the visible one")
        runner.expect(plan.menu, equals: ["view", "copy", "build", "remove"], "a second primary joins the menu; destructive goes last")
    }

    runner.test("no primary means nothing visible, and a destructive is never visible") {
        let plan = PaneRowActionPlan.plan([
            PaneRowAction(id: "remove", role: .destructive),
            PaneRowAction(id: "view", role: .normal),
        ])
        runner.expect(plan.visible == nil, "nothing is promoted by guessing")
        runner.expect(plan.menu, equals: ["view", "remove"], "destructive last")
        runner.expect(PaneRowActionPlan.plan([]).menu.isEmpty, "no actions, no menu")
        runner.expect(PaneRowActionPlan.plan([PaneRowAction(id: "a", role: .primary)]).menu.isEmpty, "a lone primary needs no menu")
    }

    runner.test("a group's bulk action names how many it will touch") {
        runner.expect(PaneBulkAction.title("Update all", count: 3), equals: "Update all (3)", "count in the label")
        runner.expect(PaneBulkAction.title("Update all", count: 1), equals: "Update", "one is not 'all'")
        runner.expect(PaneBulkAction.title("Update all", count: 0), equals: "Update all", "none: the plain label, disabled by the caller")
    }

    runner.test("arrow keys move a selection and stop at the ends") {
        let ids = ["a", "b", "c"]
        runner.expect(PaneKeyNav.move(.down, from: nil, in: ids), equals: "a", "down from nothing lands on the first")
        runner.expect(PaneKeyNav.move(.up, from: nil, in: ids), equals: "c", "up from nothing lands on the last")
        runner.expect(PaneKeyNav.move(.down, from: "a", in: ids), equals: "b", "down")
        runner.expect(PaneKeyNav.move(.down, from: "c", in: ids), equals: "c", "no wrap at the bottom")
        runner.expect(PaneKeyNav.move(.up, from: "a", in: ids), equals: "a", "no wrap at the top")
        runner.expect(PaneKeyNav.move(.first, from: "c", in: ids), equals: "a", "home")
        runner.expect(PaneKeyNav.move(.last, from: "a", in: ids), equals: "c", "end")
        runner.expect(PaneKeyNav.move(.down, from: "gone", in: ids), equals: "a", "a selection that left the list restarts")
        runner.expect(PaneKeyNav.move(.down, from: nil, in: []) == nil, "an empty list selects nothing")
    }

    runner.test("typing jumps to the next title that starts with it") {
        let rows = [(id: "1", title: "graphify"), (id: "2", title: "grep-tools"), (id: "3", title: "pdf"), (id: "4", title: "pr-review")]
        var t = PaneTypeAhead()
        let t0 = Date(timeIntervalSince1970: 1000)
        runner.expect(t.type("p", at: t0, rows: rows, from: nil), equals: "3", "p goes to pdf")
        runner.expect(t.type("r", at: t0.addingTimeInterval(0.4), rows: rows, from: "3"), equals: "4", "pr goes to pr-review")
        runner.expect(t.type("x", at: t0.addingTimeInterval(0.6), rows: rows, from: "4") == nil, "no match keeps the selection")
        runner.expect(t.type("g", at: t0.addingTimeInterval(5), rows: rows, from: "4"), equals: "1", "a pause starts a new word")
        runner.expect(t.type("r", at: t0.addingTimeInterval(5.2), rows: rows, from: "1"), equals: "1", "gr is a word; graphify still matches")
        var u = PaneTypeAhead()
        runner.expect(u.type("g", at: t0, rows: rows, from: "1"), equals: "2", "one letter again cycles to the next match")
    }

    runner.test("installed things sort into the same four groups, whatever the pane") {
        let entries = [
            InstalledEntry(id: "z", name: "zeta", enabled: true, hasUpdate: false, blocked: false),
            InstalledEntry(id: "a", name: "Alpha", enabled: true, hasUpdate: false, blocked: false),
            InstalledEntry(id: "u", name: "upd", enabled: false, hasUpdate: true, blocked: false),
            InstalledEntry(id: "o", name: "off", enabled: false, hasUpdate: false, blocked: false),
            InstalledEntry(id: "b", name: "broken", enabled: true, hasUpdate: true, blocked: true),
        ]
        let g = InstalledGrouping.group(entries)
        runner.expect(g.map { $0.group }, equals: [.attention, .needsUpdate, .enabled, .available], "attention first, then updates, on, off")
        runner.expect(g[0].ids, equals: ["b"], "a skill the loader skipped is not 'on'")
        runner.expect(g[1].ids, equals: ["u"], "needs update beats off")
        runner.expect(g[2].ids, equals: ["a", "z"], "case-insensitive by name")
        runner.expect(InstalledGrouping.group([]).isEmpty, "an empty list has no groups, not four empty ones")
        runner.expect(InstalledGroup.enabled.title, equals: "On in this project", "title")
    }

    runner.test("a score is a word first, with the number as the proof") {
        runner.expect(PracticeScoreBand.band(0.91), equals: .high, "high")
        runner.expect(PracticeScoreBand.band(0.67), equals: .medium, "meets the 0.6 proposal bar")
        runner.expect(PracticeScoreBand.band(0.59), equals: .low, "below the bar")
        runner.expect(PracticeScoreBand.band(0.4, proposalBar: 0.3), equals: .medium, "the bar is the project's own")
        runner.expect(PracticeScoreBand.summary(0.67), equals: "Medium · 0.67", "word and number")
        runner.expect(PracticeScoreBand.legend.contains("0 to 1"), "the legend names the scale")
        runner.expect(PracticeScoreBand.legend.contains("0.60"), "and the bar a finding must clear")
    }

    runner.test("an empty search and a failed load each say one thing and offer one way out") {
        let f = PaneEmptyState.filtered(query: "zeta", noun: "skills")
        runner.expect(f.headline, equals: "No skills match “zeta”", "names the query")
        runner.expect(f.symbol, equals: "magnifyingglass", "glyph")
        let e = PaneEmptyState.couldNotLoad("skills", reason: "The sidecar did not answer.")
        runner.expect(e.headline, equals: "Could not load skills", "one sentence")
        runner.expect(e.hint, equals: "The sidecar did not answer.", "and the reason")
    }

    // MARK: guards: a pane never grows its own chrome again

    runner.test("guard: the scan reads the pane files it is named for") {
        runner.expect(paneStdSources.count >= 15, "found \(paneStdSources.count) pane files")
        runner.expect(paneStdSources["SkillsPane.swift"] != nil, "SkillsPane.swift is scanned")
        runner.expect(paneStdSources["PaneHeader.swift"] != nil, "the kit is scanned for text size")
    }

    runner.test("guard: no pane file defines its own header, row or section header") {
        let hits = PaneSourceScan.privateChromeViolations(in: paneStdSources, allowlist: PaneSourceScan.migrating)
        runner.expect(hits.isEmpty, "private chrome outside the kit and the allowlist: \(hits.joined(separator: "; "))")
        // The scan is not vacuous: it finds the shapes it is named for.
        runner.expect(!PaneSourceScan.privateChromeViolations(in: ["Fake.swift": "private func sectionHeader(_ t: String) -> some View { Text(t) }"], allowlist: [:]).isEmpty, "a private sectionHeader is caught")
        runner.expect(!PaneSourceScan.privateChromeViolations(in: ["Fake.swift": "@ViewBuilder\nprivate func installedRow(a: Int) -> some View {\n    HStack { Text(\"\") }\n}"], allowlist: [:]).isEmpty, "a private row is caught")
        runner.expect(!PaneSourceScan.privateChromeViolations(in: ["Fake.swift": "struct FooRow: View {\n var body: some View { Text(\"\") }\n}"], allowlist: [:]).isEmpty, "a private row type is caught")
        runner.expect(PaneSourceScan.privateChromeViolations(in: ["Fake.swift": "private func skillRow(a: Int) -> some View {\n    PaneListRow(title: \"x\")\n}"], allowlist: [:]).isEmpty, "a row built from the kit is fine")
        runner.expect(PaneSourceScan.privateChromeViolations(in: ["Fake.swift": "private func skillRow(a: Int) -> some View { Text(\"\") }"], allowlist: ["Fake.swift": "someone"]).isEmpty, "an allowlisted file is skipped")
    }

    runner.test("guard: no pane file sets text below 11 pt") {
        let hits = PaneSourceScan.smallTextViolations(in: paneStdSources, allowlist: PaneSourceScan.migrating)
        runner.expect(hits.isEmpty, "text under 11 pt: \(hits.joined(separator: "; "))")
        runner.expect(!PaneSourceScan.smallTextViolations(in: ["Fake.swift": "Text(\"x\").font(.system(size: 9.5))"], allowlist: [:]).isEmpty, "9.5 pt text is caught")
        runner.expect(!PaneSourceScan.smallTextViolations(in: ["Fake.swift": "Text(\"x\").font(.caption2)"], allowlist: [:]).isEmpty, "caption2 (10 pt) is caught")
        runner.expect(!PaneSourceScan.smallTextViolations(in: ["Fake.swift": "Text(\"x\").font(.caption.monospaced())"], allowlist: [:]).isEmpty, "caption is 10 pt on macOS")
        runner.expect(PaneSourceScan.smallTextViolations(in: ["Fake.swift": "Image(systemName: \"chevron.right\")\n    .font(.system(size: 8, weight: .semibold))"], allowlist: [:]).isEmpty, "a glyph is not text")
        runner.expect(PaneSourceScan.smallTextViolations(in: ["Fake.swift": "Text(\"x\").font(.system(size: 11))"], allowlist: [:]).isEmpty, "11 pt is the floor, not a violation")
    }

    runner.test("guard: no fixed-height band under a pane's list") {
        // The owner, 25.11: a fixed 200 pt History under an empty pane. A literal `.frame(height: N)` of
        // 100 pt or more is a band that cannot grow and cannot shrink; it needs `// fixed: <why>` on the
        // line or one of the two above it, or it goes through `PaneBandPlan`.
        let hits = PaneSourceScan.fixedHeightViolations(in: heightGuardSources)
        runner.expect(hits.isEmpty, "fixed-height bands: \(hits.joined(separator: "; "))")
        runner.expect(!PaneSourceScan.fixedHeightViolations(in: ["Fake.swift": "GitGraphView(cwd: p)\n    .frame(height: 200)"]).isEmpty, "a 200 pt band is caught")
        runner.expect(!PaneSourceScan.fixedHeightViolations(in: ["Fake.swift": "ScrollView { x }\n    .frame(maxWidth: .infinity, height: 120.0)"]).isEmpty, "with other arguments too")
        runner.expect(PaneSourceScan.fixedHeightViolations(in: ["Fake.swift": "Color.clear.frame(width: 12, height: 12)"]).isEmpty, "a 12 pt glyph box is not a band")
        runner.expect(PaneSourceScan.fixedHeightViolations(in: ["Fake.swift": "x.frame(minHeight: 140, maxHeight: .infinity)"]).isEmpty, "a floor is not a fixed band")
        runner.expect(PaneSourceScan.fixedHeightViolations(in: ["Fake.swift": "// fixed: a text editor, the sheet sizes to it\nTextEditor(text: $t)\n    .frame(height: 160)"]).isEmpty, "a justified one passes")
        runner.expect(PaneSourceScan.fixedHeightViolations(in: ["Fake.swift": "TextEditor(text: $t)\n    .font(.body)\n    .frame(height: 160)"]).isEmpty, "a text editor is a field, not a band")
        runner.expect(PaneSourceScan.fixedHeightViolations(in: ["Fake.swift": "// .frame(height: 300)"]).isEmpty, "a comment is not code")
        runner.expect(heightGuardSources["SourceControlChangesView.swift"] != nil, "the Source Control list is under the guard")
        runner.expect(heightGuardSources["LeftPane.swift"] != nil, "the Files pane's tools band is under the guard")
    }

    runner.test("guard: the migrated panes are not on the allowlist") {
        for done in ["SkillsPane.swift", "PluginsPane.swift", "PracticePane.swift"] {
            runner.expect(PaneSourceScan.migrating[done] == nil, "\(done) is on the standard")
        }
        for (file, owner) in PaneSourceScan.migrating {
            runner.expect(!owner.isEmpty, "\(file) names who is migrating it")
        }
    }
}

// MARK: - Backlog status filter (owner 25.11: "i can't filter by in progress, or blocked")
//
// The window filtered by importance and kind only. The status filter sits INSIDE the
// three-way switch (Open / To review / Resolved): each facet belongs to one scope, the
// menu offers the current scope's, and a facet picked in another scope waits there.

runner.suite("backlog status filter") {
    func item(_ id: String, status: String = "open", severity: String = "med", kind: String? = nil,
              blocked: Bool? = nil, blockedOn: String? = nil, title: String = "t") -> BacklogItem {
        BacklogItem(id: id, title: title, body: "", status: status, severity: severity, created: "2026-11-20",
                    kind: kind, blocked: blocked, blockedOn: blockedOn,
                    claimedBy: status == "doing" ? "8cb24ed6aaaa" : nil, claimedBranch: status == "doing" ? "marvin/tab/fix" : nil)
    }
    let items = [
        item("todo1", severity: "high"),
        item("todo2", severity: "low", kind: "docs", title: "Document it"),
        item("wait", severity: "high", blocked: true, blockedOn: "the lawyer"),
        item("run1", status: "doing"),
        item("run2", status: "doing", severity: "high", blocked: true, blockedOn: "a review"),
        item("cap", status: "provisional"),
        item("fin", status: "done"),
        item("gone", status: "dismissed"),
    ]
    func ids(_ f: BacklogFilter) -> [String] { BacklogBrowse.filter(items, f).map(\.id) }

    runner.test("each facet belongs to one scope, in the owner's words") {
        runner.expect(BacklogStatusFacet.facets(in: .open).map(\.title), equals: ["In progress", "Blocked", "Open, not started"], "Open")
        runner.expect(BacklogStatusFacet.facets(in: .resolved).map(\.title), equals: ["Done", "Dismissed"], "Resolved")
        runner.expect(BacklogStatusFacet.facets(in: .review).isEmpty, "To review is already the whole scope: nothing to narrow")
        runner.expect(BacklogStatusFacet.toReview.title, equals: "To review", "the facet exists for the grouping and the chips")
    }

    runner.test("In progress and Blocked are filters within Open, joined by OR") {
        runner.expect(ids(BacklogFilter(scope: .open, statuses: [.inProgress])), equals: ["run1", "run2"], "In progress is status doing")
        runner.expect(ids(BacklogFilter(scope: .open, statuses: [.blocked])), equals: ["wait", "run2"], "Blocked is the flag, whatever the status")
        runner.expect(ids(BacklogFilter(scope: .open, statuses: [.inProgress, .blocked])), equals: ["wait", "run1", "run2"], "either")
        runner.expect(ids(BacklogFilter(scope: .open, statuses: [.notStarted])), equals: ["todo1", "todo2"], "open and not blocked: what can be picked up")
        runner.expect(ids(BacklogFilter(scope: .open)), equals: ["todo1", "todo2", "wait", "run1", "run2"], "no facet, no narrowing")
    }

    runner.test("Resolved splits into Done and Dismissed") {
        runner.expect(ids(BacklogFilter(scope: .resolved, statuses: [.done])), equals: ["fin"], "done")
        runner.expect(ids(BacklogFilter(scope: .resolved, statuses: [.dismissed])), equals: ["gone"], "dismissed")
        runner.expect(ids(BacklogFilter(scope: .resolved, statuses: [.done, .dismissed])), equals: ["fin", "gone"], "both")
    }

    runner.test("a facet picked in another scope waits there and narrows nothing here") {
        let f = BacklogFilter(scope: .open, statuses: [.done])
        runner.expect(f.activeStatuses.isEmpty, "Done is not an Open facet")
        runner.expect(ids(f), equals: ["todo1", "todo2", "wait", "run1", "run2"], "the Open list is whole")
        runner.expect(f.activeFilterCount, equals: 0, "and the filter button wears no count")
        runner.expect(!f.isNarrowed, "a list nothing narrows is not 'filtered'")
    }

    runner.test("the facets are one filter on the button, and they compose with the others") {
        runner.expect(BacklogFilter(scope: .open, statuses: [.inProgress, .blocked]).activeFilterCount, equals: 1, "one group, like severity")
        let both = BacklogFilter(scope: .open, severities: ["high"], statuses: [.inProgress, .blocked])
        runner.expect(ids(both), equals: ["wait", "run2"], "high severity AND (in progress OR blocked)")
        runner.expect(both.activeFilterCount, equals: 2, "severity and status")
        runner.expect(ids(BacklogFilter(scope: .open, query: "document", statuses: [.notStarted])), equals: ["todo2"], "search composes too")
    }

    runner.test("counts say what picking a facet would show, under the other filters") {
        let open = BacklogBrowse.statusCounts(items, BacklogFilter(scope: .open))
        runner.expect(open[.inProgress], equals: 2, "in progress")
        runner.expect(open[.blocked], equals: 2, "blocked: one open, one in progress")
        runner.expect(open[.notStarted], equals: 2, "not started")
        let high = BacklogBrowse.statusCounts(items, BacklogFilter(scope: .open, severities: ["high"]))
        runner.expect(high[.notStarted], equals: 1, "the severity filter applies to the counts")
        let picked = BacklogBrowse.statusCounts(items, BacklogFilter(scope: .open, statuses: [.blocked]))
        runner.expect(picked[.inProgress], equals: 2, "the facets themselves do not shrink each other's counts")
        let resolved = BacklogBrowse.statusCounts(items, BacklogFilter(scope: .resolved))
        runner.expect(resolved[.done], equals: 1, "done")
        runner.expect(resolved[.dismissed], equals: 1, "dismissed")
    }

    runner.test("the choice is stored as text and read back, in a stable order") {
        runner.expect(BacklogStatusFacet.encode([.blocked, .inProgress, .done]), equals: "inProgress,blocked,done", "declaration order")
        runner.expect(BacklogStatusFacet.decode("blocked,inProgress"), equals: [.inProgress, .blocked], "round trip")
        runner.expect(BacklogStatusFacet.decode("blocked,retired,,"), equals: [.blocked], "an unknown word is dropped, not an error")
        runner.expect(BacklogStatusFacet.decode("").isEmpty, "empty is no filter")
    }

    runner.test("active filters are chips a person can remove, and Clear filters empties them") {
        let f = BacklogFilter(scope: .open, severities: ["high", "med"], hiddenKinds: ["docs"], statuses: [.inProgress, .blocked], onlyIds: ["wait"])
        let chips = BacklogBrowse.chips(f)
        runner.expect(chips.map(\.label), equals: ["In progress", "Blocked", "Severity: High, Medium", "Hiding Docs", "Flagged only"],
                      "the statuses first, each removable alone")
        runner.expect(BacklogBrowse.chips(BacklogFilter()).isEmpty, "no filter, no chips")
        let less = f.removing("status.blocked")
        runner.expect(less.statuses, equals: [.inProgress], "removing one chip removes one facet")
        runner.expect(f.removing("severity").severities, equals: ["high", "med", "low"], "the severity chip restores all three")
        runner.expect(f.removing("kinds").hiddenKinds.isEmpty, "the kinds chip shows them again")
        runner.expect(f.removing("flagged").onlyIds == nil, "the flagged chip drops the narrowing")
        let cleared = f.cleared()
        runner.expect(cleared.activeFilterCount, equals: 0, "Clear filters")
        runner.expect(cleared.scope, equals: .open, "the scope is the top-level view and stays")
        let searching = BacklogFilter(scope: .resolved, query: "retry", statuses: [.done]).cleared()
        runner.expect(searching.query, equals: "retry", "the search box is not a filter chip: it clears itself")
        runner.expect(searching.scope, equals: .resolved, "scope kept")
    }

    runner.test("grouping by status still bands the five statuses") {
        let sections = BacklogBrowse.sections(BacklogBrowse.filter(items, BacklogFilter(scope: .open)), group: .status)
        runner.expect(sections.map(\.title), equals: ["In progress", "Open"], "doing then open, as the group menu says")
    }
}

// MARK: - pane height band (pane-standard.md 2.12)
//
// The owner, 25.11: "the history seems to be cut if the other menu is minimised."
// A fixed 200 pt graph sat under an empty grey pane. The rule: the last open
// section that can grow fills the pane; a folded section takes only its header.

runner.suite("pane height band") {
    func section(_ id: String, chrome: Double = 28, open: Bool = true, natural: Double, minimum: Double = 80,
                 weight: Double = 1, grows: Bool = true) -> PaneBandSection {
        PaneBandSection(id: id, chrome: chrome, isOpen: open, natural: natural, minimum: minimum, weight: weight, grows: grows)
    }
    func used(_ sections: [PaneBandSection], _ h: [String: Double]) -> Double {
        sections.reduce(0) { $0 + $1.chrome + (h[$1.id] ?? 0) }
    }

    runner.test("a clean tree: History is the only open section and fills the pane") {
        let s = [section("stashes", open: false, natural: 52, grows: false), section("history", natural: 240)]
        let h = PaneBandPlan.contentHeights(available: 700, sections: s)
        runner.expect(h["stashes"], equals: 0, "a folded group takes only its header")
        runner.expect(h["history"], equals: 700 - 56, "History takes everything the headers leave, past its 240 pt of rows")
        runner.expect(used(s, h), equals: 700, "no empty space under it")
    }

    runner.test("a short list leaves the rest to History") {
        let s = [section("list", chrome: 0, natural: 130, minimum: 78, weight: 2), section("history", natural: 2880, minimum: 120)]
        let h = PaneBandPlan.contentHeights(available: 800, sections: s)
        runner.expect(h["list"], equals: 130, "five rows need no more than five rows")
        runner.expect(h["history"], equals: 800 - 28 - 130, "History gets the remainder")
    }

    runner.test("a long list scrolls and History keeps a usable share") {
        let s = [section("list", chrome: 0, natural: 2500, minimum: 78, weight: 2), section("history", natural: 2880, minimum: 120)]
        let h = PaneBandPlan.contentHeights(available: 700, sections: s)
        runner.expect((h["history"] ?? 0) >= 120, "History keeps its minimum (\(h["history"] ?? -1))")
        runner.expect((h["list"] ?? 0) > (h["history"] ?? 0), "the list, weighted 2:1, gets the larger part")
        runner.expect(used(s, h), equals: 700, "the two together fill the pane exactly")
    }

    runner.test("History folded: the list grows to the bottom") {
        let s = [section("list", chrome: 0, natural: 130, minimum: 78, weight: 2), section("history", open: false, natural: 2880, minimum: 120)]
        let h = PaneBandPlan.contentHeights(available: 800, sections: s)
        runner.expect(h["history"], equals: 0, "folded")
        runner.expect(h["list"], equals: 800 - 28, "the last open section that can grow fills")
    }

    runner.test("a section that cannot grow never takes the surplus") {
        let s = [
            section("list", chrome: 0, natural: 130, minimum: 78, weight: 2),
            section("preview", chrome: 27, natural: 60, minimum: 40, grows: false),
            section("history", open: false, natural: 100),
        ]
        let h = PaneBandPlan.contentHeights(available: 800, sections: s)
        runner.expect(h["preview"], equals: 60, "the preview of a short diff stays short")
        runner.expect(h["list"], equals: 800 - 28 - 27 - 60, "and the list, which can grow, fills")
    }

    runner.test("a cramped pane shrinks every section and never overflows") {
        let s = [section("list", chrome: 0, natural: 2500, minimum: 78, weight: 2), section("history", natural: 2880, minimum: 120)]
        let h = PaneBandPlan.contentHeights(available: 150, sections: s)
        runner.expect(used(s, h) <= 150 + 0.001, "sections plus headers fit in 150 pt (\(used(s, h)))")
        runner.expect(h.values.allSatisfy { $0 >= 0 }, "no negative height")
        let none = PaneBandPlan.contentHeights(available: 10, sections: s)
        runner.expect(none.values.allSatisfy { $0 == 0 }, "less room than the headers: nothing is drawn below them")
    }

    runner.test("property: nothing overflows, nothing is left empty while a section could grow") {
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func next() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double((seed >> 33) % 1000) / 1000
        }
        var checked = 0
        for _ in 0..<400 {
            let count = 1 + Int(next() * 4)
            var s: [PaneBandSection] = []
            for i in 0..<count {
                let natural = (next() * 3000).rounded()
                s.append(PaneBandSection(
                    id: "s\(i)", chrome: (next() * 30).rounded(), isOpen: next() > 0.35, natural: natural,
                    minimum: min(natural, (next() * 150).rounded()), weight: 1 + (next() * 2).rounded(), grows: next() > 0.3))
            }
            let available = (next() * 1400).rounded()
            let h = PaneBandPlan.contentHeights(available: available, sections: s)
            let headers = s.reduce(0) { $0 + $1.chrome }
            checked += 1
            runner.expect(h.values.allSatisfy { $0 >= 0 }, "no negative height: \(s) in \(available)")
            if available >= headers {
                runner.expect(used(s, h) <= available + 0.001, "overflow in \(available): \(s) -> \(h)")
                if s.contains(where: { $0.isOpen && $0.grows }) {
                    runner.expect(abs(used(s, h) - available) < 0.001, "empty space in \(available): \(s) -> \(h)")
                }
            }
            for sec in s where !sec.isOpen { runner.expect(h[sec.id] ?? 0, equals: 0, "folded section \(sec.id) draws no body") }
        }
        runner.expect(checked, equals: 400, "ran every case")
    }
}

// MARK: - context-tokens (ADR-0022 §2)
//
// Pin the cli.event JSON parser. The load-bearing decision is the
// EXCLUSION of `cache_creation_input_tokens` from the resident-token
// figure — those bytes are being WRITTEN to cache for the next turn,
// not bytes the model walked this turn, so summing them double-counts
// on re-cache turns.

runner.suite("context-tokens") {
    runner.test("non-assistant events return nil") {
        let json = #"{"type":"system","subtype":"init","session_id":"s1"}"#
        let result = ContextUsageReader.read(cliEventData: Data(json.utf8))
        runner.expect(result.resident == nil, "resident should be nil")
        runner.expect(result.billable == nil, "billable should be nil")
    }

    runner.test("resident = cache_read + input") {
        let json = #"""
        {"type":"assistant","message":{"usage":{"cache_read_input_tokens":142000,"input_tokens":800,"output_tokens":1200,"cache_creation_input_tokens":5000}}}
        """#
        let result = ContextUsageReader.read(cliEventData: Data(json.utf8))
        runner.expect(result.resident, equals: 142_800, "resident sum")
    }

    runner.test("resident must NOT include cache_creation") {
        let json = #"""
        {"type":"assistant","message":{"usage":{"cache_read_input_tokens":50000,"input_tokens":500,"cache_creation_input_tokens":100000}}}
        """#
        let result = ContextUsageReader.read(cliEventData: Data(json.utf8))
        runner.expect(result.resident, equals: 50_500, "load-bearing exclusion")
        runner.expect(result.resident != 150_500, "resident must not be cache_creation-inclusive")
    }

    runner.test("billable = cache_creation + input") {
        let json = #"""
        {"type":"assistant","message":{"usage":{"cache_read_input_tokens":50000,"input_tokens":500,"cache_creation_input_tokens":8000}}}
        """#
        let result = ContextUsageReader.read(cliEventData: Data(json.utf8))
        runner.expect(result.billable, equals: 8_500, "billable sum")
    }

    runner.test("missing usage returns nil") {
        let json = #"{"type":"assistant","message":{}}"#
        let result = ContextUsageReader.read(cliEventData: Data(json.utf8))
        runner.expect(result.resident == nil, "no usage → no resident")
        runner.expect(result.billable == nil, "no usage → no billable")
    }

    runner.test("all-zero usage returns nil (no signal yet)") {
        let json = #"""
        {"type":"assistant","message":{"usage":{"cache_read_input_tokens":0,"input_tokens":0,"cache_creation_input_tokens":0}}}
        """#
        let result = ContextUsageReader.read(cliEventData: Data(json.utf8))
        runner.expect(result.resident == nil, "all-zero suppresses signal")
        runner.expect(result.billable == nil, "all-zero suppresses signal")
    }
}

// MARK: - UX review round 2, group E: window shell (W-11, R2-13, R2-17, R2-12, R2-15)

runner.suite("work-area layout (W-11)") {
    func content(file: Bool = false, preview: Bool = false, supervisor: Bool = false, bottom: Bool = false)
        -> WorkAreaLayout.Content {
        .init(hasOpenFile: file, previewOpen: preview, supervisorWorkspaceOpen: supervisor, bottomPanelOpen: bottom)
    }

    runner.test("nothing to show in the editor area: the chat fills the window") {
        runner.expect(WorkAreaLayout.mode(content()), equals: .chatFills, "no file, no preview, no workspace, no panel")
    }
    runner.test("any one surface that lives in the editor column brings the split back") {
        runner.expect(WorkAreaLayout.mode(content(file: true)), equals: .split, "a file is open")
        runner.expect(WorkAreaLayout.mode(content(preview: true)), equals: .split, "the browser preview is open")
        runner.expect(WorkAreaLayout.mode(content(supervisor: true)), equals: .split, "the Supervisor workspace is open")
        runner.expect(WorkAreaLayout.mode(content(bottom: true)), equals: .split, "terminal / problems / graph is open")
    }
    runner.test("toggling is a pure function of state: the same state always gives the same mode") {
        var seen: [WorkAreaLayout.Mode] = []
        for i in 0..<6 { seen.append(WorkAreaLayout.mode(content(file: i % 2 == 0))) }
        runner.expect(seen, equals: [.split, .chatFills, .split, .chatFills, .split, .chatFills], "alternates with the file, nothing else")
    }
    runner.test("with nothing else open the chat takes the whole work area: no capped column with empty bands beside it") {
        // Owner, 24.11.2026, on the 900 pt centred column: "if the preview is not enabled, it looks terrible".
        runner.expect(WorkAreaLayout.chatMaxWidth(.split) == nil, "the split decides the side column's width")
        runner.expect(WorkAreaLayout.chatMaxWidth(.chatFills) == nil, "the chat fills what the editor gave up")
    }
    runner.test("the tab strip band is the chat's top 33 pt (R2-13)") {
        runner.expect(WorkAreaLayout.isInTabStrip(y: 0), "top edge")
        runner.expect(WorkAreaLayout.isInTabStrip(y: 32), "last row of the strip")
        runner.expect(!WorkAreaLayout.isInTabStrip(y: 33), "the header below it is not the strip")
        runner.expect(!WorkAreaLayout.isInTabStrip(y: -1), "above the column")
    }
}

// MARK: - Source Control: two scopes, a tree for a hundred files (owner, 25.11.2026)

runner.suite("source control: which tree the pane is viewing") {
    func input(
        branch: String? = "main", tab: String? = "B54 security", mode: SessionMode? = .worktree,
        present: Bool? = true, path: String? = "/Users/x/Atlas/.marvin/worktrees/tab-b54"
    ) -> SourceControlTargetInput {
        SourceControlTargetInput(
            projectRoot: "/Users/x/Atlas", projectName: "Atlas", projectBranch: branch,
            tabName: tab, tabMode: mode,
            tabTree: mode == .worktree ? SessionTreeWire(mode: .worktree, slug: "tab-b54", path: path, branch: "marvin/tab/b54") : nil,
            tabTreePresent: present, home: "/Users/x")
    }

    runner.test("no project, nothing to view") {
        let none = SourceControlTargetInput(projectRoot: nil, projectName: nil, projectBranch: nil, tabName: nil, tabMode: nil, tabTree: nil, tabTreePresent: nil, home: nil)
        runner.expect(SourceControlTarget.resolve(pin: .followTab, none) == nil, "no root, no target")
    }
    runner.test("a worktree tab: the pane views the tab's own tree and names it") {
        let t = SourceControlTarget.resolve(pin: .followTab, input())!
        runner.expect(t.kind, equals: .tab, "kind")
        runner.expect(t.path, equals: "/Users/x/Atlas/.marvin/worktrees/tab-b54", "cwd is the tab's tree")
        runner.expect(t.scopeTitle, equals: "This tab", "scope title")
        runner.expect(t.segmentTitle, equals: "This tab", "segment")
        runner.expect(t.viewingLine, equals: "Viewing: B54 security · marvin/tab/b54 · .marvin/worktrees/tab-b54", "the line the owner asked for")
        runner.expect(t.actionPhrase, equals: "in tab B54 security (marvin/tab/b54)", "what a confirmation says")
        runner.expect(t.canPin, "a tab with its own tree can pin")
        runner.expect(!t.isPinned && !t.differsFromTab && t.notice == nil, "following, nothing odd")
    }
    runner.test("a tab on the shared checkout: the project checkout, same words everywhere") {
        let t = SourceControlTarget.resolve(pin: .followTab, input(tab: "Chat", mode: .shared))!
        runner.expect(t.kind, equals: .project, "kind")
        runner.expect(t.path, equals: "/Users/x/Atlas", "project root")
        runner.expect(t.scopeTitle, equals: "Project checkout", "scope title")
        runner.expect(t.segmentTitle, equals: "Checkout", "segment")
        runner.expect(t.viewingLine, equals: "Viewing: Project checkout · main · ~/Atlas", "line")
        runner.expect(t.actionPhrase, equals: "in the project checkout (main)", "phrase")
        runner.expect(!t.canPin, "nothing to pin away from")
    }
    runner.test("no tab selected reads as the project checkout") {
        let t = SourceControlTarget.resolve(pin: .followTab, input(tab: nil, mode: nil))!
        runner.expect(t.kind, equals: .project, "kind")
        runner.expect(!t.canPin, "no pin")
    }
    runner.test("pinned to the project checkout while a worktree tab is selected: says it is not the tab") {
        let t = SourceControlTarget.resolve(pin: .project, input())!
        runner.expect(t.kind, equals: .project, "kind")
        runner.expect(t.isPinned, "pinned")
        runner.expect(t.differsFromTab, "differs from the selected tab")
        runner.expect(t.canPin, "the control stays so it can be undone")
        runner.expect((t.notice ?? "").contains("B54 security"), "names the tab it is not showing")
        runner.expect(t.segmentTitle, equals: "Checkout", "segment")
    }
    runner.test("a pin to another worktree: named as a worktree, differs from the tab") {
        let pin = SourceControlPin.worktree(path: "/Users/x/Atlas/.marvin/worktrees/tab-zz", branch: "marvin/tab/zz", name: "Fix sync")
        let t = SourceControlTarget.resolve(pin: pin, input())!
        runner.expect(t.kind, equals: .worktree, "kind")
        runner.expect(t.path, equals: "/Users/x/Atlas/.marvin/worktrees/tab-zz", "cwd")
        runner.expect(t.actionPhrase, equals: "in worktree Fix sync (marvin/tab/zz)", "phrase")
        runner.expect(t.differsFromTab, "not the tab's tree")
        let same = SourceControlPin.worktree(path: "/Users/x/Atlas/.marvin/worktrees/tab-b54", branch: "marvin/tab/b54", name: "B54 security")
        runner.expect(SourceControlTarget.resolve(pin: same, input())!.differsFromTab == false, "pinning the tab's own tree changes nothing")
    }
    runner.test("a tab whose worktree is gone never silently falls back: the project is shown with the reason") {
        let t = SourceControlTarget.resolve(pin: .followTab, input(present: false))!
        runner.expect(t.kind, equals: .project, "kind")
        runner.expect((t.notice ?? "").contains("B54 security"), "names the tab")
        runner.expect((t.notice ?? "").contains("not on disk"), "says why")
        runner.expect(t.differsFromTab, "it is not the tab's tree")
    }
    runner.test("a worktree tab with no worktree yet, and a tab whose path is the project root") {
        let none = SourceControlTargetInput(projectRoot: "/Users/x/Atlas", projectName: "Atlas", projectBranch: "main", tabName: "New", tabMode: .worktree, tabTree: nil, tabTreePresent: nil, home: "/Users/x")
        runner.expect((SourceControlTarget.resolve(pin: .followTab, none)!.notice ?? "").contains("no worktree yet"), "no worktree yet")
        let same = input(path: "/Users/x/Atlas")
        runner.expect(SourceControlTarget.resolve(pin: .followTab, same)!.kind, equals: .project, "root path is the project checkout")
    }
    runner.test("a detached HEAD reads as detached") {
        let t = SourceControlTarget.resolve(pin: .followTab, input(branch: nil, tab: nil, mode: nil))!
        runner.expect(t.viewingLine, equals: "Viewing: Project checkout · (detached) · ~/Atlas", "line")
        runner.expect(t.actionPhrase, equals: "in the project checkout ((detached))", "phrase")
    }
}

runner.suite("source control: changes as a tree") {
    func item(_ path: String, _ group: ChangeGroup = .changes, code: String = "M") -> ChangeItem {
        ChangeItem(path: path, group: group, code: code, entryType: group == .untracked ? "untracked" : "ordinary", renamedFrom: nil)
    }
    func ids(_ rows: [ChangeTreeRow]) -> [String] { rows.map(\.id) }

    runner.test("raw porcelain rows split into conflicts, staged, changes and untracked; a half-staged file is in two") {
        let raw = [
            RawChange(path: "a.swift", indexStatus: "M", workingStatus: "M", entryType: "ordinary", renamedFrom: nil),
            RawChange(path: "b.swift", indexStatus: "A", workingStatus: ".", entryType: "ordinary", renamedFrom: nil),
            RawChange(path: "c.swift", indexStatus: ".", workingStatus: "D", entryType: "ordinary", renamedFrom: nil),
            RawChange(path: "d.txt", indexStatus: ".", workingStatus: "?", entryType: "untracked", renamedFrom: nil),
            RawChange(path: "e.swift", indexStatus: "U", workingStatus: "U", entryType: "unmerged", renamedFrom: nil),
        ]
        let g = ChangeTree.partition(raw)
        runner.expect(g[.conflicts]?.map(\.path), equals: ["e.swift"], "conflicts")
        runner.expect(g[.staged]?.map(\.path), equals: ["a.swift", "b.swift"], "staged")
        runner.expect(g[.changes]?.map(\.path), equals: ["a.swift", "c.swift"], "changes — a is in both")
        runner.expect(g[.untracked]?.map(\.path), equals: ["d.txt"], "untracked is its own group")
        runner.expect(g[.staged]?.first?.code, equals: "M", "staged shows the index column")
        runner.expect(g[.changes]?.first?.code, equals: "M", "changes shows the working column")
    }
    runner.test("under the threshold a group opens fully: directories first, then files, single-child chains joined") {
        let items = [item("README.md"), item("Sources/App/Services/Sync.swift"), item("Sources/App/Services/Api.swift"), item("Sources/App/Models/P.swift"), item("docs/deep/er/x.md")]
        let rows = ChangeTree.rows(items: items, group: .changes, filter: "", overrides: [:])
        runner.expect(rows.map { "\($0.depth)\($0.kind == .directory ? "d" : "f") \($0.name)" }, equals: [
            "0d docs/deep/er", "1f x.md",
            "0d Sources/App", "1d Models", "2f P.swift", "1d Services", "2f Api.swift", "2f Sync.swift",
            "0f README.md",
        ], "shape")
        runner.expect(rows.first(where: { $0.name == "Sources/App" })?.count, equals: 3, "a directory counts every file under it")
        runner.expect(rows.first(where: { $0.name == "docs/deep/er" })?.id, equals: "changes|d|docs/deep/er", "id is group + joined path")
    }
    runner.test("a hundred files open collapsed: only the top-level directories show, with counts") {
        var items: [ChangeItem] = []
        for d in 0..<20 { for f in 0..<5 { items.append(item("dir\(d)/sub/file\(f).swift")) } }
        let rows = ChangeTree.rows(items: items, group: .changes, filter: "", overrides: [:])
        runner.expect(rows.count, equals: 20, "20 directories, nothing under them")
        runner.expect(rows.allSatisfy { $0.kind == .directory && $0.collapsed && $0.count == 5 }, "collapsed with their count")
        runner.expect(rows.first?.name, equals: "dir0/sub", "the single-child chain is one row")
    }
    runner.test("a person's toggle beats the default, in both directions") {
        var items: [ChangeItem] = []
        for d in 0..<20 { for f in 0..<5 { items.append(item("dir\(d)/file\(f).swift")) } }
        let opened = ChangeTree.rows(items: items, group: .changes, filter: "", overrides: ["changes|d|dir3": false])
        runner.expect(opened.count, equals: 25, "one directory opened shows its five files")
        let small = [item("a/x.swift"), item("a/y.swift"), item("b/z.swift")]
        let closed = ChangeTree.rows(items: small, group: .changes, filter: "", overrides: ["changes|d|a": true])
        runner.expect(ids(closed), equals: ["changes|d|a", "changes|d|b", "changes|f|b/z.swift"], "a closed one hides its files")
    }
    runner.test("a filter shows only matches, fully opened, whatever was collapsed") {
        var items: [ChangeItem] = []
        for d in 0..<20 { for f in 0..<5 { items.append(item("dir\(d)/file\(f).swift")) } }
        let rows = ChangeTree.rows(items: items, group: .changes, filter: "DIR7 file3", overrides: ["changes|d|dir7": true])
        runner.expect(ids(rows), equals: ["changes|d|dir7", "changes|f|dir7/file3.swift"], "every token must match, case-insensitively")
        runner.expect(ChangeTree.rows(items: items, group: .changes, filter: "zzz", overrides: [:]).isEmpty, "no match, no rows")
        runner.expect(ChangeTree.filter(items, query: "  ").count, equals: 100, "blank filter keeps everything")
    }
    runner.test("the flat list: a header per group with its count, closed groups hide their rows") {
        let groups: [(ChangeGroup, [ChangeItem])] = [
            (.staged, [item("a.swift", .staged)]),
            (.changes, [item("b/c.swift"), item("b/d.swift")]),
            (.untracked, []),
        ]
        let rows = ChangeTree.flatten(groups: groups, filter: "", collapsedGroups: ["changes"], overrides: [:])
        runner.expect(rows.map(\.id), equals: ["g|staged", "staged|f|a.swift", "g|changes"], "empty groups are omitted")
        runner.expect(rows.first(where: { $0.id == "g|changes" })?.count, equals: 2, "count of the closed group still shows")
        runner.expect(rows.first(where: { $0.id == "g|changes" })?.collapsed, equals: true, "closed")
    }
    runner.test("paths for an action: a file, a directory, a whole group") {
        let items = [item("a/x.swift"), item("a/b/y.swift"), item("c/z.swift")]
        runner.expect(ChangeTree.paths(under: "a", in: items), equals: ["a/x.swift", "a/b/y.swift"], "a directory takes its subtree, not its sibling prefix")
        runner.expect(ChangeTree.paths(under: "a/b", in: items), equals: ["a/b/y.swift"], "nested")
        let prefix = [item("app/x.swift"), item("a/y.swift")]
        runner.expect(ChangeTree.paths(under: "a", in: prefix), equals: ["a/y.swift"], "a/ is not app/")
    }
    runner.test("arrow keys: down and up clamp, home and end jump, nothing selected starts at the edge") {
        let rows = ChangeTree.flatten(groups: [(.changes, [item("a/x.swift"), item("a/y.swift"), item("z.swift")])], filter: "", collapsedGroups: [], overrides: [:])
        // g|changes, d a, f x, f y, f z
        runner.expect(ChangeTree.move(.down, from: nil, rows: rows), equals: .select("g|changes"), "down from nothing")
        runner.expect(ChangeTree.move(.up, from: nil, rows: rows), equals: .select("changes|f|z.swift"), "up from nothing")
        runner.expect(ChangeTree.move(.down, from: "changes|d|a", rows: rows), equals: .select("changes|f|a/x.swift"), "down")
        runner.expect(ChangeTree.move(.down, from: "changes|f|z.swift", rows: rows), equals: .select("changes|f|z.swift"), "clamped at the end")
        runner.expect(ChangeTree.move(.up, from: "g|changes", rows: rows), equals: .select("g|changes"), "clamped at the start")
        runner.expect(ChangeTree.move(.end, from: "g|changes", rows: rows), equals: .select("changes|f|z.swift"), "end")
        runner.expect(ChangeTree.move(.home, from: "changes|f|z.swift", rows: rows), equals: .select("g|changes"), "home")
    }
    runner.test("five thousand changed files build their list in a few milliseconds (measured, printed)") {
        var many: [ChangeItem] = []
        for d in 0..<400 { for f in 0..<12 { many.append(item("pkg\(d % 40)/mod\(d)/sub/file\(f).swift")) } }
        let start = Date()
        var rows = 0
        for _ in 0..<20 {
            rows = ChangeTree.flatten(groups: [(.changes, many)], filter: "", collapsedGroups: [], overrides: [:]).count
        }
        let closedMs = Date().timeIntervalSince(start) * 1000 / 20
        let open = Date()
        let all = ChangeTree.rows(items: many, group: .changes, filter: "", overrides: [:], autoCollapseAbove: .max).count
        let openMs = Date().timeIntervalSince(open) * 1000
        print("[measure] 4,800 files: closed list \(rows) rows in \(String(format: "%.1f", closedMs)) ms; fully open \(all) rows in \(String(format: "%.1f", openMs)) ms")
        runner.expect(rows < 100, "a group of thousands opens closed: a few dozen rows, not thousands")
        runner.expect(closedMs < 250, "the closed list is cheap enough to rebuild on a keypress")
    }
    runner.test("left and right: collapse and expand, step into children, step out to the parent") {
        let rows = ChangeTree.flatten(groups: [(.changes, [item("a/x.swift"), item("z.swift")])], filter: "", collapsedGroups: [], overrides: [:])
        runner.expect(ChangeTree.move(.left, from: "changes|d|a", rows: rows), equals: .toggle(id: "changes|d|a", collapse: true), "left closes an open directory")
        runner.expect(ChangeTree.move(.right, from: "changes|d|a", rows: rows), equals: .select("changes|f|a/x.swift"), "right on an open directory steps in")
        runner.expect(ChangeTree.move(.left, from: "changes|f|a/x.swift", rows: rows), equals: .select("changes|d|a"), "left on a file goes to its directory")
        runner.expect(ChangeTree.move(.left, from: "changes|f|z.swift", rows: rows), equals: .select("g|changes"), "a root file's parent is the group")
        runner.expect(ChangeTree.move(.right, from: "changes|f|z.swift", rows: rows), equals: .none, "right on a file does nothing")
        let closed = ChangeTree.flatten(groups: [(.changes, [item("a/x.swift")])], filter: "", collapsedGroups: [], overrides: ["changes|d|a": true])
        runner.expect(ChangeTree.move(.right, from: "changes|d|a", rows: closed), equals: .toggle(id: "changes|d|a", collapse: false), "right opens a closed directory")
        runner.expect(ChangeTree.move(.left, from: "g|changes", rows: rows), equals: .toggle(id: "g|changes", collapse: true), "left on a group closes it")
    }
}

runner.suite("source control: the project's worktrees") {
    func line(_ slug: String, _ state: String, dirty: Bool = false, present: Bool = true, at: String? = nil, commits: Int = 1, files: Int = 2, task: String = "", added: Int? = nil, removed: Int? = nil, merged: String? = nil) -> WorktreeLine {
        WorktreeLine(slug: slug, branch: "marvin/tab/\(slug)", task: task, state: state, commits: commits, filesChanged: files, dirty: dirty, checkoutPresent: present, mergedInto: merged, lastCommitAt: at, added: added, removed: removed)
    }
    let mixed: [WorktreeLine] = [
        line("r-old", "ready", at: "2026-11-20T10:00:00Z", added: 10, removed: 2),
        line("r-new", "ready", at: "2026-11-24T10:00:00Z"),
        line("run", "running", commits: 0, files: 0),
        line("tab-a", "session", dirty: true),
        line("tab-b", "session"),
        line("m1", "merged", merged: "main"),
        line("e1", "empty", commits: 0, files: 0),
        line("e2", "empty", dirty: true, commits: 0, files: 0),
    ]

    runner.test("sections follow what a person does next: ready, building, open tabs, spent") {
        let s = WorktreeSections.make(mixed)
        runner.expect(s.map(\.id), equals: ["ready", "building", "tabs", "spent"], "order")
        runner.expect(s.map(\.title), equals: ["Ready to merge", "Building", "Open tabs", "Merged or empty"], "titles")
        runner.expect(s.map { $0.rows.count }, equals: [2, 2, 2, 2], "an empty branch with uncommitted work is still being built, not spent")
        runner.expect(s.map(\.collapsedByDefault), equals: [false, false, false, true], "only spent branches start closed")
    }
    runner.test("newest tip first inside a section, and a section with nothing is omitted") {
        let s = WorktreeSections.make(mixed)
        runner.expect(s[0].rows.map(\.slug), equals: ["r-new", "r-old"], "newest first")
        runner.expect(WorktreeSections.make([line("x", "ready")]).map(\.id), equals: ["ready"], "only ready")
        runner.expect(WorktreeSections.make([]).isEmpty, "none")
    }
    runner.test("one visible action per row: merge for a ready branch, view for a tab with a checkout, none for spent ones") {
        let s = WorktreeSections.make(mixed)
        runner.expect(s[0].rows[0].primary, equals: .merge, "ready")
        runner.expect(s[2].rows[0].primary, equals: .viewChanges, "tab")
        runner.expect(s[3].rows[0].primary, equals: .none, "spent")
        let gone = WorktreeSections.make([line("g", "session", present: false)])
        runner.expect(gone[0].rows[0].primary, equals: .none, "no checkout, nothing to view")
    }
    runner.test("dropping a checkout is offered only where nothing is lost: never for an open tab or a running build") {
        let s = WorktreeSections.make(mixed)
        runner.expect(s[0].rows[0].menu.contains(.dropCheckout), "ready: can drop")
        runner.expect(!s[1].rows[0].menu.contains(.dropCheckout), "building: no")
        runner.expect(!s[2].rows[0].menu.contains(.dropCheckout), "tab: no")
        runner.expect(s[3].rows[0].menu.contains(.dropCheckout), "spent: can drop")
        let noCheckout = WorktreeSections.make([line("g", "ready", present: false)])
        runner.expect(!noCheckout[0].rows[0].menu.contains(.dropCheckout) && !noCheckout[0].rows[0].menu.contains(.reveal), "no checkout on disk, nothing to drop or reveal")
    }
    runner.test("row text: the task is the title, the secondary line is what it holds") {
        let r = WorktreeSections.make([line("a", "ready", commits: 3, files: 5, task: "Fix body replay", added: 61, removed: 9)])[0].rows[0]
        runner.expect(r.title, equals: "Fix body replay", "title")
        runner.expect(r.subtitle, equals: "3 commits, 5 files · +61 −9", "subtitle")
        let b = WorktreeSections.make([line("b", "ready", commits: 1, files: 1)])[0].rows[0]
        runner.expect(b.title, equals: "marvin/tab/b", "no task: the branch")
        runner.expect(b.subtitle, equals: "1 commit, 1 file", "singular")
        let m = WorktreeSections.make([line("m", "merged", merged: "main")])[0].rows[0]
        runner.expect(m.subtitle, equals: "merged into main", "merged")
        let run = WorktreeSections.make([line("r", "running")])[0].rows[0]
        runner.expect(run.subtitle, equals: "building…", "running")
    }
    runner.test("the summary and what the integrate menu may offer") {
        runner.expect(WorktreeSections.summary(mixed), equals: "2 ready · 2 building · 2 open tabs · 2 spent", "summary")
        runner.expect(WorktreeSections.summary([]), equals: "No worktrees", "none")
        let a = WorktreeSections.integration(mixed)
        runner.expect(a.readyCount, equals: 2, "ready")
        runner.expect(a.canMergeAll && a.canPrepareMR, "two ready: both")
        runner.expect(a.spentCount, equals: 2, "spent (the dirty empty one is not)")
        let one = WorktreeSections.integration([line("x", "ready")])
        runner.expect(!one.canMergeAll && one.canPrepareMR, "one ready: a plain merge covers it, MR still possible")
        runner.expect(!WorktreeSections.integration([line("x", "session")]).canPrepareMR, "nothing ready")
    }
}

runner.suite("source control: what a confirmation says") {
    let tab = "in tab B54 security (marvin/tab/b54)"
    runner.test("a discard names the count, the tree, and that it cannot be undone") {
        let t = SourceControlConfirmText.discard(count: 3, untracked: false, target: tab)
        runner.expect(t.title, equals: "Discard 3 files in tab B54 security (marvin/tab/b54)?", "title")
        runner.expect(t.confirmLabel, equals: "Discard 3 files", "button")
        runner.expect(t.message.contains("cannot be undone"), "says so")
        let one = SourceControlConfirmText.discard(count: 1, untracked: false, target: tab)
        runner.expect(one.title.hasPrefix("Discard 1 file in"), "singular")
    }
    runner.test("deleting untracked files says git has no copy") {
        let t = SourceControlConfirmText.discard(count: 2, untracked: true, target: "in the project checkout (main)")
        runner.expect(t.title, equals: "Delete 2 untracked files in the project checkout (main)?", "title")
        runner.expect(t.message.contains("no copy"), "no copy anywhere")
        runner.expect(t.confirmLabel, equals: "Delete 2 files", "button")
    }
    runner.test("a force-push names the tree and the lease") {
        let t = SourceControlConfirmText.forcePush(target: tab)
        runner.expect(t.title, equals: "Force-push in tab B54 security (marvin/tab/b54)?", "title")
        runner.expect(t.message.contains("cannot be undone"), "irreversible")
        runner.expect(t.message.contains("someone pushed"), "the lease")
    }
    runner.test("merge all names the target branch and says nothing is pushed") {
        let t = SourceControlConfirmText.mergeAll(readyCount: 3, targetBranch: "main")
        runner.expect(t.title, equals: "Merge 3 finished branches into main?", "title")
        runner.expect(t.message.contains("Nothing is pushed"), "local only")
        runner.expect(t.message.contains("first conflict"), "stops at a conflict")
        runner.expect(t.confirmLabel, equals: "Merge 3 branches", "button")
        runner.expect(SourceControlConfirmText.mergeAll(readyCount: 3, targetBranch: nil).title.contains("the current branch"), "unknown branch still reads")
    }
    runner.test("reclaiming says what is kept and what is removed") {
        let t = SourceControlConfirmText.sweep(spentCount: 4)
        runner.expect(t.title, equals: "Remove 4 spent checkouts and their branches?", "title")
        runner.expect(t.message.contains("Unmerged work and uncommitted changes are never touched"), "the guard")
        runner.expect(SourceControlConfirmText.sweep(spentCount: 1).title, equals: "Remove 1 spent checkout and its branch?", "singular")
    }
    runner.test("dropping a checkout keeps the branch and says so") {
        let t = SourceControlConfirmText.dropCheckout(branch: "marvin/tab/x")
        runner.expect(t.title, equals: "Remove the checkout of marvin/tab/x?", "title")
        runner.expect(t.message.contains("branch stays"), "branch kept")
    }
}

runner.suite("source control: a selected file's diff preview") {
    func hunk(_ n: Int, adds: Int, dels: Int) -> String {
        var s = "@@ -\(n * 100),\(dels) +\(n * 100),\(adds) @@ func f\(n)\n"
        for i in 0..<dels { s += "-old \(n) \(i)\n" }
        for i in 0..<adds { s += "+new \(n) \(i)\n" }
        return s
    }
    let text = "diff --git a/f b/f\nindex 1..2 100644\n--- a/f\n+++ b/f\n" + hunk(1, adds: 20, dels: 10) + hunk(2, adds: 5, dels: 5)

    runner.test("the preview is capped, counts the whole file, and says how much it left out") {
        let p = DiffPreview.make(UnifiedDiff.parse(text)!, maxRows: 12)
        runner.expect(p.rows.count, equals: 12, "capped")
        runner.expect(p.additions, equals: 25, "additions of the whole diff")
        runner.expect(p.deletions, equals: 15, "deletions of the whole diff")
        runner.expect(p.hiddenRows, equals: (1 + 30) + (1 + 10) - 12, "hunk bars and lines not shown")
        runner.expect(p.summary, equals: "+25 −15", "summary")
    }
    runner.test("a short diff is shown whole and a binary or empty one has a reason instead of rows") {
        let p = DiffPreview.make(UnifiedDiff.parse("diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,1 +1,1 @@\n-a\n+b\n")!, maxRows: 12)
        runner.expect(p.hiddenRows, equals: 0, "nothing hidden")
        runner.expect(p.rows.count, equals: 3, "bar + two lines")
        runner.expect(DiffPreview.empty(binary: true, truncated: false, empty: false), equals: "Binary file — open the diff to see its size.", "binary")
        runner.expect(DiffPreview.empty(binary: false, truncated: true, empty: false), equals: "Over 2 MB — too large to preview.", "truncated")
        runner.expect(DiffPreview.empty(binary: false, truncated: false, empty: true), equals: "No changes in this view.", "empty")
        runner.expect(DiffPreview.empty(binary: false, truncated: false, empty: false) == nil, "has content")
    }
    runner.test("a 40,000-line diff parses and previews quickly (the app runs it off the main actor regardless)") {
        var big = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,20000 +1,20000 @@\n"
        for i in 0..<20_000 { big += "-removed line \(i) with a little text to make it realistic\n+added line \(i) with a little text to make it realistic\n" }
        let start = Date()
        let p = DiffPreview.make(UnifiedDiff.parse(big)!, maxRows: 14)
        let ms = Date().timeIntervalSince(start) * 1000
        print("[measure] parse + preview of a \(big.utf8.count / 1024) KB diff: \(Int(ms)) ms")
        runner.expect(p.rows.count, equals: 14, "capped")
        runner.expect(p.additions, equals: 20_000, "all counted")
        runner.expect(ms < 5000, "finishes (the number is printed above)")
    }
}

runner.suite("source control: collapsed groups survive") {
    runner.test("first launch: spent worktrees, the graph and stashes start closed; everything else open") {
        let c = SourceControlCollapse.initial(stored: nil)
        runner.expect(c, equals: ["worktrees.spent", "section.history", "section.stashes"], "defaults")
    }
    runner.test("a stored set wins, even an empty one (the person opened everything)") {
        runner.expect(SourceControlCollapse.initial(stored: []), equals: [], "empty is a choice")
        runner.expect(SourceControlCollapse.initial(stored: ["staged"]), equals: ["staged"], "stored")
    }
    runner.test("toggling is a flip and encodes to a stable order") {
        runner.expect(SourceControlCollapse.toggled("staged", in: ["b", "a"]), equals: ["a", "b", "staged"], "closed")
        runner.expect(SourceControlCollapse.toggled("a", in: ["a", "b"]), equals: ["b"], "opened")
        runner.expect(SourceControlCollapse.encode(["b", "a"]), equals: ["a", "b"], "sorted for storage")
    }
}

runner.suite("menu placement (R2-17)") {
    func item(_ id: String) -> MenuPlacement.Item? { MenuPlacement.item(id) }

    runner.test("Check for Updates is in the app menu, not Window") {
        runner.expect(item("help.checkUpdates")?.menu, equals: "MARVIN", "app menu")
        runner.expect(item("help.checkUpdates")?.previousMenu, equals: "Window", "recorded as moved from Window")
    }
    runner.test("Keyboard Shortcuts and diagnostics are in Help, and ⌘/ still works") {
        runner.expect(item("help.shortcuts")?.menu, equals: "Help", "shortcuts sheet")
        runner.expect(item("help.shortcuts")?.shortcut, equals: "⌘/", "same key")
        runner.expect(item("help.copyDiagnostics")?.menu, equals: "Help", "diagnostics")
    }
    runner.test("session stepping sits in Window with the keys it had") {
        runner.expect(item("file.previousSession")?.menu, equals: "Window", "previous")
        runner.expect(item("file.previousSession")?.shortcut, equals: "⇧⌘[", "previous key kept")
        runner.expect(item("file.nextSession")?.shortcut, equals: "⇧⌘]", "next key kept")
        runner.expect(item("go.nextTabNeedingMe")?.menu, equals: "Window", "out of the code-navigation Go menu")
        runner.expect(item("go.nextTabNeedingMe")?.shortcut, equals: "⌥⌘]", "key kept")
    }
    runner.test("Show MARVIN gets ⌘0 and no other command has it") {
        runner.expect(item("window.showMarvin")?.shortcut, equals: "⌘0", "main-window key")
        let keys = MenuPlacement.table.compactMap(\.shortcut)
        runner.expect(Set(keys).count, equals: keys.count, "no two placed commands share a key")
    }
    runner.test("every placed item names a menu the registry can render") {
        let known: Set<String> = ["MARVIN", "File", "Edit", "Selection", "View", "Go", "Run", "Terminal", "Window", "Help"]
        for i in MenuPlacement.table { runner.expect(known.contains(i.menu), "\(i.id) -> \(i.menu)") }
    }
}

runner.suite("source control tree label (R2-12)") {
    runner.test("a worktree tab: the pane says it shows the project, not the tab's tree") {
        let l = SourceControlTreeLabel.make(
            projectBranch: "feature/s00", tabTitle: "B54 security", tabIsWorktree: true, tabBranch: "marvin/tab/b54")
        runner.expect(l.kind, equals: .otherTree, "kind")
        runner.expect(l.headline, equals: "Project checkout, not the selected tab", "headline")
        runner.expect((l.detail ?? "").contains("B54 security"), "names the tab")
        runner.expect((l.detail ?? "").contains("marvin/tab/b54"), "names the tab's branch")
        runner.expect((l.detail ?? "").contains("feature/s00"), "names the project's branch")
        runner.expect(l.commitHelp.contains("feature/s00"), "commit help names the branch it commits on")
        runner.expect(l.commitHelp.contains("not in the selected tab's worktree"), "and says what it does not touch")
    }
    runner.test("a shared-checkout tab or no tab: the same tree, nothing to warn about") {
        let shared = SourceControlTreeLabel.make(projectBranch: "main", tabTitle: "Chat", tabIsWorktree: false, tabBranch: nil)
        runner.expect(shared.kind, equals: .sameTree, "shared")
        runner.expect(shared.headline, equals: "Project checkout", "headline")
        let none = SourceControlTreeLabel.make(projectBranch: "main", tabTitle: nil, tabIsWorktree: false, tabBranch: nil)
        runner.expect(none.detail == nil, "no tab, no sentence about it")
    }
    runner.test("an untitled worktree tab and a detached HEAD still read") {
        let l = SourceControlTreeLabel.make(projectBranch: nil, tabTitle: "  ", tabIsWorktree: true, tabBranch: nil)
        runner.expect((l.detail ?? "").hasPrefix("The selected tab works in its own worktree."), "fallback name")
        runner.expect(l.commitHelp.contains("(detached)"), "detached HEAD named")
    }
}

runner.suite("skill row description (R2-15)") {
    runner.test("a real description is shown as is") {
        let d = SkillRowDescription.display("  Make PDFs.  ")
        runner.expect(d.text, equals: "Make PDFs.", "trimmed")
        runner.expect(!d.isPlaceholder, "not a placeholder")
    }
    runner.test("nothing, whitespace, or a bare block-scalar marker shows the neutral placeholder") {
        for raw in ["", "   ", ">", "|", ">-", "|-", ">+"] {
            let d = SkillRowDescription.display(raw)
            runner.expect(d.isPlaceholder, "'\(raw)' is a placeholder")
            runner.expect(d.text, equals: "No description", "text for '\(raw)'")
        }
    }
    runner.test("a description that merely starts with > is not a marker") {
        runner.expect(!SkillRowDescription.display(">> redirects stdout").isPlaceholder, "real text")
    }
}

// MARK: - context-band (ADR-0022 §2)
//
// Pin the four-band ramp boundaries. Tuned for Sonnet 4.x's 200K
// window and the user's reported pain point at ~145K.

runner.suite("context-band") {
    runner.test("band boundaries — 40K / 80K / 140K") {
        runner.expect(ContextUsageReader.band(forTokens: 0) == .healthy, "0 → healthy")
        runner.expect(ContextUsageReader.band(forTokens: 39_999) == .healthy, "39_999 → healthy")
        runner.expect(ContextUsageReader.band(forTokens: 40_000) == .climbing, "40_000 → climbing")
        runner.expect(ContextUsageReader.band(forTokens: 79_999) == .climbing, "79_999 → climbing")
        runner.expect(ContextUsageReader.band(forTokens: 80_000) == .high, "80_000 → high")
        runner.expect(ContextUsageReader.band(forTokens: 139_999) == .high, "139_999 → high")
        runner.expect(ContextUsageReader.band(forTokens: 140_000) == .critical, "140_000 → critical")
        runner.expect(ContextUsageReader.band(forTokens: 200_000) == .critical, "200_000 → critical")
    }

    runner.test("window-relative band scales to the model's window") {
        // 200K window — fractions land on the legacy 40K/80K/140K marks.
        runner.expect(ContextUsageReader.band(forTokens: 39_999, window: 200_000) == .healthy, "200K: 39_999 → healthy")
        runner.expect(ContextUsageReader.band(forTokens: 80_000, window: 200_000) == .high, "200K: 80_000 → high")
        runner.expect(ContextUsageReader.band(forTokens: 140_000, window: 200_000) == .critical, "200K: 140_000 → critical")
        // 1M window — 140K is now only 14%, comfortably healthy.
        runner.expect(ContextUsageReader.band(forTokens: 140_000, window: 1_000_000) == .healthy, "1M: 140_000 → healthy")
        runner.expect(ContextUsageReader.band(forTokens: 450_000, window: 1_000_000) == .high, "1M: 450K → high")
        runner.expect(ContextUsageReader.band(forTokens: 750_000, window: 1_000_000) == .critical, "1M: 750K → critical")
        // Degenerate window falls back to 200K.
        runner.expect(ContextUsageReader.band(forTokens: 150_000, window: 0) == .critical, "0 window → 200K fallback")
    }

    runner.test("contextWindow resolves the [1m] marker") {
        runner.expect(ContextUsageReader.contextWindow(forModelId: "claude-opus-4-8[1m]") == 1_000_000, "[1m] → 1M")
        runner.expect(ContextUsageReader.contextWindow(forModelId: "claude-opus-4-8") == 200_000, "plain → 200K")
        runner.expect(ContextUsageReader.contextWindow(forModelId: nil) == 200_000, "nil → 200K")
    }

    runner.test("band hint copy is stable") {
        runner.expect(ContextBand.healthy.hint, equals: "Context healthy", "healthy hint")
        runner.expect(ContextBand.climbing.hint, equals: "Climbing — long sessions slow", "climbing hint")
        runner.expect(ContextBand.high.hint, equals: "High — decisions getting slow", "high hint")
        runner.expect(ContextBand.critical.hint, equals: "Approaching limit — start a new session", "critical hint")
    }
}

// MARK: - tool-use-counter (2026-05-27 graphify-drift audit)
//
// Pin the cli.event parser and the band classifier. The audit found
// that MARVIN was treating `graph_search` as a fancier grep and
// bypassing the rest of the graphify protocol, producing ~7:1 file-ops
// to graph-ops drift across a week of sessions. This chip surfaces
// that ratio live; the band thresholds are tuned for the observed
// drift profile.

runner.suite("tool-use-counter-parse") {
    runner.test("non-assistant events return zero delta") {
        let json = #"{"type":"system","subtype":"init","session_id":"s1"}"#
        let delta = ToolUseCounter.deltaForCliEvent(Data(json.utf8))
        runner.expect(delta, equals: ToolUseCounts(), "system event → zero delta")
    }

    runner.test("graph_summary counts in both totals") {
        let json = #"""
        {"type":"assistant","message":{"content":[
          {"type":"tool_use","name":"mcp__marvin-graph__graph_summary","id":"a"}
        ]}}
        """#
        let delta = ToolUseCounter.deltaForCliEvent(Data(json.utf8))
        runner.expect(delta.graphCalls, equals: 1, "counts toward graph total")
        runner.expect(delta.graphSummaryCalls, equals: 1, "and toward summary total")
        runner.expect(delta.fileReadCalls, equals: 0, "not a file read")
    }

    runner.test("graph_search counts as graph but NOT as summary") {
        let json = #"""
        {"type":"assistant","message":{"content":[
          {"type":"tool_use","name":"mcp__marvin-graph__graph_search","id":"a"}
        ]}}
        """#
        let delta = ToolUseCounter.deltaForCliEvent(Data(json.utf8))
        runner.expect(delta.graphCalls, equals: 1, "graph_search is a graph call")
        runner.expect(delta.graphSummaryCalls, equals: 0, "but NOT a summary call")
    }

    runner.test("Read/Grep/Glob count as file reads") {
        let json = #"""
        {"type":"assistant","message":{"content":[
          {"type":"tool_use","name":"Read","id":"a"},
          {"type":"tool_use","name":"Grep","id":"b"},
          {"type":"tool_use","name":"Glob","id":"c"}
        ]}}
        """#
        let delta = ToolUseCounter.deltaForCliEvent(Data(json.utf8))
        runner.expect(delta.fileReadCalls, equals: 3, "all three count")
        runner.expect(delta.graphCalls, equals: 0, "none are graph calls")
    }

    runner.test("Bash / Edit / Write do NOT count") {
        let json = #"""
        {"type":"assistant","message":{"content":[
          {"type":"tool_use","name":"Bash","id":"a"},
          {"type":"tool_use","name":"Edit","id":"b"},
          {"type":"tool_use","name":"Write","id":"c"}
        ]}}
        """#
        let delta = ToolUseCounter.deltaForCliEvent(Data(json.utf8))
        runner.expect(delta, equals: ToolUseCounts(), "mutators are off-axis for this chip")
    }
}

runner.suite("tool-use-counter-band") {
    runner.test("low totals → idle") {
        let band = ToolUseCounter.band(ToolUseCounts(graphCalls: 1, fileReadCalls: 2, graphSummaryCalls: 0))
        runner.expect(band == .idle, "3 total → idle")
    }

    runner.test("balanced ratio → healthy") {
        let band = ToolUseCounter.band(ToolUseCounts(graphCalls: 5, fileReadCalls: 10, graphSummaryCalls: 1))
        runner.expect(band == .healthy, "2:1 file:graph with orient → healthy")
    }

    runner.test("ratio above 4:1 → drifting") {
        let band = ToolUseCounter.band(ToolUseCounts(graphCalls: 2, fileReadCalls: 12, graphSummaryCalls: 1))
        runner.expect(band == .drifting, "6:1 file:graph → drifting")
    }

    runner.test("ratio above 8:1 → critical") {
        let band = ToolUseCounter.band(ToolUseCounts(graphCalls: 2, fileReadCalls: 20, graphSummaryCalls: 1))
        runner.expect(band == .critical, "10:1 file:graph → critical")
    }

    runner.test("no graph_summary after 10 reads → drifting (orient-missing rule)") {
        let band = ToolUseCounter.band(ToolUseCounts(graphCalls: 5, fileReadCalls: 10, graphSummaryCalls: 0))
        runner.expect(band == .drifting, "10 reads with 0 summary trips the orient check")
    }

    runner.test("no graph_summary after 20 reads → critical (orient-missing rule)") {
        let band = ToolUseCounter.band(ToolUseCounts(graphCalls: 8, fileReadCalls: 20, graphSummaryCalls: 0))
        runner.expect(band == .critical, "20 reads with 0 summary tips to critical")
    }

    runner.test("zero graph calls but reads under 10 → idle / healthy") {
        // Edge case: a turn with 4 reads and 0 graph calls is below the
        // "idle" floor (< 5 total) so we don't flag it.
        let band = ToolUseCounter.band(ToolUseCounts(graphCalls: 0, fileReadCalls: 4, graphSummaryCalls: 0))
        runner.expect(band == .idle, "below total floor → idle, no signal")
    }
}

// MARK: - scope-met (ADR-0022 §3)
//
// Pin the Scope-met sentinel detector. The personality emits an
// HTML-comment marker on every real-work turn close so the chat UI
// can render the session-hygiene chip strip reliably regardless of
// personality wording drift. Detection is substring match — the
// sentinel string is unique enough that an accidental occurrence in
// normal prose is essentially impossible.

runner.suite("scope-met") {
    runner.test("sentinel is detected in canonical Phase-7 close") {
        let text = """
        **Scope met:**
        - Wired the X handler
        - Added the Y test

        Anything else, or should I stop?
        <!-- marvin:scope-met -->
        """
        runner.expect(ScopeMetDetector.isPresent(in: text), "canonical close detected")
    }

    runner.test("plain prose does NOT match") {
        let text = """
        I think we should next address scope but I'm not sure
        what you mean by met.
        """
        runner.expect(!ScopeMetDetector.isPresent(in: text), "false positive guard")
    }

    runner.test("sentinel survives leading/trailing whitespace") {
        let text = "   \n\n<!-- marvin:scope-met -->   \n  "
        runner.expect(ScopeMetDetector.isPresent(in: text), "whitespace-tolerant")
    }

    runner.test("the sentinel is stripped from what is displayed, and only the sentinel") {
        let text = "**Scope met:** done. Anything else, or should I stop?\n\n<!-- marvin:scope-met -->"
        runner.expect(
            ScopeMetDetector.displayText(text),
            equals: "**Scope met:** done. Anything else, or should I stop?",
            "marker and the blank line before it are gone"
        )
        runner.expect(ScopeMetDetector.displayText("plain reply"), equals: "plain reply", "no sentinel: unchanged")
        runner.expect(
            ScopeMetDetector.displayText("a <!-- other comment --> b"),
            equals: "a <!-- other comment --> b",
            "other HTML comments are left alone"
        )
        let quoted = "End a turn with `<!-- marvin:scope-met -->` so the strip appears."
        runner.expect(ScopeMetDetector.displayText(quoted), equals: quoted, "a sentinel quoted mid-prose is not the marker")
        runner.expect(
            ScopeMetDetector.displayText("  \n<!-- marvin:scope-met -->  \n "),
            equals: "",
            "a message that is only the sentinel displays as empty"
        )
    }

    runner.test("a sentinel under a stated scope-not-met does NOT match") {
        // 2026-09-29: a tab ended "Scope is not met. Bullets 1 and 3 haven't
        // happened." and appended the sentinel anyway.
        let text = "Scope is not met. Bullets 1 and 3 haven't happened.\n\n<!-- marvin:scope-met -->"
        runner.expect(!ScopeMetDetector.isPresent(in: text), "not-met wins over the sentinel")
        let bold = "**Scope not met:** the IT never ran.\n<!-- marvin:scope-met -->"
        runner.expect(!ScopeMetDetector.isPresent(in: bold), "bold not-met lead")
        let isnt = "The scope isn't met yet: web screens remain.\n<!-- marvin:scope-met -->"
        runner.expect(!ScopeMetDetector.isPresent(in: isnt), "isn't met")
    }

    runner.test("summary extracts bullets joined with semicolons") {
        let text = """
        **Scope met:**
        - Wired the X handler
        - Added the Y test
        - Verified Z behaviour locally

        Anything else, or should I stop?
        <!-- marvin:scope-met -->
        """
        let summary = ScopeMetSummary.extract(from: text)
        runner.expect(summary.contains("Wired the X handler"), "first bullet")
        runner.expect(summary.contains("Added the Y test"), "second bullet")
        runner.expect(summary.contains("Verified Z behaviour locally"), "third bullet")
        runner.expect(summary.contains(";"), "bullets joined with semicolons")
    }

    runner.test("summary handles fast-path one-liner close") {
        let text = "scope met: dropped the dead exception clause"
        let summary = ScopeMetSummary.extract(from: text)
        runner.expect(!summary.isEmpty, "fallback path emits something")
        runner.expect(summary.contains("dropped the dead"), "preserves the message body")
    }

    runner.test("summary is prefixed with an ISO date") {
        let text = """
        **Scope met:**
        - Did the thing
        <!-- marvin:scope-met -->
        """
        let summary = ScopeMetSummary.extract(from: text)
        // YYYY-MM-DD prefix; we don't pin the exact date but check
        // shape (4 digits + dash + 2 + dash + 2).
        let prefix = String(summary.prefix(10))
        let parts = prefix.components(separatedBy: "-")
        runner.expect(parts.count == 3, "ISO-date shape")
        runner.expect(parts[0].count == 4, "year is 4 digits")
        runner.expect(parts[1].count == 2, "month is 2 digits")
        runner.expect(parts[2].count == 2, "day is 2 digits")
    }
}

runner.suite("DurationFormat") {
    runner.test("sub-second renders fractional") {
        runner.expect(DurationFormat.humanize(ms: 0), equals: "0.00s", "0ms")
        runner.expect(DurationFormat.humanize(ms: 420), equals: "0.42s", "420ms")
        runner.expect(DurationFormat.humanize(ms: 999), equals: "1s", "999ms rounds up")
    }

    runner.test("under a minute shows seconds only") {
        runner.expect(DurationFormat.humanize(ms: 1_000), equals: "1s", "1s exact")
        runner.expect(DurationFormat.humanize(ms: 12_300), equals: "12s", "12.3s rounds down")
        runner.expect(DurationFormat.humanize(ms: 12_500), equals: "13s", "12.5s rounds up")
        runner.expect(DurationFormat.humanize(ms: 59_499), equals: "59s", "just under 1m")
    }

    runner.test("under an hour shows m + s") {
        runner.expect(DurationFormat.humanize(ms: 60_000), equals: "1m 0s", "1m exact")
        runner.expect(DurationFormat.humanize(ms: 75_000), equals: "1m 15s", "1m 15s")
        runner.expect(DurationFormat.humanize(ms: 258_167), equals: "4m 18s", "the screenshot case")
        runner.expect(DurationFormat.humanize(ms: 3_599_000), equals: "59m 59s", "just under 1h")
    }

    runner.test("an hour and over shows h + m + s") {
        runner.expect(DurationFormat.humanize(ms: 3_600_000), equals: "1h 0m 0s", "1h exact")
        runner.expect(DurationFormat.humanize(ms: 630_885), equals: "10m 31s", "the original screenshot case")
        runner.expect(DurationFormat.humanize(ms: 7_290_000), equals: "2h 1m 30s", "2h 1m 30s")
        runner.expect(DurationFormat.humanize(ms: 90_061_000), equals: "25h 1m 1s", "longer than a day still renders")
    }

    runner.test("negative is clamped to zero") {
        runner.expect(DurationFormat.humanize(ms: -1), equals: "0.00s", "-1ms → 0.00s")
        runner.expect(DurationFormat.humanize(ms: -5_000), equals: "0.00s", "-5s → 0.00s")
    }
}

// Fixed zone so the assertions don't depend on the test machine's TZ.
private let utc = TimeZone(identifier: "UTC")!

runner.suite("ClockFormat") {
    runner.test("ISO with fractional seconds renders HH:mm:ss") {
        runner.expect(ClockFormat.time(iso: "2026-07-16T17:45:40.123Z", timeZone: utc),
                      equals: "17:45:40", "Node toISOString() shape")
    }

    runner.test("ISO without fractional seconds also parses") {
        runner.expect(ClockFormat.time(iso: "2026-07-16T17:45:40Z", timeZone: utc),
                      equals: "17:45:40", "plain internet-date-time")
    }

    runner.test("zone offset is applied") {
        // 17:45:40Z is 20:45:40 in +03:00.
        let plus3 = TimeZone(secondsFromGMT: 3 * 3_600)!
        runner.expect(ClockFormat.time(iso: "2026-07-16T17:45:40Z", timeZone: plus3),
                      equals: "20:45:40", "shifted into +03:00")
    }

    runner.test("unparseable input returns nil (footer degrades to duration-only)") {
        runner.expect(ClockFormat.time(iso: "not-a-timestamp", timeZone: utc) == nil,
                      equals: true, "garbage → nil")
        runner.expect(ClockFormat.time(iso: "", timeZone: utc) == nil,
                      equals: true, "empty → nil")
    }
}

// MARK: - UX review N-01 / N-02 / F-01 / F-02 / F-03 (2026-11-24)

runner.suite("tab-notifications (N-01)") {
    let t0 = Date(timeIntervalSince1970: 3_000_000)
    func tab(_ id: String, _ state: SessionRowState, outcome: TurnOutcome? = nil, title: String? = nil) -> TabObservation {
        TabObservation(id: id, title: title ?? "tab \(id)", state: state, outcome: outcome)
    }
    func settle(_ p: inout TabNotificationPlanner, _ before: [TabObservation], _ after: [TabObservation],
                selected: String? = nil, frontmost: Bool = false) -> [TabNotification] {
        p.observe(before, now: t0)
        p.observe(after, now: t0.addingTimeInterval(0.1))
        return p.flush(now: t0.addingTimeInterval(3), current: after, selectedId: selected, appIsFrontmost: frontmost)
    }

    runner.test("a tab seen for the first time is a baseline, never an event") {
        var p = TabNotificationPlanner()
        p.observe([tab("a", .done), tab("b", .failed), tab("c", .interrupted)], now: t0)
        runner.expect(!p.hasPending, "nothing queued from the first look")
    }
    runner.test("a tab that was working and closed scope-met says so, by name") {
        var p = TabNotificationPlanner()
        let out = settle(&p, [tab("a", .working, title: "fix login")], [tab("a", .done, outcome: .completed, title: "fix login")])
        runner.expect(out.count, equals: 1, "one notification")
        runner.expect(out.first?.kind, equals: .finished, "kind")
        runner.expect(out.first?.title, equals: "fix login", "title is the tab")
        runner.expect(out.first?.body, equals: "Finished: scope met", "body")
        runner.expect(out.first?.tabIds, equals: ["a"], "the click target")
    }
    runner.test("a finished tab nobody has looked at yet (W-08 row state) is still announced as finished") {
        var p = TabNotificationPlanner()
        let out = settle(&p, [tab("a", .working, title: "fix login")], [tab("a", .finished, outcome: .completed, title: "fix login")])
        runner.expect(out.count, equals: 1, "the unreviewed-finished state does not swallow the notification")
        runner.expect(out.first?.kind, equals: .finished, "kind")
    }
    runner.test("a turn that ended without scope-met says it finished its turn") {
        var p = TabNotificationPlanner()
        let out = settle(&p, [tab("a", .working)], [tab("a", .idle, outcome: .completed)])
        runner.expect(out.first?.body, equals: "Finished its turn", "body")
    }
    runner.test("a turn the user stopped, or an idle tab with no outcome, is not a finish") {
        var p = TabNotificationPlanner()
        runner.expect(settle(&p, [tab("a", .working)], [tab("a", .idle, outcome: .cancelled)]).isEmpty, "stopped by the user")
        var q = TabNotificationPlanner()
        runner.expect(settle(&q, [tab("a", .working)], [tab("a", .idle)]).isEmpty, "no outcome")
        var r = TabNotificationPlanner()
        runner.expect(settle(&r, [tab("a", .working)], [tab("a", .waiting, outcome: .completed)]).isEmpty, "waiting on a job is not finished")
    }
    runner.test("failed and interrupted notify only for a tab seen working") {
        var p = TabNotificationPlanner()
        let f = settle(&p, [tab("a", .working, title: "T")], [tab("a", .failed, outcome: .error, title: "T")])
        runner.expect(f.first?.kind, equals: .failed, "failed kind")
        runner.expect(f.first?.body, equals: "Stopped with an error", "failed body")
        var q = TabNotificationPlanner()
        let i = settle(&q, [tab("a", .working, title: "T")], [tab("a", .interrupted, title: "T")])
        runner.expect(i.first?.kind, equals: .interrupted, "interrupted kind")
        runner.expect(i.first?.body, equals: "Cut off by a restart; open it to resume", "interrupted body")
        var r = TabNotificationPlanner()
        runner.expect(settle(&r, [tab("a", .idle)], [tab("a", .failed, outcome: .error)]).isEmpty, "an old failure arriving with the first snapshot")
    }
    runner.test("needs-you notifies on arrival, counts the items, and does not repeat as the count grows") {
        var p = TabNotificationPlanner()
        let a = settle(&p, [tab("a", .idle)], [tab("a", .needsYou(2))])
        runner.expect(a.first?.kind, equals: .needsYou, "kind")
        runner.expect(a.first?.body, equals: "2 things are waiting for your answer", "plural")
        var q = TabNotificationPlanner()
        runner.expect(settle(&q, [tab("a", .working)], [tab("a", .needsYou(1))]).first?.body, equals: "1 thing is waiting for your answer", "singular")
        var r = TabNotificationPlanner()
        runner.expect(settle(&r, [tab("a", .needsYou(1))], [tab("a", .needsYou(2))]).isEmpty, "1 to 2 is not a new event")
    }
    runner.test("nothing is posted before the coalescing window has passed, then everything at once") {
        var p = TabNotificationPlanner()
        p.observe([tab("a", .working)], now: t0)
        p.observe([tab("a", .done, outcome: .completed)], now: t0.addingTimeInterval(0.2))
        runner.expect(p.hasPending, "queued")
        runner.expect(p.nextFlushDelay(now: t0.addingTimeInterval(0.2)) ?? -1, equals: 2.0, "waits the whole window from the first event")
        runner.expect(p.flush(now: t0.addingTimeInterval(1.0), current: [tab("a", .done, outcome: .completed)], selectedId: nil, appIsFrontmost: false).isEmpty, "too early")
        runner.expect(p.hasPending, "still queued")
        runner.expect(p.flush(now: t0.addingTimeInterval(2.3), current: [tab("a", .done, outcome: .completed)], selectedId: nil, appIsFrontmost: false).count, equals: 1, "due")
        runner.expect(!p.hasPending, "emptied")
    }
    runner.test("a burst of tabs finishing becomes one notification that names them") {
        var p = TabNotificationPlanner()
        let before = (1...3).map { tab("t\($0)", .working, title: "Tab \($0)") }
        let after = (1...3).map { tab("t\($0)", .done, outcome: .completed, title: "Tab \($0)") }
        let out = settle(&p, before, after)
        runner.expect(out.count, equals: 1, "coalesced")
        runner.expect(out.first?.title, equals: "3 tabs finished", "title")
        runner.expect(out.first?.body, equals: "Tab 1, Tab 2, Tab 3", "names")
        runner.expect(out.first?.tabIds, equals: ["t1", "t2", "t3"], "ids in order; the click selects the first")
    }
    runner.test("more than three names are cut with a count") {
        var p = TabNotificationPlanner()
        let before = (1...5).map { tab("t\($0)", .working, title: "T\($0)") }
        let after = (1...5).map { tab("t\($0)", .failed, outcome: .error, title: "T\($0)") }
        let out = settle(&p, before, after)
        runner.expect(out.first?.title, equals: "5 tabs failed", "title")
        runner.expect(out.first?.body, equals: "T1, T2, T3 and 2 more", "body")
    }
    runner.test("different kinds in one burst stay separate, attention first") {
        var p = TabNotificationPlanner()
        let before = [tab("a", .working, title: "A"), tab("b", .working, title: "B"), tab("c", .idle, title: "C")]
        let after = [tab("a", .done, outcome: .completed, title: "A"), tab("b", .failed, outcome: .error, title: "B"), tab("c", .needsYou(1), title: "C")]
        let out = settle(&p, before, after)
        runner.expect(out.map(\.kind), equals: [.needsYou, .failed, .finished], "order")
    }
    runner.test("the selected tab is not announced while the app is in front, but is when it is not") {
        var p = TabNotificationPlanner()
        runner.expect(settle(&p, [tab("a", .working)], [tab("a", .done, outcome: .completed)], selected: "a", frontmost: true).isEmpty, "selected + frontmost")
        var q = TabNotificationPlanner()
        runner.expect(settle(&q, [tab("a", .working)], [tab("a", .done, outcome: .completed)], selected: "a", frontmost: false).count, equals: 1, "selected, app in the background")
        var r = TabNotificationPlanner()
        runner.expect(settle(&r, [tab("a", .working)], [tab("a", .done, outcome: .completed)], selected: "b", frontmost: true).count, equals: 1, "another tab is selected")
    }
    runner.test("the selected tab drops out of a group without losing the others") {
        var p = TabNotificationPlanner()
        let before = [tab("a", .working, title: "A"), tab("b", .working, title: "B")]
        let after = [tab("a", .done, outcome: .completed, title: "A"), tab("b", .done, outcome: .completed, title: "B")]
        let out = settle(&p, before, after, selected: "a", frontmost: true)
        runner.expect(out.first?.title, equals: "B", "the one that remains is named, not counted")
        runner.expect(out.first?.tabIds, equals: ["b"], "ids")
    }
    runner.test("an event whose tab has since moved on is dropped at flush time") {
        var p = TabNotificationPlanner()
        p.observe([tab("a", .working)], now: t0)
        p.observe([tab("a", .done, outcome: .completed)], now: t0.addingTimeInterval(0.1))
        let resumed = p.flush(now: t0.addingTimeInterval(3), current: [tab("a", .working)], selectedId: nil, appIsFrontmost: false)
        runner.expect(resumed.isEmpty, "it started another turn")
        var q = TabNotificationPlanner()
        q.observe([tab("a", .working)], now: t0)
        q.observe([tab("a", .idle, outcome: .completed)], now: t0.addingTimeInterval(0.1))
        runner.expect(q.flush(now: t0.addingTimeInterval(3), current: [tab("a", .waiting)], selectedId: nil, appIsFrontmost: false).isEmpty, "the snapshot then said it waits on a job")
        var r = TabNotificationPlanner()
        r.observe([tab("a", .working)], now: t0)
        r.observe([tab("a", .done, outcome: .completed)], now: t0.addingTimeInterval(0.1))
        runner.expect(r.flush(now: t0.addingTimeInterval(3), current: [], selectedId: nil, appIsFrontmost: false).isEmpty, "the tab was closed")
    }
    runner.test("a second event for the same tab replaces the queued one") {
        var p = TabNotificationPlanner()
        p.observe([tab("a", .working)], now: t0)
        p.observe([tab("a", .done, outcome: .completed)], now: t0.addingTimeInterval(0.1))
        p.observe([tab("a", .working)], now: t0.addingTimeInterval(0.2))
        p.observe([tab("a", .done, outcome: .completed)], now: t0.addingTimeInterval(0.3))
        runner.expect(p.flush(now: t0.addingTimeInterval(3), current: [tab("a", .done, outcome: .completed)], selectedId: nil, appIsFrontmost: false).count, equals: 1, "one, not two")
    }
    runner.test("a tab's name falls back the way the Sessions pane does") {
        runner.expect(TabNotificationTitle.make(entryTitle: "fix\nlogin", isDraft: false, id: "abcdef123456"), equals: "fix login", "newline folded")
        runner.expect(TabNotificationTitle.make(entryTitle: String(repeating: "x", count: 60), isDraft: false, id: "i").count, equals: SessionDisplayName.maxLength, "long titles are cut with an ellipsis, at the tab strip's length (R2-02)")
        runner.expect(TabNotificationTitle.make(entryTitle: "  ", isDraft: false, id: "abcdef123456"), equals: "abcdef12", "id prefix")
        runner.expect(TabNotificationTitle.make(entryTitle: nil, isDraft: true, id: "abcdef123456"), equals: "New chat", "draft")
    }
    runner.test("an identifier is stable per kind and tabs, so a repeat replaces instead of stacking") {
        var p = TabNotificationPlanner()
        let out = settle(&p, [tab("a", .working)], [tab("a", .done, outcome: .completed)])
        runner.expect(out.first?.identifier, equals: "marvin.tab.finished.a", "identifier")
    }
}

runner.suite("confirm sheet (N-02)") {
    runner.test("the header names the tab and its branch") {
        runner.expect(ConfirmSheetText.askedBy(tabTitle: "fix login", branch: "marvin/tab/fix-login"), equals: "Tab \u{201C}fix login\u{201D} \u{B7} marvin/tab/fix-login", "both")
        runner.expect(ConfirmSheetText.askedBy(tabTitle: "fix login", branch: nil), equals: "Tab \u{201C}fix login\u{201D}", "title only")
        runner.expect(ConfirmSheetText.askedBy(tabTitle: nil, branch: "main"), equals: "Branch main", "branch only")
        runner.expect(ConfirmSheetText.askedBy(tabTitle: " ", branch: ""), equals: nil, "nothing to say")
        runner.expect(ConfirmSheetText.askedBy(tabTitle: String(repeating: "y", count: 90), branch: nil)?.count ?? 0, equals: 66, "a long title is cut")
    }
}

runner.suite("launch window check (F-01)") {
    let screen = ScreenArea(x: 0, y: 0, width: 2560, height: 1410)
    func win(visible: Bool = true, mini: Bool = false, main: Bool = true, x: Double = 100, y: Double = 100, w: Double = 1440, h: Double = 900) -> WindowProbe {
        WindowProbe(title: "MARVIN", identifier: "marvin-main", isVisible: visible, isMiniaturized: mini, isMainCandidate: main, x: x, y: y, width: w, height: h)
    }
    runner.test("a visible main window on a screen needs nothing") {
        runner.expect(LaunchWindowCheck.decide(windows: [win()], screens: [screen]), equals: .none, "fine")
    }
    runner.test("no window at all is what the second `open` fixed: ask for a reopen") {
        runner.expect(LaunchWindowCheck.decide(windows: [], screens: [screen]), equals: .reopen, "none")
        runner.expect(LaunchWindowCheck.decide(windows: [win(main: false)], screens: [screen]), equals: .reopen, "only a panel or status item")
    }
    runner.test("a window that exists but is hidden or minimised is brought forward") {
        runner.expect(LaunchWindowCheck.decide(windows: [win(visible: false)], screens: [screen]), equals: .bringForward(index: 0, recenter: false), "hidden")
        runner.expect(LaunchWindowCheck.decide(windows: [win(mini: true)], screens: [screen]), equals: .bringForward(index: 0, recenter: false), "miniaturised")
    }
    runner.test("a visible window that is off every screen is pulled back") {
        runner.expect(LaunchWindowCheck.decide(windows: [win(x: 5000, y: 5000)], screens: [screen]), equals: .bringForward(index: 0, recenter: true), "off screen")
        runner.expect(LaunchWindowCheck.decide(windows: [win(x: 5000, y: 5000)], screens: []), equals: .none, "no screen information: do not guess")
    }
    runner.test("a visible secondary window does not hide a missing main window") {
        let about = WindowProbe(title: "About MARVIN", identifier: nil, isVisible: true, isMiniaturized: false, isMainCandidate: false, x: 10, y: 10, width: 300, height: 200)
        runner.expect(LaunchWindowCheck.decide(windows: [about], screens: [screen]), equals: .reopen, "about only")
        runner.expect(LaunchWindowCheck.decide(windows: [about, win(visible: false)], screens: [screen]), equals: .bringForward(index: 1, recenter: false), "index points at the main one")
    }
    runner.test("one visible main window among hidden ones is enough") {
        runner.expect(LaunchWindowCheck.decide(windows: [win(visible: false), win()], screens: [screen]), equals: .none, "second is visible")
    }
    runner.test("the log line carries what the next occurrence needs") {
        let line = LaunchWindowCheck.logLine(label: "launch+2.0s", windows: [win(visible: false)], appIsActive: false, appIsHidden: false, screens: [screen], decision: .bringForward(index: 0, recenter: false))
        for needle in ["launch+2.0s", "windows=1", "visible=false", "marvin-main", "frame=100,100,1440x900", "active=false", "decision=bringForward"] {
            runner.expect(line.contains(needle), "contains \(needle)")
        }
        runner.expect(LaunchWindowCheck.logLine(label: "x", windows: [], appIsActive: true, appIsHidden: false, screens: [], decision: .reopen).contains("windows=0"), "empty")
    }
}

runner.suite("startup screens (F-02, F-03)") {
    runner.test("connecting is quiet at first, then says how long and that tabs are being restored") {
        let a = StartupScreenText.connecting(elapsed: 1.2, tabCount: 14)
        runner.expect(a.headline, equals: "Connecting to the MARVIN sidecar\u{2026}", "headline")
        runner.expect(a.detail, equals: nil, "no detail in the first seconds")
        runner.expect(!a.offersLog, "no log button yet")
        let b = StartupScreenText.connecting(elapsed: 7.4, tabCount: 14)
        runner.expect(b.detail, equals: "Still starting (7 s). Your 14 tabs are restored as soon as it answers.", "tabs")
        runner.expect(StartupScreenText.connecting(elapsed: 7, tabCount: 1).detail, equals: "Still starting (7 s). Your tab is restored as soon as it answers.", "one tab")
        runner.expect(StartupScreenText.connecting(elapsed: 7, tabCount: 0).detail, equals: "Still starting (7 s).", "no tabs")
        runner.expect(StartupScreenText.connecting(elapsed: 7, tabCount: nil).detail, equals: "Still starting (7 s).", "unknown")
    }
    runner.test("after a sensible time it stops pretending and offers the log") {
        let c = StartupScreenText.connecting(elapsed: 25, tabCount: 14)
        runner.expect(c.detail?.contains("longer than usual") ?? false, "says so")
        runner.expect(c.detail?.contains("25 s") ?? false, "still counts")
        runner.expect(c.offersLog, "log offered")
        runner.expect(StartupScreenText.connecting(elapsed: 95, tabCount: nil).detail?.contains("1 min") ?? false, "minutes")
        runner.expect(StartupScreenText.connecting(elapsed: 19.9, tabCount: nil).offersLog == false, "threshold is 20 s")
    }
    runner.test("the installed app never tells its user to run a repository command") {
        let t = StartupScreenText.offline(isBundled: true, logPath: "~/Library/Logs/MARVIN/sidecar.log")
        let all = ([t.headline, t.explanation] + t.steps).joined(separator: " ")
        runner.expect(!all.contains("bin/marvin"), "no repo command")
        runner.expect(!all.contains("repo"), "no repo")
        runner.expect(!t.showsDeveloperCommand, "no developer block")
        runner.expect(all.contains("sidecar.log"), "says where the log is")
        runner.expect(all.contains("Retry"), "names the retry button")
    }
    runner.test("a development build keeps the developer instructions") {
        let t = StartupScreenText.offline(isBundled: false, logPath: "x")
        runner.expect(t.showsDeveloperCommand, "developer block")
        runner.expect(t.developerCommand, equals: "bin/marvin start", "command")
    }
    runner.test("the tabs a relaunch restores are counted without guessing the project") {
        runner.expect(StartupScreenText.savedTabCount(saved: ["p": ["a", "b", "a"]], activeProjectId: "p"), equals: 2, "active project, deduped")
        runner.expect(StartupScreenText.savedTabCount(saved: ["p": ["a", "b"]], activeProjectId: nil), equals: 2, "one project saved, none active yet")
        runner.expect(StartupScreenText.savedTabCount(saved: ["p": ["a"], "q": ["b", "c"]], activeProjectId: nil), equals: nil, "several projects: unknown")
        runner.expect(StartupScreenText.savedTabCount(saved: ["p": ["a"]], activeProjectId: "other"), equals: nil, "active project has none saved")
        runner.expect(StartupScreenText.savedTabCount(saved: [:], activeProjectId: nil), equals: nil, "nothing saved")
    }
}

// MARK: - PlanRebaseGuard (ADR-0052)

runner.suite("plan-rebase-guard") {
    // The plan whose corruption motivated the guard: 13 remediation steps.
    let planSteps = [
        "G-1 shared disclaimer fragment rendering in three templates",
        "G-1-retro count already-issued PDFs without the disclaimer",
        "G-2 acquisition run the pdf skill on the fetched guide",
        "CL-1 documents to report link status flip",
        "CL-2 calamity evidence pack signing",
        "CL-4 audit pack forensic fields",
        "CL-5 PPP human CSV parity",
        "CL-7 transport gate not null",
        "CL-8 postal lines",
        "readiness checklist for the 2027 mandate",
        "cross register feeder completeness pass",
        "gap register severity triage",
        "remediation roadmap decisions",
    ].map { PlanTextMatch.normalize($0) }

    runner.test("re-based foreign batch is distrusted (the 2026-07-02 corruption)") {
        // 18 micro-tasks about a different workstream, tagged [1]..[18] —
        // exactly what the model emitted after a manual interruption.
        let texts = (1...18).map { "Implement service wiring micro task number \($0) for the signal endpoint" }
        let rebased = PlanRebaseGuard.looksRebased(
            taggedSteps: Array(1...18), taggedTexts: texts, stepIds: planSteps)
        runner.expect(rebased, "tags 1..18 vs a 13-step plan with unrelated texts must be distrusted")
    }

    runner.test("legitimate partial update keeps its tags") {
        // Model updates steps 4 and 7 with reworded-but-related text.
        let rebased = PlanRebaseGuard.looksRebased(
            taggedSteps: [4, 7],
            taggedTexts: ["CL-1 documents to report link", "CL-5 PPP human CSV parity check"],
            stepIds: planSteps)
        runner.expect(!rebased, "a 2-item related update is below the batch floor and must pass")
    }

    runner.test("full-plan update with rewordings keeps its tags (K == step count)") {
        // Same count as the plan → never guarded, even with heavy rewording.
        let texts = (1...13).map { "step \($0) reworded entirely differently" }
        let rebased = PlanRebaseGuard.looksRebased(
            taggedSteps: Array(1...13), taggedTexts: texts, stepIds: planSteps)
        runner.expect(!rebased, "K == plan step count is a full-plan update, not a re-base")
    }

    runner.test("consecutive-from-1 batch whose texts MATCH their steps passes") {
        let texts = [
            "G-1 shared disclaimer fragment rendering in three templates",
            "G-1-retro count already-issued PDFs without the disclaimer",
            "G-2 acquisition run the pdf skill on the fetched guide",
        ]
        let rebased = PlanRebaseGuard.looksRebased(
            taggedSteps: [1, 2, 3], taggedTexts: texts, stepIds: planSteps)
        runner.expect(!rebased, "matching texts prove the ordinals are honest")
    }

    runner.test("non-consecutive tags are never treated as a re-base") {
        let rebased = PlanRebaseGuard.looksRebased(
            taggedSteps: [2, 5, 9],
            taggedTexts: ["unrelated a", "unrelated b", "unrelated c"],
            stepIds: planSteps)
        runner.expect(!rebased, "scattered ordinals are targeted updates; per-item handling applies")
    }

    runner.test("all-out-of-range consecutive batch is distrusted") {
        let rebased = PlanRebaseGuard.looksRebased(
            taggedSteps: [1, 2, 3, 4],
            taggedTexts: ["x1", "x2", "x3", "x4"],
            stepIds: ["only step one", "only step two"].map(PlanTextMatch.normalize))
        runner.expect(rebased, "4 consecutive tags against a 2-step plan with foreign texts")
    }

    runner.test("empty plan never trips the guard") {
        let rebased = PlanRebaseGuard.looksRebased(
            taggedSteps: [1, 2, 3], taggedTexts: ["a", "b", "c"], stepIds: [])
        runner.expect(!rebased, "no steps → nothing to corrupt → no guard")
    }
}

runner.suite("plan-text-match") {
    runner.test("normalize folds case, punctuation, and runs") {
        runner.expect(
            PlanTextMatch.normalize("  [7] Implement — the *Widget*!  "),
            equals: "7 implement the widget",
            "canonical form")
    }
    runner.test("matches requires length for containment") {
        runner.expect(PlanTextMatch.matches("abcdef", "abcdefgh"), "long containment matches")
        runner.expect(!PlanTextMatch.matches("ab", "abcd"), "short containment rejected")
    }
}

// MARK: - PlanProgress.reconcile (ADR-0049 — the roadmap-claimed logic test)

runner.suite("plan-reconcile") {
    func seedSteps() -> [PlanStep] {
        [
            PlanStep(content: "Design the gate policy for browser tools"),
            PlanStep(content: "Implement the confirm registry timeout"),
            PlanStep(content: "Verify the change end to end in the app"),
        ]
    }

    runner.test("[N] tag links a reworded item to its step by ordinal") {
        let out = PlanProgress.reconcile(
            steps: seedSteps(),
            with: [TodoItem(content: "[2] Registry timeout — totally reworded", status: "completed", activeForm: nil)])
        runner.expect(out[1].status, equals: "completed", "step 2 completes via its tag despite rewording")
        runner.expect(out[0].status, equals: "pending", "step 1 untouched")
        runner.expect(out.count, equals: 3, "no step added or erased")
    }

    runner.test("[N.M] tag nests as a sub-task of step N") {
        let out = PlanProgress.reconcile(
            steps: seedSteps(),
            with: [TodoItem(content: "[1.1] Enumerate the observational tools", status: "in_progress", activeForm: nil)])
        runner.expect(out[0].subtasks.count, equals: 1, "sub-task nested under step 1")
        runner.expect(out[0].subtasks.first?.key, equals: "1.1", "stable join key recorded")
        runner.expect(out[0].status, equals: "in_progress", "parent reflects sub-task activity")
    }

    runner.test("keyed sub-task re-matches by key across rewording (de-dup)") {
        var steps = PlanProgress.reconcile(
            steps: seedSteps(),
            with: [TodoItem(content: "[1.1] Enumerate the observational tools", status: "in_progress", activeForm: nil)])
        steps = PlanProgress.reconcile(
            steps: steps,
            with: [TodoItem(content: "[1.1] Enumerate observation-only browser tools (reworded)", status: "completed", activeForm: nil)])
        runner.expect(steps[0].subtasks.count, equals: 1, "rephrased keyed sub-task updates in place, no duplicate")
        runner.expect(steps[0].subtasks.first?.status, equals: "completed", "status carried by key match")
    }

    runner.test("untagged item falls back to fuzzy content match") {
        let out = PlanProgress.reconcile(
            steps: seedSteps(),
            with: [TodoItem(content: "Implement the confirm registry timeout", status: "in_progress", activeForm: nil)])
        runner.expect(out[1].status, equals: "in_progress", "fuzzy backstop still links untagged items")
    }

    runner.test("unmatched untagged item nests instead of clobbering the plan") {
        var steps = seedSteps()
        steps[0].status = "in_progress"
        let out = PlanProgress.reconcile(
            steps: steps,
            with: [TodoItem(content: "Chase a surprise dependency upgrade", status: "pending", activeForm: nil)])
        runner.expect(out.count, equals: 3, "plan steps never erased by a foreign item")
        runner.expect(out[0].subtasks.count, equals: 1, "unmatched work nests under the active step")
    }

    runner.test("full roll-up: all sub-tasks done completes the parent") {
        var steps = seedSteps()
        steps = PlanProgress.reconcile(steps: steps, with: [
            TodoItem(content: "[3.1] Drive the flow in the app", status: "completed", activeForm: nil),
            TodoItem(content: "[3.2] Capture the screenshot", status: "completed", activeForm: nil),
        ])
        runner.expect(steps[2].status, equals: "completed", "parent auto-completes when every sub-task is done")
    }

    runner.test("partial roll-up: mixed sub-tasks hold the parent at in_progress") {
        let out = PlanProgress.reconcile(steps: seedSteps(), with: [
            TodoItem(content: "[3.1] Drive the flow in the app", status: "completed", activeForm: nil),
            TodoItem(content: "[3.2] Capture the screenshot", status: "pending", activeForm: nil),
        ])
        runner.expect(out[2].status, equals: "in_progress", "partial sub-task progress → in_progress, never completed")
    }
}

// MARK: - Hard completion invariant (ADR-0049 addendum — v0.1.50 claim)

runner.suite("plan-completion-invariant") {
    runner.test("model-declared completed is overridden while a sub-task is still listed open") {
        // The step-[10] bug as it actually happened: the batch carries `[10]
        // completed` AND its `[10.x]` rows still pending. The open rows are the
        // remaining work and they win. (ADR-0106 narrowed this to rows the
        // batch still LISTS — see plan-supersession for the omitted case.)
        var step = PlanStep(content: "Operator console panel", status: "pending")
        step.subtasks = [TodoItem(content: "DoD sub-item", status: "pending", activeForm: nil, key: "1.1")]
        let out = PlanProgress.reconcile(
            steps: [step],
            with: [
                TodoItem(content: "[1] Operator console panel", status: "completed", activeForm: nil),
                TodoItem(content: "[1.1] DoD sub-item", status: "pending", activeForm: nil),
            ])
        runner.expect(out[0].status, equals: "in_progress",
                      "a step owning open sub-tasks can never read completed (the step-[10] bug)")
        runner.expect(out[0].subtasks.first?.status, equals: "pending", "the listed open row stays open")
    }

    runner.test("completed iff EVERY sub-task completed") {
        var step = PlanStep(content: "Operator console panel", status: "pending")
        step.subtasks = [
            TodoItem(content: "DoD sub-item", status: "completed", activeForm: nil, key: "1.1"),
            TodoItem(content: "Tests sub-item", status: "completed", activeForm: nil, key: "1.2"),
        ]
        let out = PlanProgress.reconcile(steps: [step], with: [])
        runner.expect(out[0].status, equals: "completed", "all sub-tasks done → parent completed")
    }

    runner.test("all-pending sub-tasks with a pending parent stay pending") {
        var step = PlanStep(content: "Operator console panel", status: "pending")
        step.subtasks = [TodoItem(content: "DoD sub-item", status: "pending", activeForm: nil, key: "1.1")]
        let out = PlanProgress.reconcile(steps: [step], with: [])
        runner.expect(out[0].status, equals: "pending", "no activity anywhere → pending, not in_progress")
    }

    runner.test("steps without sub-tasks keep their model-declared status") {
        let out = PlanProgress.reconcile(
            steps: [PlanStep(content: "A leaf step", status: "pending")],
            with: [TodoItem(content: "[1] A leaf step", status: "completed", activeForm: nil)])
        runner.expect(out[0].status, equals: "completed", "invariant only governs steps that own sub-tasks")
    }
}

// MARK: - Snapshot semantics, lenient tags, bucket-free guard (ADR-0106 — the 2026-09-08 stuck plan)

runner.suite("plan-tag-grammar") {
    runner.test("[N] and [N.M] parse as before") {
        let a = PlanTag.parseFull("[2] Wire the gate")
        runner.expect(a.steps == 2...2 && a.sub == nil && a.text == "Wire the gate", "[N]")
        let b = PlanTag.parseFull("[2.3] Cover it")
        runner.expect(b.steps == 2...2 && b.sub == "3" && b.text == "Cover it", "[N.M]")
        runner.expect(PlanTag.parse("[2.3] Cover it").sub, equals: "3", "parse() still exposes the sub-key")
    }
    runner.test("[N-M] is a range of steps") {
        let r = PlanTag.parseFull("[3-8] Full legal-surface feature shipped as MR !203")
        runner.expect(r.steps == 3...8 && r.sub == nil, "range parsed")
        runner.expect(r.text, equals: "Full legal-surface feature shipped as MR !203", "tag stripped")
        runner.expect(PlanTag.parse("[3-8] x").step, equals: 3, "parse() reports the first step")
    }
    runner.test("letter-suffixed and dotted sub-keys are sub-tasks, not prose") {
        let a = PlanTag.parseFull("[8.1a] Fix authentik-setup-dev.sh")
        runner.expect(a.steps == 8...8 && a.sub == "1a", "[N.Ma]")
        let b = PlanTag.parseFull("[1.5d] Rewrite the guard")
        runner.expect(b.sub, equals: "5d", "[N.Md]")
        let c = PlanTag.parseFull("[2.1.3] third level")
        runner.expect(c.steps == 2...2 && c.sub == "1.3", "[N.M.x]")
    }
    runner.test("nonsense tags stay untagged") {
        runner.expect(PlanTag.parseFull("[8-3] descending").steps == nil, "descending range")
        runner.expect(PlanTag.parseFull("[3-8.1] range with sub").steps == nil, "range + sub-key")
        runner.expect(PlanTag.parseFull("no tag here").steps == nil, "plain prose")
    }
}

runner.suite("plan-rebase-guard-adr-0106") {
    // The 9 steps the model was shown on 2026-09-08: eight real ones plus the
    // synthetic bucket. Ids are normalized content.
    let realSteps = [
        "Triage and fix red main (#2827665106) — first, on its own branch off main. Get the failing job + log; reproduce locally; fix; pr-review; commit, push, MR; confirm MR and main pipeline green",
        "ADR — App legal surface: versioned legal texts, terms-acceptance ledger, storage disclosure without consent",
        "Cheap real wins (single-layer): self-host Geist in the SPA; OSM attribution; duplicate AttributionControl",
        "Versioned legal content (single source): apps/web/legal/<doc>/<version>.md + manifest.json",
        "In-app legal pages + storage preferences (SPA slice): routes /legal/termeni etc.",
        "Acceptance ledger — tracer bullet through every layer",
        "SPA gate in the tenant layout (last): TENANT_ADMIN + not accepted → blocking screen",
        "Ship: pr-review + security-audit, /graphify --update, commit on a new branch off green main, push to gitlab, MR via push options",
    ].map(PlanTextMatch.normalize)
    let closeOut = [
        "Triage and fix red main (#2827665106): root-cause, fix, pr-review/security-audit, merge to main (d9093a11), tag v1.1.74",
        "ADR-0379 authored, critiqued, approved",
        "Cheap wins (commit 9b6399e8)",
        "Versioned legal content (commit a2105bbc)",
        "In-app legal pages + storage preferences (commit 19c75605)",
        "Acceptance ledger (commit 9db67778)",
        "SPA acceptance gate (commit a8b05f87)",
        "Ship: pr-review + security-audit, push, MR !203 green, graph refreshed",
    ]

    runner.test("terse close-out summaries are RELATED to their steps by token overlap") {
        var related = 0
        for (i, t) in closeOut.enumerated()
        where PlanTextMatch.related(realSteps[i], PlanTextMatch.normalize(t)) { related += 1 }
        runner.expect(related >= 6, "at least 6 of 8 summaries relate (got \(related))")
        runner.expect(!PlanTextMatch.related(
            PlanTextMatch.normalize("Implement service wiring micro task number 5 for the signal endpoint"),
            realSteps[2]), "the 2026-07-02 foreign text still shares nothing")
    }

    runner.test("honest 1..8 close-out against 8 real steps + a bucket is NOT a re-base") {
        // Even with the OLD containment test the bucket exclusion alone settles
        // it (K == real step count); the relatedness test is belt-and-braces.
        let rebased = PlanRebaseGuard.looksRebased(
            taggedSteps: Array(1...8), taggedTexts: closeOut, stepIds: realSteps)
        runner.expect(!rebased, "K == real step count → full-plan update")
        let partial = PlanRebaseGuard.looksRebased(
            taggedSteps: Array(1...7), taggedTexts: Array(closeOut.prefix(7)), stepIds: realSteps)
        runner.expect(!partial, "K=7 ≠ 8 but the texts are about their steps → trusted")
    }
}

runner.suite("plan-supersession") {
    func step(_ c: String, _ subs: [TodoItem] = []) -> PlanStep {
        var s = PlanStep(content: c); s.subtasks = subs; return s
    }
    func sub(_ c: String, _ st: String, key: String? = nil) -> TodoItem {
        TodoItem(content: c, status: st, activeForm: nil, key: key)
    }

    runner.test("a stale row the closing batch no longer lists is superseded, not a veto") {
        let seeded = [step("Triage red main", [
            sub("Deploy and confirm", "completed", key: "1.1"),
            sub("Implement the grant clause", "pending", key: "1.5"),
            sub("[1.7a] Run pr-review skill on the diff", "in_progress"),
        ])]
        let out = PlanProgress.reconcile(steps: seeded, with: [
            TodoItem(content: "[1] Triage red main: root-caused, fixed, merged (d9093a11)", status: "completed", activeForm: nil),
            TodoItem(content: "[1.1] Deploy and confirm", status: "completed", activeForm: nil),
        ])
        runner.expect(out[0].status, equals: "completed", "the model's close-out is honoured")
        let statuses = out[0].subtasks.map(\.status)
        runner.expect(statuses, equals: ["completed", TodoItem.superseded, TodoItem.superseded], "dropped rows superseded")
        runner.expect(out[0].subtasks.count, equals: 3, "nothing deleted — the file keeps the evidence")
    }

    runner.test("a row still listed open in the closing batch keeps its veto (ADR-0049 unchanged)") {
        let seeded = [step("Ship", [sub("Write the gate E2E spec", "pending", key: "1.1")])]
        let out = PlanProgress.reconcile(steps: seeded, with: [
            TodoItem(content: "[1] Ship", status: "completed", activeForm: nil),
            TodoItem(content: "[1.1] Write the gate E2E spec", status: "pending", activeForm: nil),
        ])
        runner.expect(out[0].status, equals: "in_progress", "listed-open row still blocks")
        runner.expect(out[0].subtasks.first?.status, equals: "pending", "and is not superseded")
    }

    runner.test("nothing is superseded unless the batch closes the parent") {
        let seeded = [step("Ship", [sub("Old row", "pending", key: "1.1")])]
        let out = PlanProgress.reconcile(steps: seeded, with: [
            TodoItem(content: "[1.2] New row", status: "in_progress", activeForm: nil),
        ])
        runner.expect(out[0].subtasks[0].status, equals: "pending", "an in-flight step keeps its open rows")
        runner.expect(out[0].status, equals: "in_progress", "parent in progress")
    }

    runner.test("superseded is sticky and never counts as done on its own") {
        var s = step("Ship", [sub("Dropped", TodoItem.superseded, key: "1.1")])
        s.status = "in_progress"
        let out = PlanProgress.reconcile(steps: [s], with: [
            TodoItem(content: "[1] Ship", status: "in_progress", activeForm: nil),
        ])
        runner.expect(out[0].status, equals: "in_progress",
                      "all rows superseded + parent not closed → not completed")
        runner.expect(out[0].subtasks[0].status, equals: TodoItem.superseded, "stays superseded")
    }

    runner.test("range tag closes every step it spans") {
        let out = PlanProgress.reconcile(
            steps: (1...5).map { step("Step number \($0) of the plan") },
            with: [TodoItem(content: "[2-4] Shipped together", status: "completed", activeForm: nil)])
        runner.expect(out.map(\.status), equals: ["pending", "completed", "completed", "completed", "pending"], "2..4 closed")
    }

    runner.test("letter-suffixed sub-key nests under its step with a stable key") {
        let out = PlanProgress.reconcile(
            steps: [step("One"), step("Two")],
            with: [TodoItem(content: "[2.1a] Fix the dev script", status: "completed", activeForm: nil)])
        runner.expect(out[1].subtasks.first?.key, equals: "2.1a", "key carries the suffix")
        runner.expect(out[0].subtasks.isEmpty, "not misnested under step 1")
    }

    runner.test("REPLAY 2026-09-08: the final close-out batch completes a plan the old rules froze at 5/9") {
        // Stored state as found in 274dfac9….plans.json, reduced to what matters.
        var steps = [
            step("Triage and fix red main (#2827665106) — first, on its own branch off main", [
                sub("Deploy v1.1.74 and confirm Ferma Agricore provisioning retry succeeds", "completed", key: "1.1"),
                sub("Confirm the four prod alerts actually cleared in Grafana", "completed", key: "1.2"),
                sub("Implement fix: migration grant clause + safe role-elevation", "pending", key: "1.5"),
                sub("pr-review + security-audit, commit, push, MR, confirm MR + main pipeline green", "pending", key: "1.7"),
                sub("[1.7a] Run pr-review skill on the diff", "in_progress"),
                sub("[1.7c] Commit, push to gitlab, open MR, confirm MR + main pipeline green", "pending"),
            ]),
            step("ADR — App legal surface: versioned legal texts, terms-acceptance ledger"),
            step("Cheap real wins (single-layer): self-host Geist in the SPA"),
            step("Versioned legal content (single source)"),
            step("In-app legal pages + storage preferences (SPA slice)", [
                sub("Add a legal-content loader", "in_progress", key: "5.1"),
                sub("Add /legal/termeni and the other routes", "pending", key: "5.2"),
                sub("Verify: vitest, Romanian-copy gate, typecheck", "pending", key: "5.5"),
            ]),
            step("Acceptance ledger — tracer bullet through every layer"),
            step("SPA gate in the tenant layout (last)"),
            step("Ship: pr-review + security-audit, graphify update, push, MR", [
                sub("Full local dev stack unblocked", "completed", key: "8.1"),
                sub("Dedicated gate E2E spec written", "completed", key: "8.2"),
                sub("Confirm MR !203 pipeline green on final commit 27564dc7", "in_progress", key: "8.3"),
            ]),
            step("Additional work", [
                sub("[8.1c] Confirm 344/344 Playwright suite green with the gate live", "in_progress"),
            ]),
        ]
        for i in [1, 2, 3, 5, 6] { steps[i].status = "completed" }
        for i in [0, 4, 7, 8] { steps[i].status = "in_progress" }
        let before = Plan(id: "p", title: "P", text: "", path: nil, steps: steps)
        runner.expect(before.doneCount, equals: 5, "starts at the observed 5/9")

        // The 14:12:04Z TodoWrite, verbatim shape.
        let batch = [
            TodoItem(content: "[1] Triage and fix red main (#2827665106): root-cause, fix, pr-review/security-audit, merge to main (d9093a11), tag v1.1.74", status: "completed", activeForm: nil),
            TodoItem(content: "[1.1] Deploy v1.1.74 and confirm Ferma Agricore provisioning retry succeeds", status: "completed", activeForm: nil),
            TodoItem(content: "[1.2] Confirm the four prod alerts actually cleared in Grafana", status: "completed", activeForm: nil),
            TodoItem(content: "[2-8] Full legal-surface feature shipped: ADR-0379, fonts/OSM fix, versioned content, in-app pages, acceptance ledger, SPA gate, MR !203", status: "completed", activeForm: nil),
            TodoItem(content: "[8.1] Full local dev stack unblocked, 689-test Playwright suite run, dedicated gate E2E spec caught and fixed a real @Transactional bug", status: "completed", activeForm: nil),
            TodoItem(content: "[9] Merge MR !203 into main (ed763252), confirm full main pipeline green, tag v1.1.75, deploy to prod, verify live", status: "completed", activeForm: nil),
        ]
        let out = PlanProgress.reconcile(steps: steps, with: batch)
        let after = Plan(id: "p", title: "P", text: "", path: nil, steps: out)
        runner.expect(after.isComplete, "9/9 — the plan the model shipped, tagged and deployed reads complete")
        runner.expect(after.doneCount, equals: 9, "done count (got \(after.doneCount): \(out.map(\.status)))")
        runner.expect(out[0].subtasks.filter { $0.status == TodoItem.superseded }.count, equals: 4,
                      "step 1: the four stale rows superseded, the two listed ones completed")
        runner.expect(out[4].subtasks.allSatisfy { $0.status == TodoItem.superseded }, "step 5's dropped decomposition superseded")
        runner.expect(out[7].subtasks.map(\.status), equals: ["completed", "completed", TodoItem.superseded], "step 8: 8.3 superseded, 8.1 listed")
        runner.expect(out[8].subtasks.first?.status, equals: TodoItem.superseded, "bucket row superseded via [9]")
        runner.expect(out.count, equals: 9, "no step added or erased")
    }
}

runner.suite("plan-superseded-rendering") {
    runner.test("PlanFile.render writes [-] for a superseded sub-task and never [x]") {
        var step = PlanStep(content: "Ship it", status: "completed")
        step.subtasks = [
            TodoItem(content: "Done row", status: "completed", activeForm: nil, key: "1.1"),
            TodoItem(content: "Dropped row", status: TodoItem.superseded, activeForm: nil, key: "1.2"),
        ]
        let plan = Plan(id: "p", title: "P", text: "# Plan — P\n\n1. Ship it\n", path: nil, steps: [step])
        let out = PlanFile.render(plan)
        runner.expect(out.contains("1. [x] Ship it"), "step ticked")
        runner.expect(out.contains("  - [x] Done row"), "completed sub-task ticked")
        runner.expect(out.contains("  - [-] Dropped row"), "superseded sub-task gets [-]")
        runner.expect(!out.contains("[x] Dropped row"), "never a false tick")
        runner.expect(PlanFile.completedStepIds(inRenderedFile: out).contains(PlanProgress.normalize("Ship it")), "step reads back")
    }

    runner.test("PlanContextBlock shows [-] and collapses superseded rows with the completed ones") {
        var step = PlanStep(content: "Ship it", status: "completed")
        step.subtasks = (1...3).map { TodoItem(content: "done \($0)", status: "completed", activeForm: nil) }
            + [TodoItem(content: "dropped a", status: TodoItem.superseded, activeForm: nil),
               TodoItem(content: "dropped b", status: TodoItem.superseded, activeForm: nil)]
        let plan = Plan(id: "p", title: "P", text: "", path: "/x/p.md", steps: [step])
        let out = PlanContextBlock.render(plan: plan) ?? ""
        runner.expect(out.contains("3 of 5 sub-tasks complete, 2 superseded"), "count states both")
        runner.expect(!out.contains("dropped a"), "superseded rows collapsed")
        var small = PlanStep(content: "Ship it", status: "in_progress")
        small.subtasks = [TodoItem(content: "dropped a", status: TodoItem.superseded, activeForm: nil),
                          TodoItem(content: "open b", status: "pending", activeForm: nil)]
        let tiny = PlanContextBlock.render(plan: Plan(id: "p", title: "P", text: "", path: "/x/p.md", steps: [small])) ?? ""
        runner.expect(tiny.contains("[-] 1.1 dropped a"), "uncollapsed superseded row carries the [-] glyph")
    }
}

// MARK: - ChatMarkdown (assistant output rendering)

runner.suite("ChatMarkdown") {
    runner.test("headings, paragraphs and rules split correctly") {
        let out = ChatMarkdown.parse("## Part 1 — Findings\n\nSome prose here.\n\n---\n")
        runner.expect(out.count, equals: 3, "three blocks")
        runner.expect(out[0] == .heading(level: 2, text: "Part 1 — Findings"), "h2 parsed")
        runner.expect(out[1] == .paragraph("Some prose here."), "paragraph parsed")
        runner.expect(out[2] == .rule, "rule parsed")
    }

    runner.test("a hash without a space is prose, not a heading") {
        let out = ChatMarkdown.parse("#hashtag not a heading")
        runner.expect(out[0] == .paragraph("#hashtag not a heading"), "no false heading")
    }

    runner.test("fenced code keeps its language and body verbatim") {
        let out = ChatMarkdown.parse("```swift\nlet x = 1\n// ## not a heading\n```")
        runner.expect(out.count, equals: 1, "single code block")
        runner.expect(
            out[0] == .code(language: "swift", content: "let x = 1\n// ## not a heading"),
            "markdown inside a fence is not re-parsed")
    }

    runner.test("pipe table parses headers and rows") {
        let md = "| Before | After |\n| --- | --- |\n| a | b |\n| c | d |"
        let out = ChatMarkdown.parse(md)
        runner.expect(
            out[0] == .table(headers: ["Before", "After"], rows: [["a", "b"], ["c", "d"]]),
            "table parsed")
    }

    runner.test("pipes without a delimiter row stay prose") {
        let out = ChatMarkdown.parse("| this is just | text with pipes")
        runner.expect(out[0] == .paragraph("| this is just | text with pipes"), "no false table")
    }

    runner.test("bullet and ordered lists") {
        let bullets = ChatMarkdown.parse("- one\n- two")
        runner.expect(bullets[0] == .list(items: ["one", "two"], ordered: false), "bullets")
        let ordered = ChatMarkdown.parse("1. first\n2. second")
        runner.expect(ordered[0] == .list(items: ["first", "second"], ordered: true), "ordered")
    }

    runner.test("blockquote joins contiguous lines") {
        let out = ChatMarkdown.parse("> line one\n> line two")
        runner.expect(out[0] == .quote("line one\nline two"), "quote joined")
    }

    runner.test("plain text with no markdown yields one paragraph") {
        let out = ChatMarkdown.parse("just a sentence")
        runner.expect(out.count, equals: 1, "one block")
        runner.expect(out[0] == .paragraph("just a sentence"), "unchanged")
    }

    runner.test("language tags map to highlighter extensions") {
        runner.expect(ChatMarkdown.fileExtension(forLanguage: "TypeScript"), equals: "ts", "ts")
        runner.expect(ChatMarkdown.fileExtension(forLanguage: "sh"), equals: "sh", "shell")
        runner.expect(ChatMarkdown.fileExtension(forLanguage: "brainfuck") == nil, "unknown → nil")
    }
}

// MARK: - run + report

// MARK: - MarkdownLinks (clickable chat output)

// MARK: - FileTree (2026-08-06)
//
// The file tree crashed the app FOUR times, each through SwiftUI's outline
// coordinator disagreeing with NSOutlineView about a tree it couldn't be kept
// consistent with. Every previous fix was verified by running the app and
// waiting to see whether it died again. The model + flattening now live in
// MARVINLogic precisely so the invariants are pinned here instead.

func node(_ path: String) -> FileNode {
    FileNode(name: (path as NSString).lastPathComponent, path: path, type: "file", children: nil)
}
func dir(_ path: String, _ kids: [FileNode]) -> FileNode {
    FileNode(name: (path as NSString).lastPathComponent, path: path, type: "dir", children: kids)
}

runner.suite("FileTree — branch-ness + identity") {
    runner.test("a directory with children is a branch; a file is not") {
        runner.expect(dir("/p/src", [node("/p/src/a.swift")]).isOutlineBranch, "dir with kids")
        runner.expect(!node("/p/a.swift").isOutlineBranch, "file")
    }

    runner.test("an EMPTY directory is a leaf, not an expandable branch") {
        // Regression: a non-nil empty children array used to reach OutlineGroup
        // and trap it. It now simply has no disclosure chevron.
        runner.expect(!dir("/p/build", []).isOutlineBranch, "empty dir")
        runner.expect(
            !FileNode(name: "cache", path: "/p/cache", type: "dir", children: nil).isOutlineBranch,
            "dir with nil children"
        )
    }

    runner.test("emptying a directory changes its row identity") {
        // Regression (crash report 2026-08-03): id was the bare path, so a
        // folder could flip branch -> leaf while keeping the same identity.
        let before = dir("/p/build", [node("/p/build/out.o")])
        let after = dir("/p/build", [])
        runner.expect(before.id != after.id, "branch and leaf ids differ")
        runner.expect(after.id, equals: "/p/build", "leaf id is the bare path")
        runner.expect(before.id, equals: "/p/build/", "branch id is suffixed")
    }

    runner.test("identical walks produce identical ids") {
        let a = dir("/p/src", [node("/p/src/a.swift")])
        let b = dir("/p/src", [node("/p/src/a.swift")])
        runner.expect(a.id, equals: b.id, "stable across refetch")
    }

    runner.test("deduplicatedTreeWide prunes a path repeated anywhere") {
        // ADR-0056 — a symlink loop can emit the same path twice.
        let tree = [
            dir("/p", [node("/p/a.swift"), node("/p/a.swift")]),
            dir("/p", [node("/p/b.swift")]),
        ].deduplicatedTreeWide()
        runner.expect(tree.count, equals: 1, "duplicate root pruned")
        runner.expect(tree[0].children?.count, equals: 1, "duplicate child pruned")
    }
}

runner.suite("FileTree — flattening") {
    let tree = [
        dir("/p/src", [
            node("/p/src/a.swift"),
            dir("/p/src/ui", [node("/p/src/ui/b.swift")]),
        ]),
        dir("/p/build", []),
        node("/p/README.md"),
    ]

    runner.test("collapsed: only roots, all at depth 0") {
        let rows = flattenFileTree(tree, expanded: [])
        runner.expect(rows.map(\.node.path), equals: ["/p/src", "/p/build", "/p/README.md"], "roots only")
        runner.expect(rows.allSatisfy { $0.depth == 0 }, "all depth 0")
        runner.expect(rows.allSatisfy { !$0.isExpanded }, "none expanded")
    }

    runner.test("expanding one level reveals its children at depth 1") {
        let rows = flattenFileTree(tree, expanded: ["/p/src"])
        runner.expect(
            rows.map(\.node.path),
            equals: ["/p/src", "/p/src/a.swift", "/p/src/ui", "/p/build", "/p/README.md"],
            "children spliced in order"
        )
        runner.expect(rows[1].depth, equals: 1, "child depth")
        runner.expect(rows[0].isExpanded, "parent marked open")
    }

    runner.test("nested expansion nests depth") {
        let rows = flattenFileTree(tree, expanded: ["/p/src", "/p/src/ui"])
        runner.expect(rows.first { $0.node.path == "/p/src/ui/b.swift" }?.depth, equals: 2, "grandchild depth")
    }

    runner.test("an empty directory is never expandable, even if in the expanded set") {
        // The state could name it after it emptied; it must not claim a chevron.
        let rows = flattenFileTree(tree, expanded: ["/p/build"])
        let build = rows.first { $0.node.path == "/p/build" }
        runner.expect(build?.isExpandable, equals: false, "no chevron")
        runner.expect(build?.isExpanded, equals: false, "not open")
        runner.expect(rows.count, equals: 3, "emitted no phantom children")
    }

    runner.test("expansion survives a directory losing and regaining children") {
        // The crash case, as a state transition. Expansion is path-keyed, so
        // the folder is still open once its children come back.
        let expanded: Set<String> = ["/p/src"]
        let emptied = [dir("/p/src", [])]
        let refilled = [dir("/p/src", [node("/p/src/a.swift")])]
        runner.expect(flattenFileTree(emptied, expanded: expanded).count, equals: 1, "leaf while empty")
        let back = flattenFileTree(refilled, expanded: expanded)
        runner.expect(back.count, equals: 2, "reopens when refilled")
        runner.expect(back[0].isExpanded, "still expanded")
    }

    runner.test("a cyclic tree terminates instead of recursing forever") {
        // A symlink loop the sidecar failed to reject must not hang the app.
        let loop = dir("/p/a", [dir("/p/a", [node("/p/a/x.swift")])])
        let rows = flattenFileTree([loop], expanded: ["/p/a"])
        runner.expect(rows.count, equals: 1, "repeated path visited once")
    }

    runner.test("allDirectoryPaths finds every expandable directory") {
        runner.expect(allDirectoryPaths(tree), equals: ["/p/src", "/p/src/ui"], "empty dir excluded")
    }
}

runner.suite("MarkdownLinks") {
    // Every path under this fake tree "exists"; nothing else does.
    let exists: (String) -> Bool = { $0.hasPrefix("/proj/real") }

    runner.test("bare URLs become links") {
        let spans = MarkdownLinks.webSpans(in: "see https://example.com/a_b?q=1 now")
        runner.expect(spans.count, equals: 1, "one web span")
        runner.expect(spans[0].url.absoluteString, equals: "https://example.com/a_b?q=1", "full URL captured")
    }

    runner.test("trailing sentence punctuation is not part of the URL") {
        let spans = MarkdownLinks.webSpans(in: "docs at https://example.com/x.")
        runner.expect(spans[0].url.absoluteString, equals: "https://example.com/x", "period excluded")
    }

    runner.test("text with no URL yields nothing") {
        runner.expect(MarkdownLinks.webSpans(in: "no links at all here").isEmpty, "no spans")
    }

    runner.test("file reference with a line number carries the line") {
        let spans = MarkdownLinks.fileSpans(
            in: "broken at real/Login.tsx:61-69 today",
            workDir: "/proj",
            exists: exists
        )
        runner.expect(spans.count, equals: 1, "one file span")
        runner.expect(spans[0].url.scheme ?? "", equals: MarkdownLinks.fileScheme, "private scheme")
        runner.expect(spans[0].url.path, equals: "/proj/real/Login.tsx", "resolved against workDir")
        runner.expect(spans[0].url.query ?? "", equals: "line=61", "start line carried")
    }

    runner.test("file reference without a line number still links") {
        let spans = MarkdownLinks.fileSpans(in: "see real/README.md", workDir: "/proj", exists: exists)
        runner.expect(spans.count, equals: 1, "one file span")
        runner.expect(spans[0].url.query == nil, "no line query")
    }

    runner.test("paths that do not resolve are left as plain text") {
        let spans = MarkdownLinks.fileSpans(in: "maybe ghost/Nope.swift:12", workDir: "/proj", exists: exists)
        runner.expect(spans.isEmpty, "no dead links")
    }

    runner.test("absolute paths bypass workDir resolution") {
        let spans = MarkdownLinks.fileSpans(in: "at /proj/real/a.ts:9", workDir: "/other", exists: exists)
        runner.expect(spans.count, equals: 1, "absolute path linked")
        runner.expect(spans[0].url.path, equals: "/proj/real/a.ts", "used as-is")
    }

    runner.test("no workDir means no file links") {
        runner.expect(MarkdownLinks.fileSpans(in: "real/a.ts", workDir: nil, exists: exists).isEmpty, "inert")
    }

    runner.test("a URL is not mistaken for a file path") {
        // `example.com/x.ts` looks path-shaped; the web span must win and the
        // file matcher must not resolve a fragment of a URL.
        let spans = MarkdownLinks.fileSpans(in: "https://example.com/real/a.ts", workDir: "/proj", exists: exists)
        runner.expect(spans.isEmpty, "no file span inside a URL")
    }
}


// MARK: - Plan de-duplication (ADR-0068)
//
// Measured on a real corrupted plan (agri-saas-platform, 2026-08-17):
// `.marvin/plans/grouped-backlog-fix-pass.md` had grown to 347 checkbox
// bullets / 38,980 bytes, with 24 duplicated texts, 14 IDs reused for
// DIFFERENT work, and 7 bullets present BOTH checked and unchecked. The
// injected plan context was therefore self-contradictory, and the model
// reading it concluded — wrongly — that the plan "never was" a tracked plan
// and that real, merged work had been "fabricated".
//
// Cause: `mergeSubtasks` matches on equality or containment and APPENDS when
// both fail. A reworded sub-task is a new row. These strings are taken from
// the real file.

runner.suite("plan-dedupe") {
    let longA = "Milestone A (sweep-side): zilier_entries + documents widened match, dry-run counts, TDD RED-GREEN, DoD-completeness tests (purgeStorage chain + non-zero dry-run counts) — 41/41 green"
    let longB = "Milestone A (sweep-side): zilier_entries + documents widened match, TDD, DoD-completeness tests — 41/41 green"

    runner.test("the real reworded pair is recognised as the same work") {
        // Neither equal nor containing: this is exactly the pair that
        // produced a duplicate row in production.
        runner.expect(
            !PlanTextMatch.matches(PlanTextMatch.normalize(longA), PlanTextMatch.normalize(longB)),
            "precondition: old matcher does NOT catch this pair"
        )
        runner.expect(
            PlanTextMatch.sameWork(PlanTextMatch.normalize(longA), PlanTextMatch.normalize(longB)),
            "sameWork catches the reworded duplicate"
        )
    }

    runner.test("distinct milestones sharing a short prefix are NOT merged") {
        // The danger of prefix matching is collapsing real, separate work.
        let a = PlanTextMatch.normalize("Milestone 2: wire ActivityController to the resolver")
        let b = PlanTextMatch.normalize("Milestone 2: wire TreatmentController to the resolver")
        runner.expect(!PlanTextMatch.sameWork(a, b), "different controllers stay separate")
    }

    runner.test("short items are never merged on prefix alone") {
        let a = PlanTextMatch.normalize("Run make fast")
        let b = PlanTextMatch.normalize("Run make e2e")
        runner.expect(!PlanTextMatch.sameWork(a, b), "short similar items stay separate")
    }

    runner.test("dedupe collapses the reworded pair and keeps the richer text") {
        let items = [
            TodoItem(content: longA, status: "completed", activeForm: nil),
            TodoItem(content: longB, status: "completed", activeForm: nil),
        ]
        let (out, collapsed) = PlanProgress.dedupeSubtasks(items)
        runner.expect(out.count, equals: 1, "two rows become one")
        runner.expect(collapsed, equals: 1, "reports what it collapsed")
        runner.expect(out[0].content.count >= longA.count, "keeps the fuller wording")
    }

    runner.test("a contradictory pair resolves to the most recent statement") {
        // Same work listed completed, then listed pending again. Last write
        // wins — silently preferring 'completed' would mark undone work done.
        let items = [
            TodoItem(content: longA, status: "completed", activeForm: nil),
            TodoItem(content: longB, status: "pending", activeForm: nil),
        ]
        let (out, _) = PlanProgress.dedupeSubtasks(items)
        runner.expect(out.count, equals: 1, "collapsed")
        runner.expect(out[0].status, equals: "pending", "latest status wins")
    }

    runner.test("dedupe is order-preserving and idempotent") {
        let items = [
            TodoItem(content: "Alpha step doing the first distinct thing", status: "completed", activeForm: nil),
            TodoItem(content: longA, status: "completed", activeForm: nil),
            TodoItem(content: "Omega step doing the last distinct thing", status: "pending", activeForm: nil),
            TodoItem(content: longB, status: "completed", activeForm: nil),
        ]
        let (once, _) = PlanProgress.dedupeSubtasks(items)
        let (twice, again) = PlanProgress.dedupeSubtasks(once)
        runner.expect(once.count, equals: 3, "one duplicate removed")
        runner.expect(once[0].content.hasPrefix("Alpha"), "order preserved")
        runner.expect(once[2].content.hasPrefix("Omega"), "order preserved")
        runner.expect(again, equals: 0, "second pass finds nothing to collapse")
        runner.expect(twice.count, equals: 3, "idempotent")
    }

    runner.test("mergeSubtasks no longer appends a reworded duplicate") {
        // The regression itself: merging a reworded restatement must update
        // the existing row, not add a second one.
        let existing = [TodoItem(content: longA, status: "pending", activeForm: nil)]
        let out = PlanProgress.mergeSubtasks(existing, [TodoItem(content: longB, status: "completed", activeForm: nil)])
        runner.expect(out.count, equals: 1, "no duplicate row")
        runner.expect(out[0].status, equals: "completed", "status updated in place")
    }

    runner.test("keys still win over text when present") {
        let existing = [TodoItem(content: "Some work", status: "pending", activeForm: nil, key: "k1")]
        let out = PlanProgress.mergeSubtasks(existing, [TodoItem(content: "Rephrased entirely", status: "completed", activeForm: nil, key: "k1")])
        runner.expect(out.count, equals: 1, "keyed match still reconciles")
        runner.expect(out[0].status, equals: "completed", "status updated")
    }
}


// MARK: - Injected plan-context block (ADR-0068 addendum)
//
// Measured on the real `Grouped backlog fix pass` plan: 20 steps, 336
// sub-tasks, 61% already completed, rendered in full into EVERY turn —
// 36,694 chars (~9,173 tokens). Collapsing the completed ones halves it.
// This block is also what the model mis-read when it called genuine merged
// work "fabricated", so its wording is load-bearing, not cosmetic.

runner.suite("plan-context-block") {
    func sub(_ c: String, _ st: String) -> TodoItem {
        TodoItem(content: c, status: st, activeForm: nil)
    }
    func planWith(_ subs: [TodoItem], path: String? = "/proj/.marvin/plans/p.md") -> Plan {
        var step = PlanStep(content: "Wire the thing", status: "in_progress")
        step.subtasks = subs
        return Plan(id: "p", title: "P", text: "", path: path, steps: [step])
    }

    runner.test("returns nil when the plan has no steps") {
        let empty = Plan(id: "p", title: "P", text: "", path: nil, steps: [])
        runner.expect(PlanContextBlock.render(plan: empty) == nil, "no block for an empty plan")
    }

    runner.test("carries id and on-disk source so the plan is verifiable") {
        let out = PlanContextBlock.render(plan: planWith([sub("a", "pending")])) ?? ""
        runner.expect(out.contains("(id: p)"), "id present")
        runner.expect(out.contains("source: /proj/.marvin/plans/p.md"), "path present")
    }

    runner.test("says so honestly when the plan is not yet on disk") {
        let out = PlanContextBlock.render(plan: planWith([sub("a", "pending")], path: nil)) ?? ""
        runner.expect(out.contains("not yet written to disk"), "states the absence")
    }

    runner.test("does NOT collapse a small number of completed sub-tasks") {
        // Collapsing "1 of 2 complete" hides more than it saves.
        let out = PlanContextBlock.render(plan: planWith([
            sub("alpha done", "completed"),
            sub("beta open", "pending"),
        ])) ?? ""
        runner.expect(out.contains("alpha done"), "completed item still shown")
        runner.expect(!out.contains("of 2 sub-tasks complete"), "no summary line")
    }

    runner.test("collapses completed sub-tasks past the threshold, stating the count") {
        var subs = (1...5).map { sub("done item \($0)", "completed") }
        subs.append(sub("the open one", "pending"))
        let out = PlanContextBlock.render(plan: planWith(subs)) ?? ""
        runner.expect(out.contains("5 of 6 sub-tasks complete"), "count stated")
        runner.expect(!out.contains("done item 3"), "completed detail omitted")
        runner.expect(out.contains("the open one"), "open work always shown in full")
    }

    runner.test("omission can never read as 'not done'") {
        var subs = (1...5).map { sub("done \($0)", "completed") }
        subs.append(sub("open", "pending"))
        let out = PlanContextBlock.render(plan: planWith(subs)) ?? ""
        runner.expect(out.contains("a summarised item IS"), "explicitly states summarised == done")
        runner.expect(out.contains("do not redo it"), "tells the model not to redo it")
    }

    runner.test("PRESERVES original numbering after omitting completed items") {
        // Renumbering would silently move the model's own reference points and
        // make the block disagree with the file it cites.
        var subs = (1...5).map { sub("done \($0)", "completed") }
        subs.append(sub("sixth item, still open", "pending"))
        let out = PlanContextBlock.render(plan: planWith(subs)) ?? ""
        runner.expect(out.contains("1.6 sixth item"), "kept index 6, not renumbered to 1.1")
    }

    runner.test("an all-complete step summarises without a misleading suffix") {
        let out = PlanContextBlock.render(plan: planWith((1...5).map { sub("d\($0)", "completed") })) ?? ""
        runner.expect(out.contains("5 of 5 sub-tasks complete"), "count stated")
        runner.expect(!out.contains("the open ones follow"), "no promise of open items when there are none")
    }

    runner.test("in-progress sub-tasks are never collapsed") {
        var subs = (1...5).map { sub("done \($0)", "completed") }
        subs.append(sub("actively running", "in_progress"))
        let out = PlanContextBlock.render(plan: planWith(subs)) ?? ""
        runner.expect(out.contains("actively running"), "in-progress work stays visible")
        runner.expect(out.contains("[~]"), "in-progress glyph retained")
    }

    runner.test("collapsing materially shrinks a realistic plan") {
        var subs = (1...200).map { sub("completed sub-task number \($0) with a fairly long description", "completed") }
        subs.append(contentsOf: (1...10).map { sub("open sub-task \($0)", "pending") })
        let collapsed = (PlanContextBlock.render(plan: planWith(subs)) ?? "").count
        // Reference: the same plan with nothing collapsed.
        var openOnly = PlanStep(content: "Wire the thing", status: "in_progress")
        openOnly.subtasks = subs
        let full = subs.reduce(0) { $0 + $1.content.count + 12 }
        runner.expect(collapsed < full / 2, "collapsed block is less than half the full rendering")
    }
}


// MARK: - Plan file freshness stamp (ADR-0068 addendum 2)
//
// Observed 2026-08-17: a brand-new session found a plan on disk last modified
// Jul 28 — three weeks earlier — and offered it as "an in-flight plan … want me
// to resume at step 7?". `Read` does not surface mtime, so unchecked boxes were
// the only signal available, and unchecked means "never finished", not
// "current". The stamp puts the date in the file itself.

runner.suite("plan-file-stamp") {
    let day = DateFormatter()
    day.locale = Locale(identifier: "en_US_POSIX")
    day.timeZone = TimeZone(identifier: "UTC")
    day.dateFormat = "yyyy-MM-dd"
    let d1 = day.date(from: "2026-07-28")!
    let d2 = day.date(from: "2026-08-17")!

    runner.test("stamps the body with the date and the caveat") {
        let out = PlanFile.stamped("# Plan — X\n1. [ ] do it", date: d1)
        runner.expect(out.contains("2026-07-28"), "date present")
        runner.expect(out.contains("Unchecked boxes mean this plan was never"), "caveat present")
        runner.expect(out.contains("# Plan — X"), "body preserved")
    }

    runner.test("stripStamp round-trips to the original body") {
        let body = "# Plan — X\n1. [ ] do it"
        runner.expect(PlanFile.stripStamp(PlanFile.stamped(body, date: d1)), equals: body, "round-trip")
    }

    runner.test("stamping is idempotent — no stacking of trailers") {
        // Re-saving must replace the stamp, never append a second one.
        let once = PlanFile.stamped("# Plan", date: d1)
        let twice = PlanFile.stamped(once, date: d2)
        runner.expect(twice.components(separatedBy: PlanFile.stampMarker).count - 1, equals: 1, "exactly one stamp")
        runner.expect(twice.contains("2026-08-17"), "carries the NEW date")
        runner.expect(!twice.contains("2026-07-28"), "old date gone")
    }

    runner.test("an unstamped body strips to itself") {
        // The 303 pre-existing plan files have no stamp; stripping must be a no-op.
        let plain = "# Plan — legacy\n1. [x] done"
        runner.expect(PlanFile.stripStamp(plain), equals: plain, "unchanged")
    }

    runner.test("CHANGE DETECTION ignores the stamp") {
        // The load-bearing property: same body + different date must compare
        // equal, or every save rewrites the file and every plan looks fresh.
        let body = "# Plan — X\n1. [ ] step"
        let a = PlanFile.stamped(body, date: d1)
        let b = PlanFile.stamped(body, date: d2)
        runner.expect(PlanFile.stripStamp(a), equals: PlanFile.stripStamp(b), "stamp excluded from comparison")
        runner.expect(a != b, "the raw files DO differ (so a naive compare would churn)")
    }

    runner.test("a real body change is still detected") {
        let a = PlanFile.stamped("# Plan\n1. [ ] step", date: d1)
        let b = PlanFile.stamped("# Plan\n1. [x] step", date: d1)
        runner.expect(PlanFile.stripStamp(a) != PlanFile.stripStamp(b), "progress change detected")
    }
}


// MARK: - Step counting: nested bullets are sub-tasks, not steps (ADR-0068 add. 3)
//
// Observed 2026-08-19: MARVIN reported "Plan complete — all 6 top-level steps
// verified done" while the UI showed "1/12 · Paused" on the same plan. Both were
// right about different things. The lenient step regex (`^\s*` — any
// indentation) found 66 "steps" in a file with 6 numbered ones, because every
// indented sub-bullet was promoted to a top-level step.

runner.suite("plan-step-counting") {
    let plan = """
    # Plan — Retention sweep

    1. [ ] **Consolidate the research** into a per-kind schedule
       - [ ] **Sweep shape:** hardcoded per-kind sweep
       - [ ] **Garage deletion:** delete storage_ref and siblings
       - [ ] **Superseded chains:** deletion order for the self-FK
    2. [ ] **Draft the ADR** via the authoring skill
       - [x] decide sweep shape
       - [x] decide deletion order
    3. [ ] **Verify and close out:** make fast + make smoke
    """

    runner.test("counts only TOP-LEVEL markers as steps") {
        let steps = PlanParser.steps(from: plan)
        runner.expect(steps.count, equals: 3, "3 numbered steps, not 8")
    }

    runner.test("the promoted sub-bullets are gone from the step list") {
        let contents = PlanParser.steps(from: plan).map(\.content).joined(separator: " | ")
        runner.expect(!contents.contains("Sweep shape"), "nested bullet is not a step")
        runner.expect(!contents.contains("decide sweep shape"), "nested bullet is not a step")
        runner.expect(contents.contains("Consolidate the research"), "top-level step kept")
        runner.expect(contents.contains("Verify and close out"), "top-level step kept")
    }

    runner.test("a fully-bulleted top-level plan still parses") {
        let bulleted = "- [ ] First thing to do\n- [ ] Second thing to do"
        runner.expect(PlanParser.steps(from: bulleted).count, equals: 2, "top-level bullets count")
    }

    runner.test("FALLBACK: a plan that indents everything still yields steps") {
        // Zero steps would be worse than over-counting, so the lenient matcher
        // is retried when the strict pass finds nothing.
        let indented = "   - [ ] Only an indented item here\n   - [ ] And another one"
        runner.expect(PlanParser.steps(from: indented).count, equals: 2, "fallback engaged")
    }

    runner.test("PlanFile.render still overlays NESTED lines") {
        // The overlay legitimately marks sub-bullets; only step COUNTING changed.
        runner.expect(PlanParser.stepText(of: "   - [ ] a nested item") != nil, "nested still matches for render")
        runner.expect(PlanParser.stepText(of: "1. a top-level item") != nil, "top-level still matches")
    }
}


// MARK: - Plan file: no echoed duplicates, and step re-derivation (ADR-0068 add.3)
//
// (a) `PlanFile.render` injected a step's reconciled sub-tasks under its line
//     AND let the model's own nested bullets for the same items pass through —
//     duplicating every sub-task in the saved file.
// (b) The step-counting fix is prospective; a plan whose state was built by the
//     old parser keeps its inflated list, so the strip shows "1/12" for a 6-step
//     plan until the state is re-derived.

runner.suite("plan-file-dedupe-and-rederive") {
    func item(_ c: String, _ st: String = "completed") -> TodoItem {
        TodoItem(content: c, status: st, activeForm: nil)
    }

    let text = """
    # Plan — Retention

    1. Consolidate the research
       - decide sweep shape
       - decide deletion order
    2. Draft the ADR
    """

    runner.test("(a) an injected sub-task is not ALSO echoed from the text") {
        var s1 = PlanStep(content: "Consolidate the research", status: "in_progress")
        s1.subtasks = [item("decide sweep shape"), item("decide deletion order")]
        let plan = Plan(id: "p", title: "P", text: text, path: nil,
                        steps: [s1, PlanStep(content: "Draft the ADR", status: "pending")])
        let out = PlanFile.render(plan)
        let sweep = out.components(separatedBy: "decide sweep shape").count - 1
        let order = out.components(separatedBy: "decide deletion order").count - 1
        runner.expect(sweep, equals: 1, "sweep shape appears once, not twice")
        runner.expect(order, equals: 1, "deletion order appears once, not twice")
        runner.expect(out.contains("[x] decide sweep shape"), "the LIVE status survives")
    }

    runner.test("(a) a TOP-LEVEL line matching a sub-task name still survives") {
        // Only indented echoes are dropped; a real step must never vanish.
        var s1 = PlanStep(content: "Alpha", status: "in_progress")
        s1.subtasks = [item("Draft the ADR")]          // same text as step 2
        let plan = Plan(id: "p", title: "P",
                        text: "1. Alpha\n2. Draft the ADR", path: nil,
                        steps: [s1, PlanStep(content: "Draft the ADR", status: "pending")])
        let out = PlanFile.render(plan)
        runner.expect(out.contains("2."), "the top-level step line survives")
    }

    runner.test("(b) re-derive collapses promoted bullets back into sub-tasks") {
        // Stored state from the OLD parser: 4 "steps", 2 of them really nested.
        let stored = [
            PlanStep(content: "Consolidate the research", status: "in_progress"),
            PlanStep(content: "decide sweep shape", status: "completed"),
            PlanStep(content: "decide deletion order", status: "completed"),
            PlanStep(content: "Draft the ADR", status: "pending"),
        ]
        let fixed = PlanProgress.redriveSteps(text: text, existing: stored)
        runner.expect(fixed.count, equals: 2, "4 stored -> 2 real steps")
        runner.expect(fixed[0].subtasks.count, equals: 2, "both demoted under their parent")
        runner.expect(fixed[0].subtasks.allSatisfy { $0.status == "completed" },
                      "completed work is PRESERVED, not discarded")
        runner.expect(fixed[1].content, equals: "Draft the ADR", "later step kept in order")
    }

    runner.test("(b) a healthy plan is returned untouched") {
        let ok = [
            PlanStep(content: "Consolidate the research", status: "completed"),
            PlanStep(content: "Draft the ADR", status: "pending"),
        ]
        let out = PlanProgress.redriveSteps(text: text, existing: ok)
        runner.expect(out.count, equals: 2, "unchanged")
        runner.expect(out[0].status, equals: "completed", "status untouched")
    }

    runner.test("(b) never returns an empty plan when the text cannot be parsed") {
        let stored = [PlanStep(content: "Something", status: "completed")]
        let out = PlanProgress.redriveSteps(text: "prose with no list markers at all", existing: stored)
        runner.expect(out.count >= 1, "falls back rather than wiping the plan")
    }
}

// MARK: - Plan parser: a reading list is not a step list (ADR-0068 addendum 4)
//
// Observed 2026-08-25 on a real plan: 10 numbered steps followed by a
// `Sources:` block of six `- [ ] [title](url)` bullets. The top-level matcher
// counted 16 steps, TodoWrite `[N]` tags past 10 landed on URLs, and the state
// file showed MARVIN "in_progress" on a blog post. The same file held three
// contradictory copies of its step list, because the renderer re-appended
// rephrased steps every time the model echoed the file back as `# Plan`.
runner.suite("PlanParser · reference section (ADR-0068 add.4)") {

    let planWithSources = """
    # Plan — Fix the dashboards

    1. [ ] **Verify** the metric names on prod
    2. [ ] **Fix** the six dashboards
    3. [ ] **Ship** via the tag pipeline

    Sources:
    - [ ] [Grafana best practices](https://grafana.com/docs/best-practices/)
    - [ ] [Multi-tenant Loki dashboards](https://example.com/loki-tenants)
    - [x] [Repeating panels](https://example.com/repeating)
    """

    runner.test("bullets under a Sources: heading are not steps") {
        let steps = PlanParser.steps(from: planWithSources)
        runner.expect(steps.count, equals: 3, "3 steps, not 6")
        let all = steps.map(\.content).joined(separator: " | ")
        runner.expect(!all.contains("https://"), "no URL became a step")
    }

    runner.test("the heading matches its common spellings") {
        for h in ["Sources:", "## References", "**See also**", "Further reading", "sources"] {
            runner.expect(PlanParser.isReferenceHeading(h), "'\(h)' opens a reference section")
        }
        runner.expect(!PlanParser.isReferenceHeading("1. Source the config from Vault"), "a step mentioning 'source' is not a heading")
        runner.expect(!PlanParser.isReferenceHeading("Sources of truth: the ADR and the graph"), "prose is not a heading")
    }

    runner.test("a link-only bullet is dropped even OUTSIDE a reference section") {
        let plan = "1. [ ] Do the work\n2. [ ] [Just a link](https://example.com)\n3. [ ] More work"
        runner.expect(PlanParser.steps(from: plan).count, equals: 2, "the citation is skipped")
    }

    runner.test("a step that CONTAINS a link is still a step") {
        let plan = "1. [ ] Follow [the guide](https://example.com) to migrate\n2. [ ] Verify"
        runner.expect(PlanParser.steps(from: plan).count, equals: 2, "prose + link is work")
    }

    runner.test("redriveSteps DROPS stored citation-steps rather than demoting them") {
        let stale = [
            PlanStep(content: "Verify the metric names on prod", status: "completed"),
            PlanStep(content: "Fix the six dashboards", status: "in_progress"),
            PlanStep(content: "Ship via the tag pipeline", status: "pending"),
            PlanStep(content: "[Grafana best practices](https://grafana.com/docs/best-practices/)", status: "pending"),
            PlanStep(content: "[Repeating panels](https://example.com/repeating)", status: "in_progress"),
        ]
        let fixed = PlanProgress.redriveSteps(text: planWithSources, existing: stale)
        runner.expect(fixed.count, equals: 3, "the two citations are gone")
        runner.expect(fixed.last?.subtasks.isEmpty == true, "and were NOT nested under the last real step")
        runner.expect(fixed[1].status, equals: "in_progress", "real step statuses survive")
    }

    runner.test("render leaves the Sources block untouched — no checkboxes, no injections") {
        var plan = Plan(id: "p", title: "t", text: planWithSources, path: nil,
                        steps: PlanParser.steps(from: planWithSources))
        plan.steps[0].status = "completed"
        plan.steps[1].subtasks = [TodoItem(content: "Fix tenant-health.json", status: "completed", activeForm: nil)]
        let out = PlanFile.render(plan)
        runner.expect(out.contains("1. [x] **Verify**"), "step 1 overlaid")
        runner.expect(out.contains("  - [x] Fix tenant-health.json"), "sub-task injected under step 2")
        // The reference lines pass through byte-for-byte.
        runner.expect(out.contains("- [ ] [Grafana best practices](https://grafana.com/docs/best-practices/)"), "source line verbatim")
        runner.expect(out.contains("- [x] [Repeating panels](https://example.com/repeating)"), "source line verbatim, box preserved")
        runner.expect(out.components(separatedBy: "Fix tenant-health.json").count == 2, "sub-task injected exactly once")
    }

    runner.test("render does NOT re-append a rephrased step that is already in the text") {
        // The model shortened step 2's wording in TodoWrite; the exact-id match
        // misses, but the fuzzy match must catch it — otherwise it is appended,
        // echoed back, and appended again on every render.
        var plan = Plan(id: "p", title: "t", text: planWithSources, path: nil,
                        steps: PlanParser.steps(from: planWithSources))
        plan.steps[1] = PlanStep(content: "Fix the six dashboards against verified names", status: "in_progress")
        let once = PlanFile.render(plan)
        // The source line (`**Fix** the six dashboards`) stays; the rephrased
        // wording must NOT be appended as a second copy.
        runner.expect(once.contains("2. [ ] **Fix** the six dashboards"), "original line kept")
        runner.expect(!once.contains("- [ ] Fix the six dashboards against verified names"),
                      "rephrased step is not appended")
        // Simulate the echo loop: adopt the rendered output as the new source text.
        plan.text = once
        let twice = PlanFile.render(plan)
        runner.expect(!twice.contains("- [ ] Fix the six dashboards against verified names"),
                      "still not appended after a round-trip")
        runner.expect(twice.components(separatedBy: "the six dashboards").count == 2,
                      "exactly one line mentions the step after a round-trip")
    }

    runner.test("a genuinely new step (no line in the text) is still appended") {
        var plan = Plan(id: "p", title: "t", text: planWithSources, path: nil,
                        steps: PlanParser.steps(from: planWithSources))
        plan.steps.append(PlanStep(content: "Additional work: rotate the Loki API key", status: "pending"))
        let out = PlanFile.render(plan)
        runner.expect(out.contains("- [ ] Additional work: rotate the Loki API key"), "discovered work lands in the file")
    }
}

// MARK: - Plan parser: DoD bullets are criteria, not steps; [x] reads back
//
// Observed 2026-09-07 on a real plan ("Close the last 7 backlog items"): the
// Golden Rule 8 template puts the Definition of Done as column-0 `- [ ]`
// bullets above the numbered steps, so the top-level matcher counted 13
// "steps" in a plan with 8. TodoWrite `[N]` tags never aligned, the ADR-0052
// rebase guard distrusted every batch, and 47 restatement sub-tasks piled up
// under "Ship". Separately, re-seeding from the RENDERED file showed 0/13:
// `stepText` kept the `[x]` prefix, so a checked step's id normalized to
// "x …" and could never match its own recovery id from `completedStepIds`.
runner.suite("PlanParser · DoD criteria + checkbox read-back") {

    let planWithDoD = """
    # Plan — Close the backlog items

    **Definition of Done**
    - [ ] Items resolved with evidence
    - [ ] make fast green and vitest green
    - [ ] MR opened against main

    1. [ ] **Sweep** the listed files
    2. [ ] **Fix** the backup schedule display
    3. [ ] **Ship** via MR
    """

    runner.test("bullets under a Definition of Done heading are not steps") {
        let steps = PlanParser.steps(from: planWithDoD)
        runner.expect(steps.count, equals: 3, "3 steps, not 6")
        let all = steps.map(\.content).joined(separator: " | ")
        runner.expect(!all.contains("Items resolved with evidence"), "no criterion became a step")
    }

    runner.test("the criteria heading matches its common spellings") {
        for h in ["**Definition of Done**", "## Scope of Done", "Definition of Done:", "Acceptance criteria", "definition of done"] {
            runner.expect(PlanParser.isCriteriaHeading(h), "'\(h)' opens a criteria block")
        }
        runner.expect(!PlanParser.isCriteriaHeading("1. Write the Definition of Done first"), "a step mentioning DoD is not a heading")
        runner.expect(!PlanParser.isCriteriaHeading("The Definition of Done lives in docs/"), "prose is not a heading")
    }

    runner.test("the criteria block ends at the first non-bullet line") {
        let plan = """
        **Definition of Done**
        - [ ] criterion one
        - [ ] criterion two

        1. [ ] Real step
        - [ ] Another real step (bullet steps after the block still count)
        """
        let steps = PlanParser.steps(from: plan)
        runner.expect(steps.count, equals: 2, "criteria excluded, both steps kept")
        runner.expect(steps.first?.content.contains("Real step") == true, "numbered step survives")
    }

    runner.test("a checked step line seeds status completed, unchecked pending") {
        let rendered = """
        # Plan — t

        1. [x] Done already
        2. [ ] Still open
        """
        let steps = PlanParser.steps(from: rendered)
        runner.expect(steps.count, equals: 2, "two steps")
        runner.expect(steps[0].status, equals: "completed", "[x] reads back as completed")
        runner.expect(steps[1].status, equals: "pending", "[ ] stays pending")
    }

    runner.test("a checked step's id matches its own recovery id (box stripped)") {
        let rendered = "1. [x] Sweep the listed files\n2. [ ] Ship via MR"
        let seeded = PlanParser.steps(from: rendered)
        let recovered = PlanFile.completedStepIds(inRenderedFile: rendered)
        runner.expect(recovered.contains(seeded[0].id), "seeded id and recovered id agree")
        runner.expect(!seeded[0].id.hasPrefix("x "), "no 'x' leaks into the id")
    }

    runner.test("render passes DoD lines through verbatim — no overlay, no injections") {
        var plan = Plan(id: "p", title: "t", text: planWithDoD, path: nil,
                        steps: PlanParser.steps(from: planWithDoD))
        plan.steps[0].status = "completed"
        plan.steps[0].subtasks = [TodoItem(content: "prod-backup-dump.sh", status: "completed", activeForm: nil)]
        let out = PlanFile.render(plan)
        runner.expect(out.contains("1. [x] **Sweep**"), "step 1 overlaid")
        runner.expect(out.contains("- [ ] Items resolved with evidence"), "criterion line verbatim")
        runner.expect(!out.contains("- [ ] [ ] Items"), "no double box on a criterion")
        runner.expect(out.components(separatedBy: "prod-backup-dump.sh").count == 2, "sub-task lands under its step, not the DoD")
    }

    runner.test("redriveSteps heals a spine that absorbed DoD bullets as steps") {
        let stale = [
            PlanStep(content: "Items resolved with evidence", status: "completed"),
            PlanStep(content: "make fast green and vitest green", status: "completed"),
            PlanStep(content: "MR opened against main", status: "completed"),
            PlanStep(content: "Sweep the listed files", status: "completed"),
            PlanStep(content: "Fix the backup schedule display", status: "in_progress"),
            PlanStep(content: "Ship via MR", status: "pending"),
        ]
        let fixed = PlanProgress.redriveSteps(text: planWithDoD, existing: stale)
        runner.expect(fixed.count, equals: 3, "the three criteria are gone")
        runner.expect(fixed[0].status, equals: "completed", "real step statuses survive")
        runner.expect(fixed[1].status, equals: "in_progress", "in-flight step survives")
    }
}

// MARK: - Source decorations (colour swatches + Markdown front matter)

runner.suite("SourceDecorations") {
    runner.test("hex literals scan in every accepted width") {
        let hits = ColorLiteralScanner.scan("a #285232 b #abc c #11223344 d 0xFF8800")
        runner.expect(hits.count, equals: 4, "four literals")
        // #285232 -> 40/82/50
        runner.expect(Int((hits[0].red * 255).rounded()), equals: 40, "6-digit red")
        runner.expect(Int((hits[0].green * 255).rounded()), equals: 82, "6-digit green")
        // #abc expands to #aabbcc
        runner.expect(Int((hits[1].red * 255).rounded()), equals: 170, "3-digit expands each nibble")
        // 8 digits are RRGGBBAA, so alpha is the LAST byte
        runner.expect(Int((hits[2].alpha * 255).rounded()), equals: 68, "8-digit alpha is trailing")
        runner.expect(Int((hits[3].red * 255).rounded()), equals: 255, "0x prefix accepted")
    }

    runner.test("a hex run glued to a word, or of the wrong width, is not a colour") {
        runner.expect(ColorLiteralScanner.scan("id#123456x").isEmpty, "trailing word char rejected")
        runner.expect(ColorLiteralScanner.scan("#12345").isEmpty, "5 digits is not a colour")
        runner.expect(ColorLiteralScanner.scan("#1234567").isEmpty, "7 digits is not a colour")
    }

    runner.test("rgb() and rgba() parse, and out-of-range channels are refused") {
        let hits = ColorLiteralScanner.scan("rgb(255, 0, 136) and rgba(0,0,0,0.5) and rgb(300,0,0)")
        runner.expect(hits.count, equals: 2, "the 300 channel is not a colour")
        runner.expect(Int((hits[0].blue * 255).rounded()), equals: 136, "rgb blue")
        runner.expect(hits[1].alpha, equals: 0.5, "rgba alpha")
    }

    runner.test("the scan is capped so a generated palette cannot stall a keystroke") {
        let many = Array(repeating: "#285232", count: 900).joined(separator: " ")
        runner.expect(ColorLiteralScanner.scan(many, limit: 100).count, equals: 100, "limit honoured")
    }

    runner.test("ranges point at the literal in the original string") {
        let text = "primary: \"#285232\""
        let hit = ColorLiteralScanner.scan(text)[0]
        let ns = text as NSString
        runner.expect(ns.substring(with: NSRange(location: hit.location, length: hit.length)),
                      equals: "#285232", "range round-trips")
    }

    runner.test("front matter flattens nested keys and returns the body") {
        let doc = """
        ---
        name: AgriCore OS
        colors:
          primary: "#285232"
          state-success: "#18794e"
        ---
        # Heading

        Body text.
        """
        let out = MarkdownFrontMatterParser.split(doc)
        runner.expect(out.frontMatter.count, equals: 3, "three leaf values")
        runner.expect(out.frontMatter[0].key, equals: "name", "top-level key")
        runner.expect(out.frontMatter[1].key, equals: "colors.primary", "nested key is dotted")
        runner.expect(out.frontMatter[1].value, equals: "#285232", "quotes stripped")
        runner.expect(out.body.hasPrefix("# Heading"), "body starts after the closing fence")
    }

    runner.test("a document without front matter is returned untouched") {
        let doc = "# Just a heading\n\nBody."
        let out = MarkdownFrontMatterParser.split(doc)
        runner.expect(out.frontMatter.isEmpty, "no pairs")
        runner.expect(out.body, equals: doc, "body is the whole document")
    }

    runner.test("an unclosed opening fence is a rule, not front matter") {
        let doc = "---\nname: x\n\nstill body"
        let out = MarkdownFrontMatterParser.split(doc)
        runner.expect(out.frontMatter.isEmpty, "no pairs without a closing fence")
        runner.expect(out.body, equals: doc, "nothing consumed")
    }

    runner.test("dedent closes a nested scope so a later top-level key is not dotted") {
        let doc = """
        ---
        colors:
          primary: "#111111"
        typography: sans
        ---
        body
        """
        let out = MarkdownFrontMatterParser.split(doc)
        runner.expect(out.frontMatter[1].key, equals: "typography", "scope popped on dedent")
    }
}

// MARK: - FileSystemWatcher (real FSEvents against a temp directory)

runner.suite("FileSystemWatcher") {
    runner.test("ignores paths the file tree would never render") {
        let w = FileSystemWatcher(path: "/tmp") {}
        runner.expect(w.isRelevant("/p/src/main.swift"), "a source file is relevant")
        runner.expect(w.isRelevant("/p/.marvin/backlog/x.md"), ".marvin IS shown, so it counts")
        runner.expect(!w.isRelevant("/p/.git/index.lock"), ".git churn is ignored")
        runner.expect(!w.isRelevant("/p/node_modules/x/y.js"), "node_modules ignored")
        runner.expect(!w.isRelevant("/p/graphify-out/cache/a.json"), "graph cache ignored")
        runner.expect(!w.isRelevant("/p/apps/web/dist/bundle.js"), "nested build output ignored")
    }

    runner.test("fires on a real file creation inside the watched directory") {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("marvin-fswatch-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fired = Locked(false)
        let w = FileSystemWatcher(path: dir.path) { fired.set(true) }
        w.start()
        // FSEvents needs a beat to register the stream before writes count.
        pumpRunLoop(for: 0.4)
        try? "hello".write(to: dir.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)

        // The watcher delivers on the MAIN queue (its consumer is SwiftUI), so
        // the wait has to RUN the main run loop rather than block it. Blocking
        // on a semaphore here reported a false failure and sent the first
        // investigation after a decoding bug that did not exist.
        let deadline = Date().addingTimeInterval(5)
        while !fired.get(), Date() < deadline { pumpRunLoop(for: 0.05) }
        w.stop()
        runner.expect(fired.get(), "watcher reported the new file within 5s")
    }

    runner.test("stops delivering after stop()") {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("marvin-fswatch-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let count = Locked(0)
        let w = FileSystemWatcher(path: dir.path) { count.set(count.get() + 1) }
        w.start()
        pumpRunLoop(for: 0.4)
        w.stop()
        try? "x".write(to: dir.appendingPathComponent("after-stop.txt"), atomically: true, encoding: .utf8)
        pumpRunLoop(for: 1.0)
        runner.expect(count.get(), equals: 0, "no callbacks after stop")
    }
}

runner.suite("SSEFrameParser") {
    /// Feed a whole response body through the parser, the way a byte stream
    /// arrives, and collect every frame it produced.
    func frames(_ body: String) -> [SSEFrame] {
        var parser = SSEFrameParser()
        var out = parser.consume(contentsOf: Array(body.utf8))
        if let tail = parser.finish() { out.append(tail) }
        return out
    }

    // THE regression. This is the exact body `/api/terminal/run` sends for
    // `pwd`, and `for try await line in bytes.lines` framed zero events from
    // it because Foundation never yields the empty line between them.
    runner.test("splits a real terminal response into one frame per event") {
        // Exactly what /api/terminal/run sends for `pwd`.
        let body =
            "event: started\ndata: {\"pid\":4242}\n\n"
            + "event: stdout\ndata: {\"data\":\"/Users/me/proj\\n\"}\n\n"
            + "event: exit\ndata: {\"code\":0,\"durationMs\":7}\n\n"
        let got = frames(body)
        runner.expect(got.count, equals: 3, "three events, not one run-on buffer")
        runner.expect(got.first?.name, equals: "started", "first event name")
        runner.expect(got.first?.data, equals: #"{"pid":4242}"#, "first event payload")
        runner.expect(got.last?.name, equals: "exit", "exit event is emitted")
        // The missing exit line was the fingerprint of the bug in the UI.
        runner.expect(got.last?.data, equals: #"{"code":0,"durationMs":7}"#, "exit payload")
    }

    runner.test("an empty line with nothing buffered is not a frame") {
        // Heartbeat blank lines must not synthesise empty events.
        runner.expect(frames("\n\n\n").isEmpty, "blank lines alone produce nothing")
    }

    runner.test("ignores comments, id and retry fields") {
        let got = frames(": keep-alive\nid: 7\nretry: 500\nevent: ping\ndata: {}\n\n")
        runner.expect(got.count, equals: 1, "one frame")
        runner.expect(got.first?.name, equals: "ping", "name survives the noise")
        runner.expect(got.first?.data, equals: "{}", "data survives the noise")
    }

    runner.test("joins repeated data lines with a newline") {
        let got = frames("event: e\ndata: one\ndata: two\n\n")
        runner.expect(got.first?.data, equals: "one\ntwo", "multi-line data")
    }

    runner.test("strips exactly one space after the colon") {
        let got = frames("event: e\ndata:  padded\n\n")
        runner.expect(got.first?.data, equals: " padded", "second space is payload")
    }

    runner.test("frames identically whether the wire uses LF or CRLF") {
        let lf = frames("event: e\ndata: {\"a\":1}\n\n")
        let crlf = frames("event: e\r\ndata: {\"a\":1}\r\n\r\n")
        runner.expect(crlf.count, equals: lf.count, "same frame count")
        runner.expect(crlf.first?.data, equals: lf.first?.data, "same payload")
    }

    runner.test("reassembles an event split across arbitrary byte chunks") {
        // The real failure mode is a payload arriving in pieces: a 10 KB
        // cli.event does not land in one read.
        let body = "event: stdout\ndata: {\"data\":\"hello world\"}\n\n"
        var parser = SSEFrameParser()
        var got: [SSEFrame] = []
        for byte in Array(body.utf8) {
            if let f = parser.consume(byte) { got.append(f) }
        }
        if let tail = parser.finish() { got.append(tail) }
        runner.expect(got.count, equals: 1, "one frame from byte-at-a-time feeding")
        runner.expect(got.first?.data, equals: #"{"data":"hello world"}"#, "payload intact")
    }

    runner.test("flushes a truncated event that never got its blank line") {
        let got = frames("event: stdout\ndata: {\"data\":\"partial\"}")
        runner.expect(got.count, equals: 1, "trailing event is not discarded")
        runner.expect(got.first?.name, equals: "stdout", "name preserved")
    }
}

runner.suite("TerminalEnvironment") {
    runner.test("strips MARVIN's own credentials and keeps the user's") {
        let env = TerminalEnvironment.make(
            from: ["ANTHROPIC_API_KEY": "sk", "CLAUDE_CODE_OAUTH_TOKEN": "t", "NPM_TOKEN": "keep", "HOME": "/Users/x", "PATH": "/usr/bin:/bin"],
            columns: 120, rows: 40
        )
        runner.expect(env["ANTHROPIC_API_KEY"] == nil, "api key scrubbed")
        runner.expect(env["CLAUDE_CODE_OAUTH_TOKEN"] == nil, "oauth token scrubbed")
        runner.expect(env["NPM_TOKEN"], equals: "keep", "user token preserved")
        runner.expect(env["TERM"], equals: "xterm-256color", "TERM set")
        runner.expect(env["COLUMNS"], equals: "120", "COLUMNS set")
        runner.expect(env["PATH"]?.hasPrefix("/opt/homebrew/bin:") == true, "homebrew prepended")
        runner.expect(env["PATH"]?.contains("/Users/x/.local/bin") == true, "user local bin added")
        runner.expect(env["LANG"], equals: "en_US.UTF-8", "LANG defaulted")
    }
    runner.test("login shell argv0") {
        let sh = TerminalEnvironment.shell(from: ["SHELL": "/bin/zsh"])
        runner.expect(sh.path, equals: "/bin/zsh", "path")
        runner.expect(sh.argv0, equals: "-zsh", "argv0 marks a login shell")
        runner.expect(TerminalEnvironment.shell(from: [:]).path, equals: "/bin/zsh", "default shell")
    }
}

/// Spawn a deterministic /bin/sh on a pty and collect its output.
final class PTYHarness {
    let pty: PTYProcess
    private let buffer = Locked<String>("")
    private let exitStatus = Locked<Int32?>(nil)
    init(cwd: String = "/tmp", columns: Int = 80, rows: Int = 24, shell: String = "/bin/sh", arguments: [String] = []) throws {
        var env = TerminalEnvironment.make(from: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()], columns: columns, rows: rows)
        env["PS1"] = ""  // no prompt noise in the output we assert on
        env["PROMPT"] = ""  // zsh's name for it
        let argv0 = (shell as NSString).lastPathComponent
        pty = try PTYProcess(executable: shell, argv0: argv0, arguments: arguments, environment: env, workingDirectory: cwd, columns: columns, rows: rows)
        pty.onOutput = { [buffer] data in buffer.set(buffer.get() + String(decoding: data, as: UTF8.self)) }
        pty.onExit = { [exitStatus] st in exitStatus.set(st) }
    }
    var output: String { buffer.get() }
    var exited: Int32? { exitStatus.get() }
    /// Poll until `output` contains `needle` (the run loop keeps spinning).
    @discardableResult
    func wait(for needle: String, timeout: TimeInterval = 5) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if buffer.get().contains(needle) { return true }
            pumpRunLoop(for: 0.05)
        }
        return false
    }
    func waitExit(timeout: TimeInterval = 5) -> Int32? {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, exitStatus.get() == nil { pumpRunLoop(for: 0.05) }
        return exitStatus.get()
    }
}

runner.suite("PTYProcess") {
    runner.test("a real tty: output arrives and the shell sees a terminal") {
        guard let h = try? PTYHarness() else { runner.expect(false, "spawn"); return }
        h.pty.write("echo HELLO_$((1+1)); [ -t 0 ] && echo IS_TTY\n")
        runner.expect(h.wait(for: "HELLO_2"), "echo output received")
        runner.expect(h.wait(for: "IS_TTY"), "stdin is a tty")
        h.pty.terminate()
    }

    runner.test("cd persists across commands — the thing the old terminal could not do") {
        guard let h = try? PTYHarness() else { runner.expect(false, "spawn"); return }
        h.pty.write("cd /usr\n")
        h.pty.write("pwd\n")
        runner.expect(h.wait(for: "/usr\n") || h.wait(for: "/usr\r\n"), "pwd after cd shows /usr")
        h.pty.terminate()
    }

    // 2026-09-09: the spawn must ATTACH the tty. bash-as-sh attaches itself
    // at job-control init, which hid a spawn that attached nothing for a
    // week; zsh does not, and the user's Ctrl-C echoed `^C` and stopped
    // nothing. `zsh -f` (no rc files) is the shell this has to hold for.
    runner.test("the child owns the tty even when it is zsh, which does not attach itself") {
        guard let h = try? PTYHarness(shell: "/bin/zsh", arguments: ["-f"]) else { runner.expect(false, "spawn zsh"); return }
        h.pty.write("echo TTY_IS_$(ps -o tty= -p $$ | tr -d ' ')\n")
        runner.expect(h.wait(for: "TTY_IS_ttys"), "zsh reports a controlling tty, not ??")
        h.pty.write("sleep 30\n")
        pumpRunLoop(for: 0.4)
        h.pty.write(Data([0x03]))
        h.pty.write("echo ALIVE_AFTER\n")
        runner.expect(h.wait(for: "ALIVE_AFTER", timeout: 3), "zsh answers within 3s — sleep was killed by Ctrl-C")
        h.pty.terminate()
    }

    // THE gate for the rest of the terminal work: without a controlling
    // tty there is no foreground process group and 0x03 is swallowed.
    runner.test("Ctrl-C interrupts the foreground job") {
        guard let h = try? PTYHarness() else { runner.expect(false, "spawn"); return }
        h.pty.write("sleep 30\n")
        pumpRunLoop(for: 0.4)
        h.pty.write(Data([0x03]))
        h.pty.write("echo ALIVE_AFTER\n")
        runner.expect(h.wait(for: "ALIVE_AFTER", timeout: 3), "shell answers within 3s — sleep was killed")
        h.pty.terminate()
    }

    runner.test("window size reaches the child, before and after resize") {
        guard let h = try? PTYHarness(columns: 100, rows: 30) else { runner.expect(false, "spawn"); return }
        h.pty.write("stty size\n")
        runner.expect(h.wait(for: "30 100"), "initial 30x100")
        h.pty.resize(columns: 132, rows: 43)
        h.pty.write("stty size\n")
        runner.expect(h.wait(for: "43 132"), "after resize 43x132")
        h.pty.terminate()
    }

    runner.test("exit status is reported once, with the code") {
        guard let h = try? PTYHarness() else { runner.expect(false, "spawn"); return }
        h.pty.write("exit 3\n")
        let st = h.waitExit()
        runner.expect(st != nil, "onExit fired")
        runner.expect(st.flatMap(PTYProcess.exitCode(from:)), equals: 3, "exit code 3")
        runner.expect(!h.pty.isRunning, "isRunning false after exit")
    }

    runner.test("terminate() hangs the session up and nothing is left running") {
        guard let h = try? PTYHarness() else { runner.expect(false, "spawn"); return }
        h.pty.write("sleep 60\n")
        pumpRunLoop(for: 0.3)
        let pid = h.pty.pid
        h.pty.terminate(grace: 0.5)
        let st = h.waitExit(timeout: 4)
        runner.expect(st != nil, "shell exited after SIGHUP")
        pumpRunLoop(for: 0.3)
        // The whole process group must be gone — no orphan `sleep`.
        runner.expect(kill(-pid, 0) != 0, "process group gone (kill -pid,0 fails)")
    }
}

runner.suite("SubagentLedger") {
    func ev(_ json: String) -> Data { Data(json.utf8) }
    runner.test("counts dispatches by type, tracks running via task_started/notification") {
        var l = SubagentLedger()
        runner.expect(l.apply(cliEventData: ev(#"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Agent","input":{"subagent_type":"scout","prompt":"x"}},{"type":"tool_use","name":"Read","input":{}}]}}"#)), "dispatch counted")
        runner.expect(l.summary.dispatchedByType["scout"], equals: 1, "scout dispatched")
        runner.expect(l.apply(cliEventData: ev(#"{"type":"system","subtype":"task_started","task_id":"t1","task_type":"local_agent","subagent_type":"scout","is_backgrounded":true}"#)), "started")
        runner.expect(l.summary.running, equals: 1, "running 1")
        runner.expect(l.summary.background, equals: 1, "background 1")
        runner.expect(!l.apply(cliEventData: ev(#"{"type":"system","subtype":"task_started","task_id":"b1","task_type":"local_bash","description":"sleep"}"#)), "bash task ignored")
        runner.expect(l.apply(cliEventData: ev(#"{"type":"system","subtype":"task_notification","task_id":"t1","status":"completed"}"#)), "settled")
        runner.expect(l.summary.running, equals: 0, "running 0")
        runner.expect(l.summary.completed, equals: 1, "completed 1")
        runner.expect(!l.apply(cliEventData: ev(#"{"type":"system","subtype":"task_notification","task_id":"zzz","status":"completed"}"#)), "unknown task ignored")
    }
    // The graphify fan-out shape: several graph-extractor chunks dispatched in
    // ONE assistant message, interleaved with a thinking block. The popover
    // showed zero for these — not because the ledger missed them, but because
    // nothing fed it live (only the transcript-replay path called `apply`).
    // The wiring itself lives in a SwiftUI view and is not reachable from this
    // runner; this pins the parsing the wiring now depends on.
    runner.test("counts a fan-out of several subagents in one message, past a thinking block") {
        var l = SubagentLedger()
        let json = #"""
        {"type":"assistant","message":{"content":[
          {"type":"thinking"},
          {"type":"tool_use","name":"Agent","input":{"subagent_type":"graph-extractor","description":"graphify semantic extraction chunk 1/5"}},
          {"type":"tool_use","name":"Agent","input":{"subagent_type":"graph-extractor","description":"graphify semantic extraction chunk 2/5"}},
          {"type":"tool_use","name":"Agent","input":{"subagent_type":"advisor","description":"advisor: schema"}}
        ]}}
        """#
        runner.expect(l.apply(cliEventData: ev(json)), "fan-out counted")
        runner.expect(l.summary.dispatchedByType["graph-extractor"], equals: 2, "both chunks")
        runner.expect(l.summary.dispatchedByType["advisor"], equals: 1, "advisor alongside")
        runner.expect(l.summary.dispatched, equals: 3, "total across types")
    }
    runner.test("pre-rename Task dispatches and untyped dispatches still count") {
        var l = SubagentLedger()
        l.apply(cliEventData: ev(#"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Task","input":{"subagent_type":"advisor"}},{"type":"tool_use","name":"Agent","input":{"prompt":"p"}}]}}"#))
        runner.expect(l.summary.dispatchedByType["advisor"], equals: 1, "advisor via Task")
        runner.expect(l.summary.dispatchedByType["general-purpose"], equals: 1, "untyped = general-purpose")
        runner.expect(l.summary.dispatched, equals: 2, "total")
    }
}

runner.suite("BottomPanel") {
    runner.test("activating selects, and closes only when it is already the visible tab") {
        var st = BottomPanelState(isOpen: false, activeTab: .terminal)
        st = st.activating(.problems)
        runner.expect(st.isOpen, "opens")
        runner.expect(st.activeTab, equals: .problems, "selects problems")
        st = st.activating(.terminal)
        runner.expect(st.isOpen, "switching tab keeps it open")
        runner.expect(st.activeTab, equals: .terminal, "selects terminal")
        st = st.activating(.terminal)
        runner.expect(!st.isOpen, "clicking the visible tab closes (VS Code semantics)")
        runner.expect(st.activeTab, equals: .terminal, "selection remembered while closed")
    }

    runner.test("revealing never closes — a build task cannot hide its own output") {
        var st = BottomPanelState(isOpen: true, activeTab: .terminal)
        st = st.revealing(.terminal)
        runner.expect(st.isOpen, "still open after a second reveal")
        st = BottomPanelState(isOpen: false, activeTab: .graph).revealing(.problems)
        runner.expect(st.isOpen && st.activeTab == .problems, "opens on the revealed tab")
    }

    runner.test("toggled opens and closes without changing the selection") {
        let st = BottomPanelState(isOpen: true, activeTab: .graph).toggled()
        runner.expect(!st.isOpen, "closed")
        runner.expect(st.activeTab, equals: .graph, "selection kept")
        runner.expect(st.toggled().isOpen, "reopens")
    }
}

runner.suite("BottomPanelMigration") {
    runner.test("an existing user's several-panes-open layout resolves by precedence") {
        // The real shape on disk today: {terminal: true, preview: true}.
        let st = BottomPanelMigration.resolve(terminal: true, problems: false, preview: true, graph: false)
        runner.expect(st.isOpen, "open")
        runner.expect(st.activeTab, equals: .terminal, "terminal wins — it has running state")
        runner.expect(
            BottomPanelMigration.resolve(terminal: false, problems: true, preview: false, graph: true).activeTab,
            equals: .problems, "problems beats graph"
        )
    }

    runner.test("a legacy preview-only layout resolves to a CLOSED panel") {
        // Preview left the bottom panel — it is an editor surface now. An
        // existing install whose only open bottom pane was Preview must land
        // on a closed panel rather than on some arbitrary substitute tab:
        // their preview moved, it did not disappear, and silently opening
        // Terminal in its place would be a worse answer than opening nothing.
        let st = BottomPanelMigration.resolve(
            terminal: false, problems: false, preview: true, graph: false
        )
        runner.expect(!st.isOpen, "panel closed")
    }

    runner.test("preview is no longer a bottom tab at all") {
        runner.expect(BottomPanelTab.allCases.count, equals: 3, "problems, terminal, graph")
        runner.expect(
            BottomPanelTab.allCases.contains { $0.rawValue == "preview" } == false,
            equals: true, "no preview tab"
        )
        // The projection still WRITES the key, so an older build reading this
        // payload sees a boolean it understands rather than a missing field.
        let p = BottomPanelMigration.project(BottomPanelState(isOpen: true, activeTab: .terminal))
        runner.expect(p.preview, equals: false, "projected preview is always false now")
    }

    runner.test("no bottom pane on = closed, and the stored tab survives") {
        let st = BottomPanelMigration.resolve(terminal: false, problems: false, preview: false, graph: false, stored: .problems)
        runner.expect(!st.isOpen, "closed")
        runner.expect(st.activeTab, equals: .problems, "stored selection kept for next open")
        runner.expect(
            BottomPanelMigration.resolve(terminal: false, problems: false, preview: false, graph: false).activeTab,
            equals: .terminal, "default selection"
        )
    }

    runner.test("a stored tab wins over precedence when it is on") {
        let st = BottomPanelMigration.resolve(terminal: true, problems: true, preview: false, graph: false, stored: .problems)
        runner.expect(st.activeTab, equals: .problems, "stored beats precedence")
        // …but not when it is off — that payload is stale.
        runner.expect(
            BottomPanelMigration.resolve(terminal: true, problems: false, preview: false, graph: false, stored: .problems).activeTab,
            equals: .terminal, "stale stored tab ignored"
        )
    }

    runner.test("round-trips through the legacy projection an older build reads") {
        for tab in BottomPanelTab.allCases {
            let p = BottomPanelMigration.project(BottomPanelState(isOpen: true, activeTab: tab))
            let back = BottomPanelMigration.resolve(terminal: p.terminal, problems: p.problems, preview: p.preview, graph: p.graph)
            runner.expect(back.activeTab, equals: tab, "round-trip \(tab.rawValue)")
            runner.expect(back.isOpen, "round-trip open \(tab.rawValue)")
        }
        let closed = BottomPanelMigration.project(BottomPanelState(isOpen: false, activeTab: .terminal))
        runner.expect(!closed.terminal && !closed.problems && !closed.preview && !closed.graph, "closed projects all-false")
    }
}

runner.suite("LanguageDetection") {
    // 2026-08-30 — a Makefile rendered as plain text next to the same file
    // coloured in another IDE. The language WAS recognised; the viewer bailed
    // on `fileExtension.isEmpty` before asking. These pin the by-name set so
    // the detection half can't silently regress.
    func lang(_ name: String) -> String? {
        let ext = (name as NSString).pathExtension
        return LanguageDetection.languageId(forExtension: ext, filename: name)
    }
    runner.test("recognises extensionless files by name") {
        runner.expect(lang("Makefile"), equals: "makefile", "Makefile")
        runner.expect(lang("GNUmakefile"), equals: "makefile", "GNUmakefile")
        runner.expect(lang("Makefile.local"), equals: "makefile", "Makefile.local")
        runner.expect(lang("Dockerfile"), equals: "dockerfile", "Dockerfile")
        runner.expect(lang("Dockerfile.prod"), equals: "dockerfile", "Dockerfile.prod")
        runner.expect(lang(".env"), equals: "bash", ".env")
        runner.expect(lang(".gitignore"), equals: "bash", ".gitignore")
    }
    runner.test("covers the languages this project is actually made of") {
        // The user's project: 2216 .java, 327 .sql, 413 .ts, 61 .yaml.
        runner.expect(lang("Service.java"), equals: "java", "java")
        runner.expect(lang("V1__init.sql"), equals: "sql", "sql")
        runner.expect(lang("app.ts"), equals: "typescript", "ts")
        runner.expect(lang("compose.yaml"), equals: "yaml", "yaml")
        runner.expect(lang("pom.xml"), equals: "xml", "xml")
    }
    runner.test("returns nil for genuinely unknown files, so callers can fall back") {
        runner.expect(lang("photo.heic") == nil, "unknown extension")
        runner.expect(lang("Anexa") == nil, "unknown extensionless name")
    }
}

/// Mirrors `FilesServiceError` / `ChatServiceError` from the MARVIN app
/// target, which `MARVINTests` cannot import (executable targets can't be
/// linked). The SHAPE is what matters: a Swift enum carrying the transport
/// failure as an associated value. Bridging one of these to NSError yields an
/// empty userInfo — which is why the first version of BenignCancellation,
/// written against a hand-built NSError with NSUnderlyingErrorKey, never
/// matched anything the app actually threw.
enum ProbeServiceError: Error {
    case transport(underlying: Error)
    case http(status: Int)
    case badURL
}

/// Accept-and-never-respond TCP listener on an ephemeral port. Makes a request
/// hang so `cancel()` deterministically wins the race — the test then reads a
/// REAL URLSession cancellation instead of asserting against a fixture we
/// invented. That substitution is the bug this suite exists to prevent.
private func withHangingListener(_ body: (UInt16) -> Void) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    _ = withUnsafePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    listen(fd, 8)
    var bound = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &bound) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
    }
    let port = UInt16(bigEndian: bound.sin_port)
    DispatchQueue.global().async {
        while true {
            let conn = accept(fd, nil, nil)
            if conn < 0 { return }
            // Held open, never written to.
        }
    }
    body(port)
    close(fd)
}

/// Fire a request at the hanging listener, cancel it, and return the error
/// URLSession actually produced.
private func realCancelledRequestError() -> Error? {
    var captured: Error?
    withHangingListener { port in
        let sem = DispatchSemaphore(value: 0)
        let url = URL(string: "http://127.0.0.1:\(port)/api/files/tree")!
        let task = URLSession.shared.dataTask(with: url) { _, _, err in
            captured = err
            sem.signal()
        }
        task.resume()
        Thread.sleep(forTimeInterval: 0.05)
        task.cancel()
        _ = sem.wait(timeout: .now() + 5)
    }
    return captured
}

runner.suite("AttachmentMentions") {
    runner.test("pulls an image mention out of the surrounding prose") {
        let segs = AttachmentMentions.split("@/Users/x/.marvin/attachments/AB-CD.png\n\nprepare a plan.")
        runner.expect(segs.count, equals: 2, "one image + one text segment")
        runner.expect(segs.first == .image(path: "/Users/x/.marvin/attachments/AB-CD.png"), "image first")
        if case .text(let body) = segs[1] {
            runner.expect(body.contains("prepare a plan."), "prose preserved")
        } else {
            runner.expect(false, "second segment is text")
        }
    }
    runner.test("keeps order across several mentions") {
        let segs = AttachmentMentions.split("before @/a/one.png middle @/b/two.jpg after")
        runner.expect(segs.count, equals: 5, "text/image/text/image/text")
        runner.expect(segs[1] == .image(path: "/a/one.png"), "first image")
        runner.expect(segs[3] == .image(path: "/b/two.jpg"), "second image")
    }
    runner.test("only treats a token-leading @ as a mention") {
        // `foo@/bar.png` is an email-ish string, not an attachment.
        runner.expect(!AttachmentMentions.containsImage("mail me at bob@/x.png"), "mid-token @ ignored")
        runner.expect(AttachmentMentions.containsImage("look @/x.png"), "space-preceded @ matched")
        runner.expect(AttachmentMentions.containsImage("@/x.png"), "start-of-string @ matched")
    }
    runner.test("ignores non-image and relative paths") {
        runner.expect(!AttachmentMentions.containsImage("@/src/main.swift"), "source file is not an image")
        runner.expect(!AttachmentMentions.containsImage("@relative/x.png"), "relative path is not a mention")
        runner.expect(!AttachmentMentions.containsImage("no mentions here"), "plain prose")
    }
    runner.test("is case-insensitive on the extension") {
        runner.expect(AttachmentMentions.containsImage("@/a/SHOT.PNG"), "uppercase extension")
    }
    runner.test("returns the whole string as one text segment when there is nothing to split") {
        let segs = AttachmentMentions.split("just words")
        runner.expect(segs.count, equals: 1, "single segment")
        runner.expect(segs.first == .text("just words"), "unchanged")
    }
}

runner.suite("ContextUsageReader.resolveWindow") {
    // 2026-08-30: the status-bar chip preferred the SDK-reported window and was
    // right; ContextDetailPopover consulted only the server figure and the
    // id-based guess, and rendered "441K / 200K · 100% · start a new session"
    // for a claude-opus-5 session whose every turn reported contextWindow
    // 1000000. 44% used, no errors — the panel was telling the user to discard
    // a healthy session. ADR-0087 landed on one surface and not the other.
    runner.test("the SDK's reported window wins over the server and the id guess") {
        runner.expect(
            ContextUsageReader.resolveWindow(reported: 1_000_000, server: 200_000, modelId: "claude-opus-5") == 1_000_000,
            "reported beats a disagreeing server figure")
    }

    runner.test("claude-opus-5 without a reported window falls to the 200K guess — the bug's shape") {
        // The id carries no [1m] marker, so the guess is 200K even though the
        // real window is 1M. This is WHY reported must win, not a bug in the guess.
        runner.expect(
            ContextUsageReader.resolveWindow(reported: nil, server: nil, modelId: "claude-opus-5") == 200_000,
            "id guess is 200K for an unmarked id")
        runner.expect(
            ContextUsageReader.resolveWindow(reported: nil, server: 1_000_000, modelId: "claude-opus-5") == 1_000_000,
            "server figure beats the id guess when nothing was reported")
    }

    runner.test("zero and negative windows never win — they fall through") {
        runner.expect(
            ContextUsageReader.resolveWindow(reported: 0, server: 1_000_000, modelId: "claude-opus-5") == 1_000_000,
            "a zero reported window is not a window")
        runner.expect(
            ContextUsageReader.resolveWindow(reported: nil, server: 0, modelId: "claude-opus-4-8[1m]") == 1_000_000,
            "a zero server figure falls through to the marked-id guess")
    }
}

runner.suite("BottomPanelMounting") {
    // The bug this pins (2026-08-30): the bottom panes area stays mounted
    // while the panel is SHUT, so an `onChange(of: activeTab, initial: true)`
    // fired once at launch with the panel closed, mounted nothing, and never
    // fired again — opening the panel does not change the active tab. The
    // Terminal tab opened onto an empty ZStack: no header, no shell, no
    // error. Clicking another tab and back fixed it, which is why it looked
    // intermittent across versions rather than like a bug.
    runner.test("opening the panel mounts the already-selected tab") {
        // Launch: panel closed, terminal remembered as the active tab.
        var mounted = BottomPanelMounting.mounted([], after: BottomPanelState(isOpen: false, activeTab: .terminal))
        runner.expect(mounted.isEmpty, "a closed panel mounts nothing")
        // The user opens it. `activeTab` has NOT changed.
        mounted = BottomPanelMounting.mounted(mounted, after: BottomPanelState(isOpen: true, activeTab: .terminal))
        runner.expect(mounted.contains(.terminal), "opening mounts the selected tab")
    }

    runner.test("switching tabs while open mounts the new one and keeps the old") {
        var mounted = BottomPanelMounting.mounted([], after: BottomPanelState(isOpen: true, activeTab: .terminal))
        mounted = BottomPanelMounting.mounted(mounted, after: BottomPanelState(isOpen: true, activeTab: .graph))
        runner.expect(mounted.contains(.terminal), "terminal stays mounted — scrollback survives a switch")
        runner.expect(mounted.contains(.graph), "graph mounts on activation")
    }

    runner.test("closing never unmounts, and mounts nothing new") {
        var mounted = BottomPanelMounting.mounted([], after: BottomPanelState(isOpen: true, activeTab: .terminal))
        mounted = BottomPanelMounting.mounted(mounted, after: BottomPanelState(isOpen: false, activeTab: .graph))
        runner.expect(mounted == [.terminal], "graph never became visible, so it never mounted")
    }

    runner.test("an unopened tab never mounts — the WKWebView it would cost") {
        let mounted = BottomPanelMounting.mounted([], after: BottomPanelState(isOpen: true, activeTab: .terminal))
        runner.expect(!mounted.contains(.graph), "graph stays unmounted until activated")
    }
}

runner.suite("AdvisorTierFloor") {
    runner.test("warns when the second opinion is weaker than the executor") {
        runner.expect(
            AdvisorTierFloor.warning(executorTier: "opus", advisorTier: "sonnet") != nil,
            "opus executor + sonnet advisor"
        )
        runner.expect(
            AdvisorTierFloor.warning(executorTier: "sonnet", advisorTier: "haiku") != nil,
            "sonnet executor + haiku advisor"
        )
        runner.expect(
            AdvisorTierFloor.warning(executorTier: "opus", advisorTier: "haiku") != nil,
            "opus executor + haiku advisor"
        )
        // The message must name both sides, or it isn't actionable.
        let msg = AdvisorTierFloor.warning(executorTier: "opus", advisorTier: "haiku") ?? ""
        runner.expect(msg.contains("haiku") && msg.contains("opus"), "names both tiers")
    }
    runner.test("stays quiet when the advisor is equal or stronger") {
        runner.expect(
            AdvisorTierFloor.warning(executorTier: "sonnet", advisorTier: "opus") == nil,
            "stronger advisor is the intended shape"
        )
        runner.expect(
            AdvisorTierFloor.warning(executorTier: "opus", advisorTier: "opus") == nil,
            "same tier"
        )
    }
    runner.test("stays quiet when either side is unset or unrankable") {
        // Unset advisor resolves to the latest Opus; unset executor to the
        // runtime default. Neither is a choice made in this dialog.
        runner.expect(AdvisorTierFloor.warning(executorTier: "opus", advisorTier: nil) == nil, "advisor unset")
        runner.expect(AdvisorTierFloor.warning(executorTier: nil, advisorTier: "haiku") == nil, "executor unset")
        // A third-party / OpenRouter model has no position on this scale;
        // guessing one would produce confident nonsense.
        runner.expect(AdvisorTierFloor.warning(executorTier: "opus", advisorTier: "other") == nil, "unrankable advisor")
        runner.expect(AdvisorTierFloor.warning(executorTier: "other", advisorTier: "haiku") == nil, "unrankable executor")
    }
    // OpenRouter's catalogue: `tierFor()` in models.ts derives the tier by
    // substring, so every non-Anthropic id lands in `other` and the tier
    // comparison can say nothing. Price is the only objective signal there —
    // and it is a proxy, so the margin is wide and the wording is honest
    // about what it measures.
    runner.test("falls back to price when the models have no comparable tier") {
        // openai/gpt-5 (executor) vs a cheap open model (advisor).
        let warn = AdvisorTierFloor.warning(
            executorTier: "other", advisorTier: "other",
            executorPrice: 0.00001, advisorPrice: 0.0000002
        )
        runner.expect(warn != nil, "50× cheaper advisor warns")
        runner.expect(warn?.contains("Price isn't capability") ?? false, "says what it measures")
    }
    runner.test("does not nag on a small price gap") {
        runner.expect(
            AdvisorTierFloor.warning(
                executorTier: "other", advisorTier: "other",
                executorPrice: 0.00001, advisorPrice: 0.000008
            ) == nil,
            "within the ratio floor — different pricing, not a weaker model"
        )
    }
    runner.test("price never overrides a tier comparison both sides can answer") {
        // A cheap Opus is still an Opus; tier is exact where it applies.
        runner.expect(
            AdvisorTierFloor.warning(
                executorTier: "sonnet", advisorTier: "opus",
                executorPrice: 0.00001, advisorPrice: 0.0000001
            ) == nil,
            "stronger tier wins over a lower price"
        )
    }
    runner.test("stays quiet when price is missing or zero on either side") {
        runner.expect(
            AdvisorTierFloor.warning(
                executorTier: "other", advisorTier: "other",
                executorPrice: 0.00001, advisorPrice: nil
            ) == nil,
            "no advisor price"
        )
        runner.expect(
            AdvisorTierFloor.warning(
                executorTier: "other", advisorTier: "other",
                executorPrice: 0, advisorPrice: 0
            ) == nil,
            "a free model divides by zero and proves nothing"
        )
    }
    runner.test("compares a tiered executor against an untiered advisor by price") {
        // The realistic OpenRouter mistake: Claude executor, cheap third-party
        // advisor. Neither the tier map nor the old code could see it.
        runner.expect(
            AdvisorTierFloor.warning(
                executorTier: "opus", advisorTier: "other",
                executorPrice: 0.000075, advisorPrice: 0.0000006
            ) != nil,
            "opus executor + cheap untiered advisor"
        )
    }
    runner.test("is case-insensitive on the tier strings") {
        runner.expect(
            AdvisorTierFloor.warning(executorTier: "OPUS", advisorTier: "Haiku") != nil,
            "tiers arrive from JSON; casing is not guaranteed"
        )
    }
}

runner.suite("FilesErrorText") {
    runner.test("shows the route's own sentence, not a code or an enum dump") {
        let body = #"{"error":"path-escapes-cwd","message":"This file is outside the project and cannot be shown: /Users/x/a.png"}"#
        runner.expect(
            FilesErrorText.describe(status: 400, body: body)
                == "This file is outside the project and cannot be shown: /Users/x/a.png",
            "message wins"
        )
    }
    runner.test("an older sidecar sends only a code: map it to a sentence") {
        let t = FilesErrorText.describe(status: 400, body: #"{"error":"path-escapes-cwd"}"#)
        runner.expect(t.contains("outside the project"), "code mapped: \(t)")
        runner.expect(!t.contains("path-escapes-cwd"), "no raw code")
    }
    runner.test("falls back to the status, never to 'error 0'") {
        runner.expect(FilesErrorText.describe(status: 502, body: nil).contains("502"), "status named")
        runner.expect(FilesErrorText.describe(status: 500, body: "<html>").contains("500"), "non-JSON body")
        runner.expect(
            FilesErrorText.describe(status: 400, body: #"{"error":"weird-new-code"}"#).contains("weird-new-code"),
            "unknown code still named"
        )
    }
}

runner.suite("BenignCancellation") {
    runner.test("matches the error a REAL cancelled URLSession request produces") {
        guard let real = realCancelledRequestError() else {
            runner.expect(false, "expected an error from the cancelled request")
            return
        }
        runner.expect(BenignCancellation.matches(real), "raw error from a real cancel")
        // The shape the user actually saw on 2026-08-30: the service wraps
        // that same error in its own enum before it reaches the view.
        runner.expect(
            BenignCancellation.matches(ProbeServiceError.transport(underlying: real)),
            "service enum wrapping a real cancel"
        )
    }
    runner.test("recognises every shape a cancelled request arrives in") {
        runner.expect(BenignCancellation.matches(CancellationError()), "Swift CancellationError")
        runner.expect(BenignCancellation.matches(URLError(.cancelled)), "URLError.cancelled")
        runner.expect(
            BenignCancellation.matches(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)),
            "raw NSURLErrorDomain -999"
        )
        runner.expect(
            BenignCancellation.matches(ProbeServiceError.transport(underlying: URLError(.cancelled))),
            "service enum wrapping URLError.cancelled"
        )
        runner.expect(
            BenignCancellation.matches(
                ProbeServiceError.transport(
                    underlying: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
                )
            ),
            "service enum wrapping raw -999"
        )
        // Foundation's own nesting still works.
        let wrapped = NSError(
            domain: "MarvinTransport", code: 1,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)]
        )
        runner.expect(BenignCancellation.matches(wrapped), "wrapped underlying -999")
    }
    runner.test("does NOT swallow real failures") {
        runner.expect(!BenignCancellation.matches(URLError(.timedOut)), "timeout is real")
        runner.expect(!BenignCancellation.matches(URLError(.cannotConnectToHost)), "connect failure is real")
        runner.expect(
            !BenignCancellation.matches(NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)),
            "bad response is real"
        )
        // A real failure wrapped in the service enum must stay visible —
        // reflection must not turn the unwrap into a blanket "swallow it".
        runner.expect(
            !BenignCancellation.matches(ProbeServiceError.transport(underlying: URLError(.timedOut))),
            "service enum wrapping timeout is real"
        )
        runner.expect(
            !BenignCancellation.matches(
                ProbeServiceError.transport(underlying: URLError(.cannotConnectToHost))
            ),
            "service enum wrapping connect failure is real"
        )
        runner.expect(!BenignCancellation.matches(ProbeServiceError.http(status: 500)), "http 500 is real")
        runner.expect(!BenignCancellation.matches(ProbeServiceError.badURL), "payload-free case is real")
    }
}

runner.suite("UpdateCheck") {
    runner.test("compares versions numerically, not as strings") {
        // The bug a string compare would cause: "0.1.9" > "0.1.10" lexically,
        // so an update prompt would never fire past x.y.9.
        runner.expect(UpdateCheck.decide(current: "0.1.9", latest: "0.1.10").updateAvailable, "0.1.9 → 0.1.10")
        runner.expect(UpdateCheck.decide(current: "0.1.71", latest: "0.2.0").updateAvailable, "minor bump")
        runner.expect(UpdateCheck.decide(current: "0.9.0", latest: "1.0.0").updateAvailable, "major bump")
        runner.expect(!UpdateCheck.decide(current: "0.1.71", latest: "0.1.71").updateAvailable, "same version")
        runner.expect(!UpdateCheck.decide(current: "0.1.71", latest: "0.1.70").updateAvailable, "never downgrade")
    }
    runner.test("ignores the build suffix the running app carries") {
        // Info.plist holds e.g. "0.1.71+a43b044"; releases are tagged v0.1.71.
        runner.expect(!UpdateCheck.decide(current: "0.1.71+a43b044", latest: "v0.1.71").updateAvailable, "same despite +sha")
        runner.expect(UpdateCheck.decide(current: "0.1.70+abc", latest: "v0.1.71").updateAvailable, "older despite +sha")
    }
    runner.test("a dev build ahead of the newest release is never told to downgrade") {
        runner.expect(!UpdateCheck.decide(current: "0.1.72", latest: "v0.1.71").updateAvailable, "ahead of release")
    }
    runner.test("refuses to decide on an unparseable version") {
        runner.expect(!UpdateCheck.decide(current: "unknown", latest: "v0.1.71").updateAvailable, "bad current")
        runner.expect(!UpdateCheck.decide(current: "0.1.70", latest: "nightly").updateAvailable, "bad latest")
    }
    runner.test("scheduling: never-checked is due, just-checked is not") {
        let now = Date()
        runner.expect(UpdateCheck.isDue(last: nil, now: now), "never checked")
        runner.expect(!UpdateCheck.isDue(last: now.addingTimeInterval(-60), now: now), "checked a minute ago")
        runner.expect(UpdateCheck.isDue(last: now.addingTimeInterval(-25 * 3600), now: now), "checked 25h ago")
    }
    runner.test("skipping a version is per-version, not permanent") {
        let d = UpdateCheck.decide(current: "0.1.70", latest: "v0.1.71")
        runner.expect(!UpdateCheck.shouldPrompt(decision: d, skipped: "0.1.71"), "skipped this one")
        runner.expect(UpdateCheck.shouldPrompt(decision: d, skipped: "0.1.70"), "older skip does not silence")
        runner.expect(UpdateCheck.shouldPrompt(decision: d, skipped: nil), "no skip")
        let same = UpdateCheck.decide(current: "0.1.71", latest: "v0.1.71")
        runner.expect(!UpdateCheck.shouldPrompt(decision: same, skipped: nil), "no update, no prompt")
    }
}

runner.suite("ContextUsage · reported window") {
    func ev(_ j: String) -> Data { Data(j.utf8) }
    runner.test("reads the SDK's own contextWindow from a result event") {
        // The real shape, from a live transcript 2026-08-30.
        let d = ev(#"{"type":"result","modelUsage":{"claude-sonnet-5":{"contextWindow":200000,"maxOutputTokens":32000}}}"#)
        runner.expect(ContextUsageReader.reportedContextWindow(cliEventData: d), equals: 200_000, "200K reported")
    }
    runner.test("takes the largest window when a turn used several models") {
        // Executor + advisor on different models: the bar is about the main
        // conversation's headroom, so the larger window is the right one.
        let d = ev(#"{"type":"result","modelUsage":{"claude-haiku-4-5":{"contextWindow":200000},"claude-opus-5":{"contextWindow":1000000}}}"#)
        runner.expect(ContextUsageReader.reportedContextWindow(cliEventData: d), equals: 1_000_000, "largest wins")
    }
    runner.test("returns nil when there is nothing usable, so the estimate stands") {
        runner.expect(ContextUsageReader.reportedContextWindow(cliEventData: ev(#"{"type":"assistant"}"#)) == nil, "not a result")
        runner.expect(ContextUsageReader.reportedContextWindow(cliEventData: ev(#"{"type":"result"}"#)) == nil, "no modelUsage")
        runner.expect(ContextUsageReader.reportedContextWindow(cliEventData: ev(#"{"type":"result","modelUsage":{"m":{"contextWindow":0}}}"#)) == nil, "zero is not a window")
    }
    runner.test("the id-based estimate still covers the 1M marker") {
        runner.expect(ContextUsageReader.contextWindow(forModelId: "claude-opus-5[1m]"), equals: 1_000_000, "[1m]")
        runner.expect(ContextUsageReader.contextWindow(forModelId: "claude-sonnet-5"), equals: 200_000, "standard")
    }
}

runner.suite("DragResize") {
    runner.test("dragging UP grows a bottom-anchored pane, dragging DOWN shrinks it") {
        // The bug: the plan grip used `start + translation`, so dragging down
        // grew the pane upward and the handle never tracked the pointer.
        runner.expect(DragResize.height(start: 200, translation: -50, min: 64, max: 520), equals: 250, "up grows")
        runner.expect(DragResize.height(start: 200, translation: 50, min: 64, max: 520), equals: 150, "down shrinks")
        runner.expect(DragResize.height(start: 200, translation: 0, min: 64, max: 520), equals: 200, "no drag, no change")
    }
    runner.test("clamps at both ends without drifting past them") {
        runner.expect(DragResize.height(start: 100, translation: 500, min: 64, max: 520), equals: 64, "clamped to min")
        runner.expect(DragResize.height(start: 100, translation: -900, min: 64, max: 520), equals: 520, "clamped to max")
        // Anchoring on the START height is what keeps a clamped drag reversible:
        // travel far past the min, come back, and the pane follows again.
        runner.expect(DragResize.height(start: 100, translation: -10, min: 64, max: 520), equals: 110, "reversible after clamp")
    }
    runner.test("both of MARVIN's grips use the same bounds they always did") {
        runner.expect(DragResize.height(start: 300, translation: -1000, min: 64, max: 520), equals: 520, "plan max")
        runner.expect(DragResize.height(start: 300, translation: -1000, min: 60, max: 600), equals: 600, "composer max")
    }
}

runner.suite("lsp-framing") {
    func data(_ s: String) -> Data { Data(s.utf8) }
    // Total accessor: a decoder miss must report as a failed expectation,
    // not trap the whole suite on an out-of-range subscript.
    func body(_ msgs: [Data], _ i: Int) -> String {
        i < msgs.count ? String(decoding: msgs[i], as: UTF8.self) : "<missing message \(i) of \(msgs.count)>"
    }

    runner.test("encodes Content-Length in BYTES, not characters") {
        // An em-dash is 3 bytes and 1 Character. Framing by Character
        // count truncates the JSON and desynchronises the stream.
        let body = data(#"{"m":"a — b"}"#)
        runner.expect(body.count, equals: 15, "the body really is longer in bytes than characters")
        var expected = Data("Content-Length: 15\r\n\r\n".utf8)
        expected.append(body)
        runner.expect(LSPMessageFraming.encode(body) == expected, equals: true,
                      "framed bytes match header+body exactly")
    }

    runner.test("decodes one whole message") {
        var d = LSPMessageFraming.Decoder()
        let out = d.feed(LSPMessageFraming.encode(data(#"{"id":1}"#)))
        runner.expect(out.count, equals: 1, "one message")
        runner.expect(body(out, 0), equals: #"{"id":1}"#, "body intact")
        runner.expect(d.pending, equals: 0, "buffer drained")
    }

    runner.test("two messages in ONE read both come out") {
        var d = LSPMessageFraming.Decoder()
        var buf = LSPMessageFraming.encode(data(#"{"id":1}"#))
        buf.append(LSPMessageFraming.encode(data(#"{"id":2}"#)))
        let out = d.feed(buf)
        runner.expect(out.count, equals: 2, "both messages")
        runner.expect(body(out, 1), equals: #"{"id":2}"#, "second body")
    }

    runner.test("a message SPLIT across reads is held, then yielded") {
        var d = LSPMessageFraming.Decoder()
        let framed = LSPMessageFraming.encode(data(#"{"id":7,"x":"yy"}"#))
        // Split mid-header, the case a naive parser gets wrong.
        let first = d.feed(framed.prefix(9))
        runner.expect(first.isEmpty, equals: true, "nothing yet on a partial header")
        let second = d.feed(framed.dropFirst(9))
        runner.expect(second.count, equals: 1, "completes on the second read")
        runner.expect(body(second, 0), equals: #"{"id":7,"x":"yy"}"#, "body intact")
    }

    runner.test("body split byte-by-byte still reassembles") {
        var d = LSPMessageFraming.Decoder()
        let framed = LSPMessageFraming.encode(data(#"{"id":9}"#))
        var got: [Data] = []
        for byte in framed { got += d.feed(Data([byte])) }
        runner.expect(got.count, equals: 1, "exactly one message")
        runner.expect(body(got, 0), equals: #"{"id":9}"#, "body intact")
    }

    runner.test("header keys are case-insensitive and extra headers survive") {
        var d = LSPMessageFraming.Decoder()
        let body = data(#"{"ok":true}"#)
        var buf = Data("Content-Type: application/vscode-jsonrpc\r\ncontent-length: \(body.count)\r\n\r\n".utf8)
        buf.append(body)
        let out = d.feed(buf)
        runner.expect(out.count, equals: 1, "lowercase content-length accepted")
    }

    runner.test("an unreadable header is skipped, not spun on forever") {
        // A desynchronised stream must not wedge the decoder. Feeding
        // garbage then a real message must still surface the real one.
        var d = LSPMessageFraming.Decoder()
        var buf = Data("Nonsense: 1\r\n\r\n".utf8)
        buf.append(LSPMessageFraming.encode(data(#"{"id":3}"#)))
        let out = d.feed(buf)
        runner.expect(out.count, equals: 1, "recovers to the next valid message")
        runner.expect(body(out, 0), equals: #"{"id":3}"#, "correct body")
    }

    runner.test("LSP zero-based positions become one-based display positions") {
        runner.expect(LSPPosition.toDisplayLine(0), equals: 1, "line 0 is line 1")
        runner.expect(LSPPosition.toDisplayColumn(0), equals: 1, "col 0 is col 1")
        runner.expect(LSPPosition.fromDisplayLine(1), equals: 0, "round trip")
        runner.expect(LSPPosition.fromDisplayLine(0), equals: 0, "never negative")
    }

    runner.test("unknown severity is treated as an error, not ignored") {
        runner.expect(LSPSeverity.name(1), equals: "error", "1 = error")
        runner.expect(LSPSeverity.name(2), equals: "warning", "2 = warning")
        runner.expect(LSPSeverity.name(3), equals: "info", "3 = info")
        runner.expect(LSPSeverity.name(4), equals: "hint", "4 = hint")
        runner.expect(LSPSeverity.name(nil), equals: "error", "absent = error")
        runner.expect(LSPSeverity.name(99), equals: "error", "unknown = error")
    }
}


runner.suite("editor-text-ops") {
    let doc = "alpha\nbravo\ncharlie\n"
    func at(_ line: Int, in text: String) -> NSRange {
        let lines = text.components(separatedBy: "\n")
        var loc = 0
        for i in 0..<line { loc += lines[i].count + 1 }
        return NSRange(location: loc, length: 0)
    }

    runner.test("a selection ending ON a newline does not drag in the next line") {
        // Whole-line selection: "alpha\n". The user means ONE line.
        let span = EditorTextOps.lineSpan(in: doc, for: NSRange(location: 0, length: 6))
        runner.expect(span.length, equals: 5, "span covers only 'alpha'")
        runner.expect((doc as NSString).substring(with: span), equals: "alpha", "text is alpha")
    }

    runner.test("move line down swaps with the next line and the selection follows") {
        let e = EditorTextOps.moveLine(doc, at(0, in: doc), .down)
        runner.expect(e?.text, equals: "bravo\nalpha\ncharlie\n", "alpha moved below bravo")
        // Selection must land ON alpha, or a second press moves something else.
        let sel = e!.selection
        runner.expect((e!.text as NSString).substring(with: sel), equals: "alpha", "selection followed the text")
    }

    runner.test("move line up is the exact inverse") {
        let down = EditorTextOps.moveLine(doc, at(0, in: doc), .down)!
        let back = EditorTextOps.moveLine(down.text, down.selection, .up)!
        runner.expect(back.text, equals: doc, "round trip restores the document")
    }

    runner.test("move up at the first line and down at the last are no-ops") {
        runner.expect(EditorTextOps.moveLine(doc, at(0, in: doc), .up) == nil, equals: true, "no line above the first")
        let last = NSRange(location: 12, length: 0)   // inside "charlie"
        runner.expect(EditorTextOps.moveLine(doc, last, .down) == nil, equals: true, "no line below the last")
    }

    runner.test("a file with NO trailing newline still moves its last line") {
        let d = "one\ntwo"
        let e = EditorTextOps.moveLine(d, at(0, in: d), .down)
        runner.expect(e?.text, equals: "two\none", "swapped without inventing a newline")
    }

    runner.test("copy line down inserts a copy and selects the COPY") {
        let e = EditorTextOps.copyLine(doc, at(0, in: doc), .down)
        runner.expect(e.text, equals: "alpha\nalpha\nbravo\ncharlie\n", "duplicated")
        runner.expect((e.text as NSString).substring(with: e.selection), equals: "alpha", "selection on the copy")
        runner.expect(e.selection.location, equals: 6, "the SECOND alpha, not the first")
    }

    runner.test("duplicate with an empty selection duplicates the line") {
        let e = EditorTextOps.duplicate(doc, at(1, in: doc))
        runner.expect(e.text, equals: "alpha\nbravo\nbravo\ncharlie\n", "line duplicated")
    }

    runner.test("duplicate with a real selection duplicates exactly that") {
        let e = EditorTextOps.duplicate("abcdef", NSRange(location: 1, length: 3))
        runner.expect(e.text, equals: "abcdbcdef", "bcd duplicated in place")
        runner.expect((e.text as NSString).substring(with: e.selection), equals: "bcd", "selection on the copy")
    }

    runner.test("toggle comment inserts at the COMMON indent, not column 0") {
        let code = "    if (x) {\n        go()\n    }\n"
        let e = EditorTextOps.toggleLineComment(code, NSRange(location: 0, length: (code as NSString).length), token: "//")
        runner.expect(e.text.contains("    // if (x) {"), equals: true, "outer line keeps its indent")
        runner.expect(e.text.contains("    //     go()"), equals: true, "inner line keeps its RELATIVE indent")
    }

    runner.test("a MIXED block comments fully rather than toggling per line") {
        let code = "// a\nb\n"
        let e = EditorTextOps.toggleLineComment(code, NSRange(location: 0, length: (code as NSString).length), token: "//")
        // The trailing newline survives: lineSpan deliberately excludes it,
        // so commenting a block never eats the document's final newline.
        runner.expect(e.text, equals: "// // a\n// b\n", "not all commented, so comment everything")
    }

    runner.test("a fully commented block uncomments, and round-trips") {
        let code = "let a = 1\nlet b = 2"
        let full = NSRange(location: 0, length: (code as NSString).length)
        let on = EditorTextOps.toggleLineComment(code, full, token: "//")
        runner.expect(on.text, equals: "// let a = 1\n// let b = 2", "commented with one space")
        let off = EditorTextOps.toggleLineComment(on.text, on.selection, token: "//")
        runner.expect(off.text, equals: code, "uncommenting restores the original exactly")
    }

    runner.test("blank lines inside a block are left alone") {
        let code = "a\n\nb"
        let e = EditorTextOps.toggleLineComment(code, NSRange(location: 0, length: 3), token: "#")
        runner.expect(e.text.components(separatedBy: "\n")[1], equals: "", "blank line untouched")
    }

    runner.test("comment tokens are per language, and unknown means no-op") {
        runner.expect(EditorTextOps.lineCommentToken(forExtension: "swift"), equals: "//", "swift")
        runner.expect(EditorTextOps.lineCommentToken(forExtension: "py"), equals: "#", "python")
        runner.expect(EditorTextOps.lineCommentToken(forExtension: "sql"), equals: "--", "sql")
        runner.expect(EditorTextOps.lineCommentToken(forExtension: "TS"), equals: "//", "case-insensitive")
        runner.expect(EditorTextOps.lineCommentToken(forExtension: "png") == nil, equals: true,
                      "unknown language inserts nothing rather than guessing")
    }
}


// MARK: - Block comments, brackets, selection expansion (2026-08-31 parity tranche)

runner.suite("editor-block-ops") {
    func r(_ l: Int, _ n: Int) -> NSRange { NSRange(location: l, length: n) }

    runner.test("block comment wraps the selection, and toggles back off") {
        let code = "let a = 1"
        let on = EditorTextOps.toggleBlockComment(code, r(4, 5), open: "/*", close: "*/")
        runner.expect(on.text, equals: "let /*a = 1*/", "wrapped in place")
        let off = EditorTextOps.toggleBlockComment(on.text, on.selection, open: "/*", close: "*/")
        runner.expect(off.text, equals: code, "unwrapping restores the original exactly")
    }

    runner.test("a loose selection around an existing block still un-comments") {
        // The user rarely selects flush to the delimiters; trimming is what
        // makes the second press do what they meant.
        let code = "  /*x*/  "
        let off = EditorTextOps.toggleBlockComment(code, r(0, 9), open: "/*", close: "*/")
        runner.expect(off.text, equals: "x", "trimmed match unwraps")
    }

    runner.test("an empty selection block-comments the whole line") {
        let e = EditorTextOps.toggleBlockComment("a\nbb\nc", r(2, 0), open: "/*", close: "*/")
        runner.expect(e.text, equals: "a\n/*bb*/\nc", "line span used when nothing is selected")
    }

    runner.test("block tokens are per language, and Python has none") {
        runner.expect(EditorTextOps.blockCommentTokens(forExtension: "swift")?.open, equals: "/*", "swift")
        runner.expect(EditorTextOps.blockCommentTokens(forExtension: "html")?.close, equals: "-->", "html")
        runner.expect(EditorTextOps.blockCommentTokens(forExtension: "lua")?.open, equals: "--[[", "lua")
        runner.expect(EditorTextOps.blockCommentTokens(forExtension: "py") == nil, equals: true,
                      "python: a triple-quote is a string literal, not a comment")
        runner.expect(EditorTextOps.blockCommentTokens(forExtension: "png") == nil, equals: true,
                      "unknown language inserts nothing rather than guessing")
    }

    runner.test("matching bracket respects nesting in both directions") {
        let code = "f(g(x), y)"
        runner.expect(EditorTextOps.matchingBracket(in: code, at: 1), equals: 9,
                      "the outer open reaches the LAST close, not the first")
        runner.expect(EditorTextOps.matchingBracket(in: code, at: 3), equals: 5, "inner pair")
        runner.expect(EditorTextOps.matchingBracket(in: code, at: 9), equals: 1, "backwards from the close")
        runner.expect(EditorTextOps.matchingBracket(in: code, at: 0) == nil, equals: true,
                      "not a bracket at all")
        runner.expect(EditorTextOps.matchingBracket(in: "f(x", at: 1) == nil, equals: true, "unbalanced")
    }

    runner.test("expand selection grows word → brackets → line → document") {
        let code = "let a = f(bcd, e)\nnext"
        // caret inside `bcd`
        let word = EditorTextOps.expandSelection(code, r(11, 0))
        runner.expect(word, equals: r(10, 3), "first press takes the word under the caret")
        let brackets = EditorTextOps.expandSelection(code, word!)
        runner.expect(brackets, equals: r(10, 6), "then the inside of the enclosing parens")
        let line = EditorTextOps.expandSelection(code, brackets!)
        runner.expect(line, equals: r(0, 17), "then the whole line")
        let all = EditorTextOps.expandSelection(code, line!)
        runner.expect(all, equals: r(0, 22), "then the document")
        runner.expect(EditorTextOps.expandSelection(code, all!) == nil, equals: true,
                      "and then it stops rather than reporting a no-op expansion")
    }

    runner.test("expand skips brackets that do not enclose the selection") {
        let code = "a(b) c"
        let e = EditorTextOps.expandSelection(code, r(5, 1))   // the `c`, outside the parens
        runner.expect(e, equals: r(0, 6), "goes straight to the line, not into a() ")
    }

    runner.test("expand on an empty document reports nothing") {
        runner.expect(EditorTextOps.expandSelection("", r(0, 0)) == nil, equals: true, "no crash, no span")
    }
}


runner.suite("run-active-file") {
    runner.test("known interpreters, and unknown means no command") {
        runner.expect(RunFileCommand.command(forPath: "/a/b.py"), equals: "python3 '/a/b.py'", "python")
        runner.expect(RunFileCommand.command(forPath: "/a/b.go"), equals: "go run '/a/b.go'", "go")
        runner.expect(RunFileCommand.command(forPath: "/a/B.JS"), equals: "node '/a/B.JS'", "case-insensitive")
        runner.expect(RunFileCommand.command(forPath: "/a/b.png") == nil, equals: true,
                      "no guess for a language with no single-file run")
        runner.expect(RunFileCommand.command(forPath: "/a/README") == nil, equals: true, "no extension")
    }

    runner.test("paths with spaces and quotes stay one argument") {
        runner.expect(RunFileCommand.command(forPath: "/a b/c.py"), equals: "python3 '/a b/c.py'",
                      "a space must not split the argument")
        runner.expect(RunFileCommand.shellQuoted("/a'b"), equals: "'/a'\\''b'",
                      "an embedded quote is escaped, not left to terminate the string")
    }
}


runner.suite("message-plain-text") {
    typealias K = MessagePlainText.BlockKind

    runner.test("prose and tool calls join; empties and noise drop out") {
        let out = MessagePlainText.joined([
            .text("  Hello there.  "),
            .toolCall(name: "Bash", input: "ls -la"),
            .text("   "),
            .unknown,
            .text("Done."),
        ])
        runner.expect(out, equals: "Hello there.\n\n$ Bash ls -la\n\nDone.",
                      "trimmed, joined by blank lines, blanks and unknowns skipped")
    }

    runner.test("a tool call with no input still names the tool") {
        runner.expect(MessagePlainText.text(forBlockKind: K.toolCall(name: "Read", input: nil)),
                      equals: "$ Read", "the command is still worth copying")
        runner.expect(MessagePlainText.text(forBlockKind: K.toolCall(name: "Read", input: "   ")),
                      equals: "$ Read", "whitespace-only input is no input")
    }

    runner.test("redacted thinking copies nothing") {
        runner.expect(MessagePlainText.text(forBlockKind: K.thinking("abc", redacted: true)) == nil,
                      equals: true, "encrypted by design — a placeholder would be copying our own UI")
        runner.expect(MessagePlainText.text(forBlockKind: K.thinking(" abc ", redacted: false)),
                      equals: "abc", "ordinary thinking copies as prose")
    }

    runner.test("a message with nothing readable yields an empty string") {
        runner.expect(MessagePlainText.joined([.unknown, .text("  ")]), equals: "",
                      "so the Copy command can disable itself rather than copying nothing")
    }
}


runner.suite("workspace-relative-path") {
    runner.test("ordinary paths, and a root with a trailing slash") {
        runner.expect(WorkspaceRelativePath.of("/a/b/src/x.ts", in: "/a/b"), equals: "src/x.ts", "plain")
        runner.expect(WorkspaceRelativePath.of("/a/b/src/x.ts", in: "/a/b/"), equals: "src/x.ts",
                      "a trailing slash on the root changes nothing")
        runner.expect(WorkspaceRelativePath.of("/a/b", in: "/a/b"), equals: "", "the root itself")
    }

    runner.test("a sibling that merely shares a name prefix is not inside") {
        runner.expect(WorkspaceRelativePath.of("/a/bc/d.ts", in: "/a/b") == nil, equals: true,
                      "without the separator check this would return 'c/d.ts'")
        runner.expect(WorkspaceRelativePath.of("/other/x.ts", in: "/a/b") == nil, equals: true, "elsewhere")
        runner.expect(WorkspaceRelativePath.of("/a/b/x.ts", in: "") == nil, equals: true, "no root")
    }
}


runner.suite("sidebar-collapse") {
    func next(_ w: CGFloat, _ c: Bool) -> Bool {
        SidebarCollapse.next(paneWidth: w, collapsed: c)
    }

    runner.test("collapses when the content is narrow, expands when it is wide") {
        runner.expect(next(100, false), equals: true, "55pt of content collapses")
        runner.expect(next(400, true), equals: false, "355pt of content expands")
        runner.expect(next(400, false), equals: false, "wide and open stays open")
    }

    runner.test("the deadband holds a decision that a single threshold would flip") {
        // Content between 110 and 150. Whichever way the pane is, it STAYS —
        // this is the band a one-threshold latch oscillated across, and each
        // oscillation was a SwiftUI update, a split-view re-form, and a
        // constraint invalidation.
        for width in [CGFloat(160), 175, 194] {
            runner.expect(next(width, true), equals: true, "\(width): collapsed stays collapsed")
            runner.expect(next(width, false), equals: false, "\(width): open stays open")
        }
    }

    runner.test("expanding needs more room than collapsing gave up") {
        // The load-bearing property: the width a COLLAPSE produces must not
        // by itself satisfy the expand test. Otherwise the loop returns.
        runner.expect(SidebarCollapse.expandAbove > SidebarCollapse.collapseBelow,
                      equals: true, "there is a deadband at all")
        let justCollapsed = SidebarCollapse.railWidth + SidebarCollapse.collapseBelow - 1
        runner.expect(next(justCollapsed, true), equals: true,
                      "the width collapsing produces does not re-expand")
    }

    runner.test("an unmeasured layout gets no vote") {
        runner.expect(next(0, false), equals: false, "zero width changes nothing")
        runner.expect(next(-1, true), equals: true, "nor does a negative one")
    }
}


runner.suite("constraint-pass-budget") {
    // ADR-0062 addendum 5 — the breaker's policy, pinned. AppKit raises once a
    // window has had more passes than views; the allowance must always sit
    // strictly under that, and never below a usable floor.
    runner.test("allowance is a margin under the view count") {
        runner.expect(ConstraintPassBudget.allowance(viewsInWindow: 401), equals: 401 - ConstraintPassBudget.margin,
                      "the 2026-08-18 window (401 views)")
        runner.expect(ConstraintPassBudget.allowance(viewsInWindow: 78), equals: 78 - ConstraintPassBudget.margin,
                      "the 2026-09-01 window (78 views)")
        runner.expect(ConstraintPassBudget.allowance(viewsInWindow: 401) < 401, "strictly under AppKit's limit")
    }
    runner.test("tiny windows keep the floor") {
        runner.expect(ConstraintPassBudget.allowance(viewsInWindow: 5), equals: ConstraintPassBudget.floor, "floor wins")
        runner.expect(ConstraintPassBudget.allowance(viewsInWindow: 0), equals: ConstraintPassBudget.floor, "even for zero")
    }
    runner.test("defers exactly past the allowance, never before") {
        let a = ConstraintPassBudget.allowance(viewsInWindow: 401)
        runner.expect(!ConstraintPassBudget.shouldDefer(transitionsInPass: a, viewsInWindow: 401), "at the allowance: forward")
        runner.expect(ConstraintPassBudget.shouldDefer(transitionsInPass: a + 1, viewsInWindow: 401), "one past: defer")
        runner.expect(!ConstraintPassBudget.shouldDefer(transitionsInPass: 1, viewsInWindow: 401), "a healthy pass is untouched")
    }
}

runner.suite("chat-tabs-migration") {
    // ADR-0107 — the chat strip moves off the key it shared with the editor.
    runner.test("the new key wins and nothing is written") {
        let r = ChatTabsMigration.resolve(newValue: ["a", "b"], legacyStringArray: ["z"])
        runner.expect(r.tabs, equals: ["a", "b"], "new key used")
        runner.expect(!r.writeNewKey && !r.removeLegacyKey, "no writes")
    }
    runner.test("a legacy chat list migrates once and frees the key") {
        let r = ChatTabsMigration.resolve(newValue: nil, legacyStringArray: ["a", "a", "b", ""])
        runner.expect(r.tabs, equals: ["a", "b"], "deduped, blanks dropped")
        runner.expect(r.writeNewKey && r.removeLegacyKey, "migrated and legacy removed")
    }
    runner.test("the editor's Data under the legacy key is never touched") {
        // The caller passes nil when stringArray(forKey:) finds Data there.
        let r = ChatTabsMigration.resolve(newValue: nil, legacyStringArray: nil)
        runner.expect(r.tabs.isEmpty && !r.writeNewKey && !r.removeLegacyKey, "nothing to do, nothing written")
    }
    runner.test("closing a tab selects its right neighbour, else the new last") {
        runner.expect(ChatTabsMigration.neighbour(after: "b", in: ["a", "b", "c"]), equals: "c", "right neighbour")
        runner.expect(ChatTabsMigration.neighbour(after: "c", in: ["a", "b", "c"]), equals: "b", "last falls back left")
        runner.expect(ChatTabsMigration.neighbour(after: "a", in: ["a"]), equals: nil, "nothing left")
        runner.expect(ChatTabsMigration.neighbour(after: "x", in: ["a", "b"]), equals: "b", "unknown id → last")
    }
}

runner.suite("session-feed-decode") {
    func d(_ name: String, _ json: String) -> SessionFeedEvent? {
        SessionFeedEvent.decode(name: name, data: Data(json.utf8))
    }
    runner.test("turn.registered with and without kind") {
        let a = d("turn.registered", #"{"marvinSessionId":"s","projectId":"p","turnId":"t","startedAt":1000,"kind":"machine"}"#)
        runner.expect(a == .registered(sessionId: "s", turnId: "t", kind: "machine", startedAt: 1000), "with kind")
        let b = d("turn.registered", #"{"marvinSessionId":"s","projectId":"p","turnId":"t","startedAt":1000}"#)
        runner.expect(b == .registered(sessionId: "s", turnId: "t", kind: nil, startedAt: 1000), "without kind")
    }
    runner.test("turn.ended maps outcomes, cancelled, and a missing cost") {
        runner.expect(d("turn.ended", #"{"marvinSessionId":"s","projectId":"p","turnId":"t","outcome":"completed","costUsd":0.5}"#)
                      == .ended(sessionId: "s", turnId: "t", outcome: .completed, costUsd: 0.5), "completed with cost")
        runner.expect(d("turn.ended", #"{"marvinSessionId":"s","projectId":"p","turnId":"t","outcome":"error"}"#)
                      == .ended(sessionId: "s", turnId: "t", outcome: .error, costUsd: nil), "error, no cost")
        runner.expect(d("turn.ended", #"{"marvinSessionId":"s","projectId":"p","turnId":"t","outcome":"error","cancelled":true}"#)
                      == .ended(sessionId: "s", turnId: "t", outcome: .cancelled, costUsd: nil), "cancelled flag wins")
    }
    runner.test("confirm events and session.tree") {
        runner.expect(d("confirm.pending", #"{"marvinSessionId":"s","projectId":"p","turnId":"t","toolUseId":"u","toolName":"Bash"}"#)
                      == .confirmPending(sessionId: "s", turnId: "t", toolUseId: "u", toolName: "Bash"), "pending")
        runner.expect(d("confirm.resolved", #"{"marvinSessionId":"s","projectId":"p","turnId":"t","toolUseId":"u","decision":"allow"}"#)
                      == .confirmResolved(sessionId: "s", turnId: "t", toolUseId: "u", decision: "allow"), "resolved")
        let tree = d("session.tree", #"{"marvinSessionId":"s","projectId":"p","tree":{"mode":"worktree","slug":"x","path":"/w","branch":"marvin/tab/x","base":"abc"}}"#)
        runner.expect(tree == .tree(sessionId: "s", tree: SessionTreeWire(mode: .worktree, slug: "x", path: "/w", branch: "marvin/tab/x", base: "abc")), "tree")
    }
    runner.test("session.activity decodes the three states, tool name only for tool") {
        runner.expect(d("session.activity", #"{"marvinSessionId":"s","projectId":"p","turnId":"t","state":"tool","tool":"Bash"}"#)
                      == .activity(sessionId: "s", turnId: "t", state: .tool, tool: "Bash"), "tool with name")
        runner.expect(d("session.activity", #"{"marvinSessionId":"s","projectId":"p","turnId":"t","state":"writing"}"#)
                      == .activity(sessionId: "s", turnId: "t", state: .writing, tool: nil), "writing")
        runner.expect(d("session.activity", #"{"marvinSessionId":"s","projectId":"p","turnId":"t","state":"dancing"}"#) == nil, "unknown state → nil")
    }
    runner.test("an attach with no tab events changes no ledger entry") {
        var ledger = SessionLedger()
        ledger.apply(.attached, now: Date())
        runner.expect(ledger.entries.isEmpty, "attach invents no session")
    }
    runner.test("unknown names, heartbeats and malformed data are nil, never a throw") {
        runner.expect(d("announce.attached", #"{"projectId":"p"}"#) == .attached, "attached is the connect signal, not an ignored frame")
        runner.expect(d("turn.registered", "{not json") == nil, "malformed → nil")
        runner.expect(d("something.else", "{}") == nil, "unknown → nil")
    }
    runner.test("a watch snapshot decodes with every optional field absent") {
        let rows = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"s","state":"idle"}]}"#.utf8))
        runner.expect(rows?.count, equals: 1, "one row")
        runner.expect(rows?.first?.turn == nil && rows?.first?.tree == nil, "optionals nil")
    }
}

runner.suite("session-ledger") {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    runner.test("registered creates an unknown session live, and clears history flags") {
        var l = SessionLedger()
        l.ensure("s", draft: true)
        l.markInterrupted("s", true)
        l.apply(.registered(sessionId: "s", turnId: "t1", kind: "human", startedAt: 1_000_000_000), now: t0)
        let e = l["s"]!
        runner.expect(e.isLive && e.liveTurnId == "t1" && !e.interrupted && !e.isDraft, "live, not interrupted, not draft")
    }
    runner.test("ended clears live and every pending confirm, records outcome and cost") {
        var l = SessionLedger()
        l.apply(.registered(sessionId: "s", turnId: "t1", kind: nil, startedAt: 0), now: t0)
        l.apply(.confirmPending(sessionId: "s", turnId: "t1", toolUseId: "u1", toolName: "Bash"), now: t0)
        l.apply(.confirmPending(sessionId: "s", turnId: "t1", toolUseId: "u1", toolName: "Bash"), now: t0)
        runner.expect(l.needsYouCount, equals: 1, "pending is idempotent by toolUseId")
        l.apply(.ended(sessionId: "s", turnId: "t1", outcome: .completed, costUsd: 0.25), now: t0)
        l.apply(.ended(sessionId: "s", turnId: "t1", outcome: .completed, costUsd: 0.25), now: t0)
        let e = l["s"]!
        runner.expect(!e.isLive && e.needsYou == 0 && e.lastOutcome == .completed, "closed")
        runner.expect(e.costUsd, equals: 0.5, "cost accumulates per ended")
        runner.expect(l.needsYouCount, equals: 0, "nothing waiting")
    }
    runner.test("a stale ended for an older turn does not close the newer one") {
        var l = SessionLedger()
        l.apply(.registered(sessionId: "s", turnId: "t2", kind: nil, startedAt: 0), now: t0)
        l.apply(.ended(sessionId: "s", turnId: "t1", outcome: .error, costUsd: nil), now: t0)
        runner.expect(l["s"]?.isLive == true, "still live")
    }
    runner.test("resolving an unknown confirm is a no-op; tree sets the mode") {
        var l = SessionLedger()
        l.apply(.confirmResolved(sessionId: "s", turnId: "t", toolUseId: "nope"), now: t0)
        runner.expect(l["s"]?.needsYou, equals: 0, "no-op")
        l.apply(.tree(sessionId: "s", tree: SessionTreeWire(mode: .worktree, slug: "x", path: "/w", branch: "b", base: "c")), now: t0)
        runner.expect(l["s"]?.mode == .worktree && l["s"]?.tree?.branch == "b", "mode + tree")
    }
    runner.test("a snapshot keeps a turn registered within the grace window, clears an older one") {
        var l = SessionLedger()
        l.apply(.registered(sessionId: "fresh", turnId: "t", kind: nil, startedAt: t0.timeIntervalSince1970 * 1000), now: t0)
        l.apply(.registered(sessionId: "old", turnId: "t", kind: nil, startedAt: (t0.timeIntervalSince1970 - 60) * 1000), now: t0)
        let rows = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"fresh","state":"idle"},{"marvinSessionId":"old","state":"idle","cost":{"turns":2,"costUsd":1.5},"title":"Hello"}]}"#.utf8))!
        l.apply(snapshot: rows, now: t0.addingTimeInterval(2), graceSeconds: 5)
        runner.expect(l["fresh"]?.isLive == true, "fresh kept live through the grace window")
        runner.expect(l["old"]?.isLive == false, "old cleared by the snapshot")
        runner.expect(l["old"]?.costUsd == 1.5 && l["old"]?.title == "Hello", "snapshot fields land")
    }
    runner.test("activity is per session, follows the live turn, and clears on ended / a new turn") {
        var l = SessionLedger()
        l.apply(.registered(sessionId: "a", turnId: "t1", kind: nil, startedAt: 0), now: t0)
        l.apply(.registered(sessionId: "b", turnId: "t9", kind: nil, startedAt: 0), now: t0)
        runner.expect(l["a"]?.brainState == "thinking" && l["b"]?.brainState == "thinking", "live with no word yet = thinking")
        l.apply(.activity(sessionId: "a", turnId: "t1", state: .tool, tool: "Bash"), now: t0)
        l.apply(.activity(sessionId: "b", turnId: "t9", state: .writing, tool: nil), now: t0)
        runner.expect(l["a"]?.brainState == "tool" && l["a"]?.activityLabel == "using Bash", "a uses Bash")
        runner.expect(l["b"]?.brainState == "writing" && l["b"]?.activityLabel == "writing", "b writes — independently")
        l.apply(.activity(sessionId: "a", turnId: "t0-stale", state: .writing, tool: nil), now: t0)
        runner.expect(l["a"]?.brainState == "tool", "activity for another turn is ignored")
        l.apply(.ended(sessionId: "a", turnId: "t1", outcome: .completed, costUsd: nil), now: t0)
        runner.expect(l["a"]?.brainState == "idle" && l["a"]?.activity == nil, "ended clears activity")
        l.apply(.activity(sessionId: "c", turnId: "t5", state: .thinking, tool: nil), now: t0)
        runner.expect(l["c"]?.isLive == true && l["c"]?.brainState == "thinking", "activity before registered still means live")
        l.apply(.registered(sessionId: "b", turnId: "t10", kind: nil, startedAt: 0), now: t0)
        runner.expect(l["b"]?.activity == nil && l["b"]?.brainState == "thinking", "a new turn starts over")
    }
    runner.test("ADR-0124 — a snapshot carries graphUsage and the plan watermark; a stale list is flagged") {
        var l = SessionLedger()
        let rows = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"s","state":"idle","graphUsage":{"graphCalls":4,"fileReads":2,"bashReads":10,"ratio":3},"plan":{"done":2,"total":5,"open":3,"lastTodoAt":"2026-09-30T08:00:00.000Z","seeded":true}}]}"#.utf8))!
        l.apply(snapshot: rows, now: t0, graceSeconds: 5)
        let e = l["s"]!
        runner.expect(e.graphUsage, equals: SessionGraphUsage(graphCalls: 4, fileReads: 2, bashReads: 10, ratio: 3), "graphUsage lands")
        runner.expect(e.plan?.open == 3 && e.plan?.seeded == true, "open + seeded land")
        let todo = SessionLedger.parseISO("2026-09-30T08:00:00.000Z")!
        let p = e.plan!
        runner.expect(p.isStale(now: todo.addingTimeInterval(3600), lastActivity: todo.addingTimeInterval(3000)), "worked for 50 min since the list moved → stale")
        runner.expect(!p.isStale(now: todo.addingTimeInterval(3600), lastActivity: todo.addingTimeInterval(-60)), "no work since → resting, not stale")
        runner.expect(!p.isStale(now: todo.addingTimeInterval(600), lastActivity: todo.addingTimeInterval(500)), "10 min is not stale")
        l.setPlan("s", done: 3, total: 5)
        runner.expect(l["s"]?.plan?.lastTodoAt == "2026-09-30T08:00:00.000Z" && l["s"]?.plan?.open == 2, "a local tick keeps the watermark")
    }
    runner.test("ADR-0138 — a snapshot carries the skills the brief named; a row without them clears the field") {
        var l = SessionLedger()
        let rows = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"s","state":"idle","skills":{"required":["ponytail","pr-review"],"used":["pr-review"],"missing":["ponytail"],"first":["ponytail"]}}]}"#.utf8))!
        l.apply(snapshot: rows, now: t0, graceSeconds: 5)
        runner.expect(l["s"]?.skills, equals: SessionSkills(required: ["ponytail", "pr-review"], used: ["pr-review"], missing: ["ponytail"], first: ["ponytail"]), "skills land, with the start skills")
        let older = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"s","state":"idle","skills":{"required":["a"],"used":[],"missing":["a"]}}]}"#.utf8))!
        l.apply(snapshot: older, now: t0, graceSeconds: 5)
        runner.expect(l["s"]?.skills, equals: SessionSkills(required: ["a"], used: [], missing: ["a"]), "a row without start skills still decodes")
        let again = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"s","state":"idle"}]}"#.utf8))!
        l.apply(snapshot: again, now: t0, graceSeconds: 5)
        runner.expect(l["s"]?.skills == nil, "an older sidecar's row clears it")
    }
    runner.test("a snapshot carries activity for the live turn") {
        var l = SessionLedger()
        let rows = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"s","state":"working","turn":{"turnId":"t"},"activity":{"state":"tool","tool":"Read","turnId":"t"}}]}"#.utf8))!
        l.apply(snapshot: rows, now: t0)
        runner.expect(l["s"]?.brainState == "tool" && l["s"]?.activityTool == "Read", "snapshot activity lands")
    }
    runner.test("a snapshot carries the derived worktree state") {
        var l = SessionLedger()
        let rows = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"s","state":"idle","worktree":{"slug":"x","branch":"marvin/tab/x","state":"ready","commits":3,"dirty":false,"base":"abc","behind":2,"closed":true}}]}"#.utf8))!
        l.apply(snapshot: rows, now: t0)
        runner.expect(l["s"]?.worktree?.state == "ready" && l["s"]?.worktree?.commits == 3 && l["s"]?.worktree?.behind == 2, "worktree lands")
    }
    runner.test("a snapshot marks interrupted sessions") {
        var l = SessionLedger()
        let rows = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"s","state":"interrupted","lastTurn":{"turnId":"t","outcome":"interrupted"}}]}"#.utf8))!
        l.apply(snapshot: rows, now: t0)
        runner.expect(l["s"]?.interrupted == true, "interrupted")
    }
}

runner.suite("replay-banner") {
    // ADR-0107 addendum 4 — the banner belongs to the last terminal event.
    runner.test("only a trailing error banners; a later turn supersedes it") {
        runner.expect(ReplayBanner.trailing([]) == nil, "empty transcript")
        runner.expect(ReplayBanner.trailing([.started, .error(message: "boom", interrupted: false)]) == "boom", "trailing error shows")
        runner.expect(ReplayBanner.trailing([
            .started, .error(message: "boom", interrupted: false), .started, .completed,
        ]) == nil, "a later completed turn clears the old failure")
        runner.expect(ReplayBanner.trailing([
            .started, .error(message: "old", interrupted: false), .started,
        ]) == nil, "a turn that started and is still running clears it")
        runner.expect(ReplayBanner.trailing([
            .error(message: "first", interrupted: false), .started, .error(message: "second", interrupted: false),
        ]) == "second", "the newest failure wins")
    }
    runner.test("an interrupted turn leaves the banner to the Resume chip") {
        runner.expect(ReplayBanner.trailing([.started, .error(message: "cut off", interrupted: true)]) == nil, "interrupted is silent")
        runner.expect(ReplayBanner.trailing([
            .started, .error(message: "real failure", interrupted: false), .started, .error(message: "cut off", interrupted: true),
        ]) == nil, "an interruption after a failure still clears")
    }
}

runner.suite("session-row-state") {
    func entry(_ f: (inout SessionEntry) -> Void) -> SessionEntry { var e = SessionEntry(id: "s"); f(&e); return e }
    runner.test("precedence: needs-you > working > interrupted > failed > draft > idle") {
        runner.expect(SessionRowStateDeriver.derive(entry { $0.liveTurnId = "t"; $0.pendingConfirms["u"] = PendingConfirmInfo(turnId: "t", toolUseId: "u", toolName: "Bash") }) == .needsYou(1), "needs you")
        runner.expect(SessionRowStateDeriver.derive(entry { $0.liveTurnId = "t"; $0.interrupted = true }) == .working, "working")
        runner.expect(SessionRowStateDeriver.derive(entry { $0.interrupted = true; $0.lastOutcome = .error }) == .interrupted, "interrupted")
        runner.expect(SessionRowStateDeriver.derive(entry { $0.lastOutcome = .error }) == .failed, "failed")
        runner.expect(SessionRowStateDeriver.derive(entry { $0.lastOutcome = .cancelled }) == .idle, "cancelled reads idle")
        runner.expect(SessionRowStateDeriver.derive(entry { $0.isDraft = true }) == .draft, "draft")
        runner.expect(SessionRowStateDeriver.derive(entry { _ in }) == .idle, "idle")
    }
    // ADR-0130 — `waiting` and `done` come from the wire state; an unknown state reads idle.
    runner.test("a waiting row and a done row are mapped from the wire; an unknown state stays idle") {
        var l = SessionLedger()
        let json = #"{"rows":[{"marvinSessionId":"w","state":"waiting","waitingOn":{"kind":"job","label":"build","since":"2026-11-11T10:00:00.000Z"}},{"marvinSessionId":"d","state":"done","lastTurn":{"turnId":"t","outcome":"completed","marker":"scope-met"}},{"marvinSessionId":"u","state":"quarantined-by-a-newer-sidecar"},{"marvinSessionId":"e","state":"failed","lastTurn":{"turnId":"t","outcome":"error"},"waitingOn":{"kind":"wakeup"}}]}"#
        l.apply(snapshot: SessionWatchRowWire.decodeSnapshot(Data(json.utf8))!, now: Date())
        runner.expect(SessionRowStateDeriver.derive(l["w"]!), equals: SessionRowState.waiting, "waiting")
        runner.expect(l["w"]?.waitingOn?.kind, equals: "job", "what it waits on")
        runner.expect(l["w"]?.waitingOn?.label, equals: "build", "its label")
        runner.expect(SessionRowStateDeriver.derive(l["d"]!), equals: SessionRowState.done, "done")
        runner.expect(SessionRowStateDeriver.derive(l["u"]!), equals: SessionRowState.idle, "unknown state reads idle")
        runner.expect(SessionRowStateDeriver.derive(l["e"]!), equals: SessionRowState.failed, "failed outranks waiting")
        let later = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"w","state":"idle"}]}"#.utf8))!
        l.apply(snapshot: later, now: Date())
        runner.expect(SessionRowStateDeriver.derive(l["w"]!), equals: SessionRowState.idle, "the wait clears with the next snapshot")
    }
    runner.test("a live turn outranks waiting and done; waiting sorts before idle and done") {
        runner.expect(SessionRowStateDeriver.derive(entry { $0.liveTurnId = "t"; $0.waitingOn = .init(kind: "job"); $0.isDone = true }) == .working, "live wins")
        runner.expect(SessionRowStateDeriver.derive(entry { $0.waitingOn = .init(kind: "job"); $0.isDone = true }) == .waiting, "waiting outranks done")
        let ranks = [SessionRowState.done, .idle, .waiting, .failed].sorted { $0.sortRank < $1.sortRank }
        runner.expect(ranks == [.failed, .waiting, .idle, .done], "ordering")
    }
    // ADR-0130 milestone 2 — an attention item is a stopped tab waiting on the user.
    runner.test("an attention row counts as needs-you, carries its excerpt, outranks waiting and done, and clears") {
        var l = SessionLedger()
        let json = #"{"rows":[{"marvinSessionId":"a","state":"awaiting-you","attention":{"kind":"prose-question","excerpt":"Shall I go ahead with step 1?","since":"2026-11-11T10:00:00.000Z"},"lastTurn":{"turnId":"t","outcome":"completed","marker":"scope-met"}},{"marvinSessionId":"b","state":"idle"}]}"#
        l.apply(snapshot: SessionWatchRowWire.decodeSnapshot(Data(json.utf8))!, now: Date())
        runner.expect(SessionRowStateDeriver.derive(l["a"]!), equals: SessionRowState.needsYou(1), "attention reads needs-you")
        runner.expect(l["a"]?.attention?.excerpt, equals: "Shall I go ahead with step 1?", "the excerpt")
        runner.expect(l["a"]?.attention?.kind, equals: "prose-question", "the kind")
        runner.expect(l.needsYouCount, equals: 1, "it counts toward the badge")
        runner.expect(SessionRowStateDeriver.derive(l["b"]!), equals: SessionRowState.idle, "no attention reads idle")
        runner.expect(SessionRowStateDeriver.derive(entry { $0.waitingOn = .init(kind: "job"); $0.isDone = true; $0.attention = .init(kind: "chain-cap", excerpt: "x") }) == .needsYou(1), "attention outranks waiting and done")
        var dismissed = l
        dismissed.clearAttention("a")
        runner.expect(dismissed["a"]?.attention == nil, "dismissing clears it")
        l.apply(.registered(sessionId: "a", turnId: "t2", kind: "human", startedAt: 0), now: Date())
        runner.expect(l["a"]?.attention == nil, "a turn starting clears it")
        let later = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"a","state":"idle"}]}"#.utf8))!
        l.apply(snapshot: later, now: Date())
        runner.expect(SessionRowStateDeriver.derive(l["a"]!), equals: SessionRowState.idle, "the next snapshot restates it")
    }
    runner.test("sort rank puts attention first") {
        let ranks = [SessionRowState.idle, .needsYou(2), .draft, .working, .failed, .interrupted].sorted { $0.sortRank < $1.sortRank }
        runner.expect(ranks.first == .needsYou(2) && ranks.last == .draft, "ordering")
    }
}

runner.suite("session-idle-collapse") {
    let now = Date(timeIntervalSince1970: 10_000)
    func row(_ id: String, _ s: SessionRowState, age: TimeInterval? = nil) -> SessionIdleCollapse.Row {
        SessionIdleCollapse.Row(id: id, state: s, idleSince: age.map { now.addingTimeInterval(-$0) })
    }
    runner.test("the first three idle rows stay; older ones past 30 s collapse; selected never collapses") {
        let rows = [row("w", .working), row("i1", .idle, age: 100), row("i2", .idle, age: 100), row("i3", .idle, age: 100),
                    row("i4", .idle, age: 29), row("i5", .idle, age: 30), row("sel", .idle, age: 500)]
        let p = SessionIdleCollapse.partition(rows, selected: "sel", now: now, expanded: false)
        runner.expect(p.visible, equals: ["w", "i1", "i2", "i3", "i4", "sel"], "visible in input order")
        runner.expect(p.collapsed, equals: ["i5"], "only the old, non-selected extra idle row")
    }
    runner.test("a done row collapses with idle rows; a waiting row never does") {
        let rows = [row("a", .idle, age: 999), row("b", .idle, age: 999), row("c", .done, age: 999), row("d", .done, age: 999), row("w", .waiting, age: 999)]
        let p = SessionIdleCollapse.partition(rows, selected: nil, now: now, expanded: false)
        runner.expect(p.collapsed, equals: ["d"], "the fourth idle-or-done row collapses")
        runner.expect(p.visible.contains("w"), "waiting stays")
    }
    runner.test("expanded shows everything; a working row is never collapsed") {
        let rows = [row("a", .idle, age: 999), row("b", .idle, age: 999), row("c", .idle, age: 999), row("d", .idle, age: 999), row("e", .working)]
        runner.expect(SessionIdleCollapse.partition(rows, selected: nil, now: now, expanded: true).collapsed.isEmpty, "expanded")
        let p = SessionIdleCollapse.partition(rows, selected: nil, now: now, expanded: false)
        runner.expect(p.collapsed, equals: ["d"], "fourth old idle collapses")
        runner.expect(p.visible.contains("e"), "working stays")
    }
}

runner.suite("session-cwd-policy") {
    let wt = SessionTreeWire(mode: .worktree, slug: "x", path: "/proj/.marvin/worktrees/tab-x", branch: "marvin/tab/x", base: "abc")
    runner.test("shared → the project root; an override wins everywhere") {
        runner.expect(SessionCwdPolicy.resolve(mode: .shared, tree: nil, present: nil, projectWorkDir: "/proj") == .cwd("/proj"), "shared")
        runner.expect(SessionCwdPolicy.resolve(mode: .worktree, tree: wt, present: true, projectWorkDir: "/proj", override: "/elsewhere") == .cwd("/elsewhere"), "override")
        runner.expect(SessionCwdPolicy.resolve(mode: .worktree, tree: wt, present: true, projectWorkDir: "/proj", override: "") == .cwd(wt.path!), "empty override ignored")
    }
    runner.test("isolated: the worktree when present, needsWorktree when none, missing when gone — never the root") {
        runner.expect(SessionCwdPolicy.resolve(mode: .worktree, tree: wt, present: true, projectWorkDir: "/proj") == .cwd(wt.path!), "present")
        runner.expect(SessionCwdPolicy.resolve(mode: .worktree, tree: wt, present: nil, projectWorkDir: "/proj") == .cwd(wt.path!), "unknown presence still runs there")
        runner.expect(SessionCwdPolicy.resolve(mode: .worktree, tree: nil, present: nil, projectWorkDir: "/proj") == .needsWorktree, "no tree yet")
        runner.expect(SessionCwdPolicy.resolve(mode: .worktree, tree: wt, present: false, projectWorkDir: "/proj") == .worktreeMissing(branch: "marvin/tab/x"), "gone")
        runner.expect(SessionCwdPolicy.resolve(mode: .worktree, tree: wt, present: true, projectWorkDir: nil) == .noProject, "no project")
    }
}

runner.suite("session-title") {
    runner.test("attachment mentions are not a title; a tab branch humanises") {
        runner.expect(SessionTitle.stripAttachmentMentions("@/Users/x/.marvin/attachments/6B57DF3 review this spec") == "review this spec", "strips leading mention")
        runner.expect(SessionTitle.stripAttachmentMentions("@/Users/x/a.json @~/b.json") == "", "only mentions → empty")
        runner.expect(SessionTitle.stripAttachmentMentions("plan the backlog") == "plan the backlog", "plain text unchanged")
        runner.expect(SessionTitle.humanised(branch: "marvin/tab/fix-the-thing") == "fix the thing", "humanised")
        runner.expect(SessionTitle.humanised(branch: "main") == "main", "other branches unchanged")
    }
}

runner.suite("tab-close-decision") {
    // ADR-0111 — nothing survives a tab unless it holds a commit.
    func wt(state: String = "session", commits: Int = 0, dirty: Bool = false, mergedInto: String? = nil, closed: Bool = false) -> SessionWatchRowWire.Worktree {
        SessionWatchRowWire.Worktree(slug: "x", branch: "marvin/tab/x", state: state, commits: commits, dirty: dirty, base: "abc", behind: 0, closed: closed, mergedInto: mergedInto)
    }
    func d(live: Bool = false, mode: SessionMode = .worktree, worktree: SessionWatchRowWire.Worktree? = nil, target: String? = "main") -> TabCloseDecision.Outcome {
        TabCloseDecision.decide(isLive: live, mode: mode, worktree: worktree, target: target)
    }
    // 2026-10-30 — the supervisor closed a tab through the API with "keep"; the
    // tab stayed in the app's strip, and closing it there 13 minutes later
    // asked again and sent `discard`, which deleted the kept branch.
    runner.test("a tab the server already closed just closes: its tree's fate was decided") {
        runner.expect(d(worktree: wt(state: "ready", commits: 12, closed: true)) == .closeNow, "kept branch is not re-asked")
        runner.expect(d(worktree: wt(state: "empty", closed: true)) == .closeNow, "empty kept tree: the sweep reclaims it, not the client")
        runner.expect(d(worktree: wt(state: "merged", commits: 2, mergedInto: "main", closed: true)) == .closeNow, "merged kept tree likewise")
    }
    runner.test("shared, no worktree yet, or a live turn decide before anything else") {
        runner.expect(d(mode: .shared, worktree: wt()) == .closeNow, "shared closes")
        runner.expect(d(worktree: nil) == .closeNow, "no tree yet closes")
        runner.expect(d(live: true, worktree: wt(commits: 3)) == .stopTurnFirst, "live turn first")
    }
    runner.test("a tree holding nothing is discarded without asking") {
        runner.expect(d(worktree: wt(commits: 0, dirty: false)) == .reclaimSilently, "empty and clean")
        runner.expect(d(worktree: wt(state: "merged", commits: 2, dirty: false, mergedInto: "main")) == .reclaimSilently, "merged and clean")
        // An open tab's tree reads `session` while it is open; the sidecar
        // still says where its commits went (squash merges included).
        runner.expect(d(worktree: wt(state: "session", commits: 2, dirty: false, mergedInto: "main")) == .reclaimSilently, "open tab, already merged")
    }
    runner.test("work asks; keep is first and the merge names its target") {
        if case .offer(let a, let note) = d(worktree: wt(commits: 0, dirty: true)) {
            runner.expect(a, equals: [.keepBranch, .discard], "dirty, no commits: no merge offered")
            runner.expect(note.contains("work in progress"), "keep commits WIP")
        } else { runner.expect(false, "dirty offers") }
        if case .offer(let a, let note) = d(worktree: wt(commits: 2, dirty: false), target: "fix/thing") {
            runner.expect(a, equals: [.keepBranch, .merge, .discard], "commits: keep first")
            runner.expect(note.contains("fix/thing"), "merge names the target")
            runner.expect(note.contains("2 commits"), "counts commits")
        } else { runner.expect(false, "commits offer") }
        if case .offer(let a, _) = d(worktree: wt(commits: 2, dirty: true)) {
            runner.expect(a, equals: [.keepBranch, .merge, .discard], "commits and dirty")
        } else { runner.expect(false, "dirty commits offer") }
        if case .offer(let a, _) = d(worktree: wt(state: "merged", commits: 2, dirty: true, mergedInto: "main")) {
            runner.expect(a, equals: [.keepBranch, .discard], "merged but dirty: nothing to merge again")
        } else { runner.expect(false, "merged dirty offers") }
    }
}

runner.suite("brain-state-gate") {
    runner.test("a session that is not on screen cannot drive the brain") {
        runner.expect(BrainStateGate.accepts(writer: "b", active: "a"), equals: false,
                      "another session's turn is an answer to a different question")
        runner.expect(BrainStateGate.accepts(writer: "a", active: "a"), equals: true,
                      "the selected session drives it")
    }

    runner.test("nil on either side is allowed") {
        // Teardown must still be able to idle, and a brand-new chat reports
        // progress before the server has given it an id.
        runner.expect(BrainStateGate.accepts(writer: nil, active: "a"), equals: true,
                      "no session in particular")
        runner.expect(BrainStateGate.accepts(writer: "a", active: nil), equals: true,
                      "nothing selected to contradict")
        runner.expect(BrainStateGate.accepts(writer: nil, active: nil), equals: true, "boot")
    }
}


runner.suite("markdown-flow") {
    let para = MarkdownBlock.paragraph("p")
    let head = MarkdownBlock.heading(level: 2, text: "h")
    let list = MarkdownBlock.list(items: ["a", "b"], ordered: false)
    let code = MarkdownBlock.code(language: "swift", content: "let x = 1")
    let rule = MarkdownBlock.rule

    runner.test("consecutive prose becomes ONE run, so a drag can cross it") {
        let groups = MarkdownFlow.group([head, para, list])
        runner.expect(groups.count, equals: 1, "heading + paragraph + list share a text view")
        runner.expect(groups.first == .flow([head, para, list]), equals: true, "in order")
    }

    runner.test("a code block breaks the run and stands alone") {
        let groups = MarkdownFlow.group([para, code, para])
        runner.expect(groups.count, equals: 3, "prose, code, prose")
        runner.expect(groups[1] == .standalone(code), equals: true, "code keeps its own view")
    }

    runner.test("a lone paragraph is still a flow, not a standalone") {
        // The distinction is how it is laid out, not how many there are.
        runner.expect(MarkdownFlow.group([para]) == [.flow([para])], equals: true, "one prose block")
    }

    runner.test("runs on both sides of a rule stay separate") {
        let groups = MarkdownFlow.group([para, para, rule, para])
        runner.expect(groups.count, equals: 3, "two prose runs split by the rule")
        runner.expect(groups[0] == .flow([para, para]), equals: true, "the first run merges both")
    }

    runner.test("empty input yields no groups, and never an empty run") {
        runner.expect(MarkdownFlow.group([]).isEmpty, equals: true, "nothing in, nothing out")
    }

    runner.test("quotes and tables are not flowable") {
        runner.expect(MarkdownFlow.isFlowable(.quote("q")), equals: false,
                      "its bar is an overlay on the view and would span neighbours")
        runner.expect(MarkdownFlow.isFlowable(.table(headers: ["h"], rows: [])), equals: false, "own layout")
        runner.expect(MarkdownFlow.isFlowable(para), equals: true, "prose is")
    }
}


runner.suite("file-mention-resolver") {
    let paths = [
        "sidecar/packages/runtime/src/sdk-runner.ts",
        "sidecar/src/app/api/chat/route.ts",
        "sidecar/src/index.ts",
        "macos/MARVIN/Bridge.swift",
        "docs/index.ts",
    ]
    let index = FileMentionResolver.buildIndex(paths)
    let rel = Set(paths)
    func resolve(_ m: String) -> [String] {
        FileMentionResolver.candidates(for: m, workDir: "/w", index: index, relativePaths: rel)
    }

    runner.test("a bare basename resolves to the file wherever it lives") {
        runner.expect(resolve("sdk-runner.ts"),
                      equals: ["/w/sidecar/packages/runtime/src/sdk-runner.ts"],
                      "the case a model actually writes")
    }

    runner.test("an exact relative path wins outright") {
        runner.expect(resolve("sidecar/src/index.ts"), equals: ["/w/sidecar/src/index.ts"],
                      "no other candidate is considered")
        runner.expect(resolve("./sidecar/src/index.ts"), equals: ["/w/sidecar/src/index.ts"],
                      "a leading ./ is the same path")
    }

    runner.test("a partial path must match WHOLE trailing segments") {
        // The bug this rule exists to prevent: a string suffix would resolve
        // `runner.ts` onto `sdk-runner.ts`, and a link that opens the wrong
        // file is worse than no link.
        runner.expect(resolve("runner.ts").isEmpty, equals: true, "not a segment of any path")
        runner.expect(FileMentionResolver.hasTrailingSegments(["index.ts"], in: "docs/index.ts"),
                      equals: true, "trailing segment matches")
        runner.expect(FileMentionResolver.hasTrailingSegments(["src", "index.ts"], in: "websrc/index.ts"),
                      equals: false, "websrc is not src")
    }

    runner.test("an ambiguous basename returns every match, shallowest first") {
        let hits = resolve("index.ts")
        runner.expect(hits.count, equals: 2, "both are offered, neither is guessed at")
        runner.expect(hits.first, equals: "/w/docs/index.ts", "shallowest first, then alphabetical")
    }

    runner.test("an unknown name links nothing") {
        runner.expect(resolve("nope.ts").isEmpty, equals: true, "a link that opens nothing is worse than text")
        runner.expect(resolve("").isEmpty, equals: true, "empty mention")
    }

    runner.test("an absolute path is already an answer") {
        runner.expect(resolve("/etc/hosts"), equals: ["/etc/hosts"], "passed through")
    }
}


runner.suite("plan-file-completed-steps") {
    let file = """
    1. [x] **Pre-flight facts (read-only):** confirm the proxy timeout.
    2. [ ] **Write the ADR** for the behaviour change.
    3. [x] Backend — the budget.
    """

    runner.test("recovers exactly the ticked steps") {
        let done = PlanFile.completedStepIds(inRenderedFile: file)
        runner.expect(done.count, equals: 2, "two of three are ticked")
        runner.expect(done.contains(PlanProgress.normalize("Backend — the budget.")),
                      equals: true, "keyed the way PlanStep.id is derived")
        runner.expect(done.contains(PlanProgress.normalize("**Write the ADR** for the behaviour change.")),
                      equals: false, "an unticked step is not recovered")
    }

    runner.test("keys on content, not on the step number") {
        // A plan revised between sessions renumbers while its steps keep their
        // identity — recovering by number would carry progress onto whatever
        // step sits at that position now, which is worse than carrying none.
        let renumbered = "7. [x] Backend — the budget.\n8. [ ] Ship it."
        let done = PlanFile.completedStepIds(inRenderedFile: renumbered)
        runner.expect(done.contains(PlanProgress.normalize("Backend — the budget.")),
                      equals: true, "same step, different number, still recovered")
    }

    runner.test("bullet markers count too, and nothing else does") {
        runner.expect(PlanFile.completedStepIds(inRenderedFile: "- [x] Did a thing").count,
                      equals: 1, "bullets are a marker render writes")
        runner.expect(PlanFile.completedStepIds(inRenderedFile: "Some prose [x] mid-sentence").isEmpty,
                      equals: true, "a checkbox in prose is not a step")
        runner.expect(PlanFile.completedStepIds(inRenderedFile: "1. [x]   ").isEmpty,
                      equals: true, "a ticked step with no text has no identity")
    }

    runner.test("an unrendered plan yields nothing rather than guessing") {
        runner.expect(PlanFile.completedStepIds(inRenderedFile: "1. Do the thing\n2. Do the other").isEmpty,
                      equals: true, "no checkboxes means no recorded progress")
    }
}


runner.suite("session-posture") {
    let defaults = SessionPosture.fallback

    runner.test("a session with no record inherits the defaults") {
        var store = SessionPostureStore()
        runner.expect(store.posture(for: "s1") == nil, equals: true, "nothing stored yet")
        store.set(defaults, for: "s1")
        runner.expect(store.posture(for: "s1") == defaults, equals: true, "round-trips")
    }

    runner.test("one session's change leaves the others alone") {
        var store = SessionPostureStore()
        var plan = defaults
        plan.mode = "plan"
        store.set(plan, for: "planning-tab")
        store.set(defaults, for: "working-tab")
        runner.expect(store.posture(for: "planning-tab")?.mode, equals: "plan", "the tab that was switched")
        runner.expect(store.posture(for: "working-tab")?.mode, equals: "agent", "the tab that was not")
    }

    runner.test("touching a session moves it to the front") {
        var store = SessionPostureStore()
        store.set(defaults, for: "a")
        store.set(defaults, for: "b")
        runner.expect(store.sessionIds, equals: ["b", "a"], "most recent first")
        store.set(defaults, for: "a")
        runner.expect(store.sessionIds, equals: ["a", "b"], "re-set promotes rather than duplicates")
        runner.expect(store.count, equals: 2, "no duplicate entry")
    }

    runner.test("the store is capped, and the oldest session is what goes") {
        var store = SessionPostureStore()
        for i in 0..<(SessionPostureStore.capacity + 5) { store.set(defaults, for: "s\(i)") }
        runner.expect(store.count, equals: SessionPostureStore.capacity, "capped")
        runner.expect(store.posture(for: "s0") == nil, equals: true, "the oldest was evicted")
        runner.expect(store.posture(for: "s\(SessionPostureStore.capacity + 4)") != nil,
                      equals: true, "the newest survived")
    }

    runner.test("seeding never overwrites what the user already chose here") {
        var store = SessionPostureStore()
        var local = defaults
        local.mode = "ask"
        store.set(local, for: "s1")
        var fromServer = defaults
        fromServer.mode = "plan"
        runner.expect(store.seedIfAbsent(fromServer, for: "s1"), equals: false, "declined")
        runner.expect(store.posture(for: "s1")?.mode, equals: "ask", "local record wins")
        runner.expect(store.seedIfAbsent(fromServer, for: "s2"), equals: true, "accepted for an unknown tab")
        runner.expect(store.posture(for: "s2")?.mode, equals: "plan", "server posture adopted")
    }

    runner.test("an empty session id is not a session") {
        var store = SessionPostureStore()
        store.set(defaults, for: "")
        runner.expect(store.count, equals: 0, "nothing filed under nothing")
    }

    runner.test("persistence survives a round trip, and junk decodes as empty") {
        var store = SessionPostureStore()
        var p = defaults
        p.executorModel = "claude-opus-5"
        p.thinkingMode = "max"
        store.set(p, for: "s1")
        let restored = SessionPostureStore.decode(store.jsonString)
        runner.expect(restored.posture(for: "s1")?.executorModel, equals: "claude-opus-5", "model kept")
        runner.expect(restored.posture(for: "s1")?.thinkingMode, equals: "max", "effort kept")
        runner.expect(SessionPostureStore.decode("not json").count, equals: 0, "a corrupt pref reads as empty")
        runner.expect(SessionPostureStore.decode(nil).count, equals: 0, "an absent pref reads as empty")
    }

    runner.test("a partial wire record fills its gaps from the defaults") {
        var base = defaults
        base.executorModel = "claude-sonnet-5"
        base.personality = "neutral"
        let wire = SessionPostureWire(model: "", personality: nil, mode: "plan")
        let resolved = wire.resolved(against: base)
        runner.expect(resolved.mode, equals: "plan", "what the server knew")
        runner.expect(resolved.executorModel, equals: "claude-sonnet-5", "an empty model is not a choice")
        runner.expect(resolved.personality, equals: "neutral", "a missing field falls back")
    }

    runner.test("nil advisor fields stay nil rather than inheriting") {
        var base = defaults
        base.advisorModel = "claude-opus-5"
        base.advisorThinkingMode = "max"
        let resolved = SessionPostureWire(mode: "agent").resolved(against: base)
        runner.expect(resolved.advisorModel == nil, equals: true, "no advisor means no advisor")
        runner.expect(resolved.advisorThinkingMode == nil, equals: true, "and it follows the executor")
    }
}

runner.suite("session-tab-navigation") {
    let tabs = ["a", "b", "c"]
    func step(_ from: String?, _ d: SessionTabNavigation.Direction, _ list: [String] = ["a", "b", "c"]) -> String? {
        SessionTabNavigation.step(from: from, in: list, d)
    }

    runner.test("steps to the neighbour in both directions") {
        runner.expect(step("a", .next), equals: "b", "forward")
        runner.expect(step("b", .previous), equals: "a", "back")
        runner.expect(step("b", .next), equals: "c", "forward again")
    }

    runner.test("wraps at both ends") {
        runner.expect(step("c", .next), equals: "a", "past the last is the first")
        runner.expect(step("a", .previous), equals: "c", "before the first is the last")
    }

    runner.test("a single tab has nowhere to go") {
        runner.expect(step("only", .next, ["only"]) == nil, equals: true, "next is a no-op")
        runner.expect(step("only", .previous, ["only"]) == nil, equals: true, "previous is a no-op")
    }

    runner.test("no open tabs is not a crash") {
        runner.expect(step("a", .next, []) == nil, equals: true, "nothing to step to")
        runner.expect(step(nil, .next, []) == nil, equals: true, "and nothing selected either")
    }

    runner.test("a selection that is not in the strip still lands somewhere") {
        // A freshly minted draft is selected before it joins the strip, and a
        // session can be closed from the Sessions pane while it is on screen.
        runner.expect(step(nil, .next), equals: "a", "next enters at the front")
        runner.expect(step(nil, .previous), equals: "c", "previous enters at the back")
        runner.expect(step("gone", .next), equals: "a", "an unknown id is not an error")
        runner.expect(step("gone", .previous), equals: "c", "either way")
    }

    runner.test("two tabs alternate rather than sticking") {
        runner.expect(step("a", .next, tabs.prefix(2).map { $0 }), equals: "b", "forward")
        runner.expect(step("b", .next, tabs.prefix(2).map { $0 }), equals: "a", "wraps back")
    }
}

// MARK: - IntegrationJobStatus (ADR-0109 amendment — "how do I know it's working?")

runner.suite("integration-job-status") {
    func line(_ phase: String, current: String? = nil, done: Int = 0, total: Int = 0, ms: Int = 0, kind: String = "prepare-mr") -> String {
        IntegrationJobStatus.line(kind: kind, phase: phase, current: current, done: done, total: total, elapsedMs: ms)
    }

    runner.test("counts the branch being worked, not the ones already done") {
        // "3 of 6" while the third is in flight — a user reading "2 of 6"
        // during the third one's squash is being told the wrong thing.
        runner.expect(
            line("squashing", current: "marvin/tab/fix-flags", done: 2, total: 6, ms: 72_000),
            equals: "Squashing 3 of 6 · marvin/tab/fix-flags · 1m 12s",
            "squash names the branch and the position"
        )
        runner.expect(
            line("merging", current: "marvin/tab/a", done: 0, total: 2, ms: 8_000, kind: "merge-all"),
            equals: "Merging 1 of 2 · marvin/tab/a · 8s",
            "merge all reads the same way"
        )
        runner.expect(
            line("squashing", current: "marvin/tab/z", done: 5, total: 6, ms: 1_000),
            equals: "Squashing 6 of 6 · marvin/tab/z · 1s",
            "the last one does not overrun the total"
        )
    }

    runner.test("the slow phase says why it is slow") {
        // The commit runs the project's hooks. Without that sentence, minutes
        // of compile-and-test read as a hang — which is exactly what happened.
        runner.expect(
            line("committing", done: 6, total: 6, ms: 123_000),
            equals: "Committing — running the project's commit hooks · 2m 3s",
            "names the hooks"
        )
        runner.expect(
            line("pushing", current: "gitlab", ms: 14_000),
            equals: "Pushing to gitlab · 14s",
            "the push names its remote"
        )
        runner.expect(
            line("preparing", ms: 2_000),
            equals: "Cutting the integration branch · 2s",
            "the first phase is named too"
        )
    }

    runner.test("an unknown phase still carries elapsed time") {
        // An older client against a newer sidecar must degrade to a line that
        // still answers "is it moving", never to an empty row.
        runner.expect(line("teleporting", ms: 5_000), equals: "Working · 5s", "unknown phase")
        runner.expect(line("squashing", done: 0, total: 0, ms: 3_000), equals: "Squashing · 3s", "no total to count")
    }

    runner.test("a finished run reports its own summary, and never an empty line") {
        runner.expect(
            IntegrationJobStatus.finishedNotice(ok: true, summary: "  Squashed 6 branch(es) into one commit on mr/x. Pushed to gitlab.  "),
            equals: "Squashed 6 branch(es) into one commit on mr/x. Pushed to gitlab.",
            "trimmed summary"
        )
        runner.expect(IntegrationJobStatus.finishedNotice(ok: false, summary: ""), equals: "Integration failed.", "empty failure")
        runner.expect(IntegrationJobStatus.finishedNotice(ok: true, summary: "   "), equals: "Integration finished.", "empty success")
    }
}

// MARK: - PaneNotice (2026-09-11 — a failed merge that looked like a success)

runner.suite("pane-notice") {
    runner.test("the command MARVIN ran becomes detail, not the sentence") {
        let n = PaneNotice(
            kind: .error,
            text: "Merge of marvin/tab/feat-billing into main failed and was aborted: Command failed: git merge --no-ff -m Merge branch 'marvin/tab/feat-billing'"
        )
        runner.expect(
            n.headline,
            equals: "Merge of marvin/tab/feat-billing into main failed and was aborted.",
            "the sentence stops where the machine output starts"
        )
        runner.expect(n.detail?.hasPrefix("Command failed: git merge") == true, "the command is kept, below")
    }

    runner.test("a multi-line outcome keeps its first line as the sentence") {
        let n = PaneNotice(kind: .warning, text: "Merged 2 branch(es) into main.\nskipped marvin/tab/x: has no commits\nskipped marvin/tab/y: already merged")
        runner.expect(n.headline, equals: "Merged 2 branch(es) into main.", "first line")
        runner.expect(n.detail?.contains("skipped marvin/tab/y") == true, "the rest is detail")
    }

    runner.test("a one-line outcome has no detail and is punctuated") {
        let n = PaneNotice(kind: .success, text: "  Checkout removed  ")
        runner.expect(n.headline, equals: "Checkout removed.", "trimmed and closed")
        runner.expect(n.detail == nil, equals: true, "nothing below")
    }

    runner.test("an empty outcome still says something") {
        runner.expect(PaneNotice(kind: .error, text: "   ").headline, equals: "It failed.", "error")
        runner.expect(PaneNotice(kind: .success, text: "").headline, equals: "Done.", "success")
    }

    runner.test("an explicit headline and detail are kept as given") {
        let n = PaneNotice(kind: .success, headline: "Reclaimed 3 checkouts.", detail: "tab-a: merged")
        runner.expect(n.headline, equals: "Reclaimed 3 checkouts.", "headline")
        runner.expect(n.detail, equals: "tab-a: merged", "detail")
    }
}

// MARK: - Stopped turns and answered confirms (2026-09-11 review)

runner.suite("session-ledger-stop-and-confirms") {
    let t0 = Date()

    runner.test("a stopped turn is neither a failure nor an interruption") {
        // A user Stop used to be recorded as `error`, so the tab sat in the
        // pane's Needs-you section under a red cross until you typed in it.
        var l = SessionLedger()
        let rows = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"s","state":"idle","lastTurn":{"turnId":"t","outcome":"stopped"}}]}"#.utf8))!
        l.apply(snapshot: rows, now: t0)
        runner.expect(l["s"]?.interrupted, equals: false, "no resume affordance for something you stopped")
        runner.expect(SessionRowStateDeriver.derive(l["s"]!), equals: SessionRowState.idle, "not in Needs you")
    }

    runner.test("a real failure still reads as failed, and a restart still offers resume") {
        var l = SessionLedger()
        let err = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"e","state":"idle","lastTurn":{"turnId":"t","outcome":"error"}}]}"#.utf8))!
        l.apply(snapshot: err, now: t0)
        runner.expect(SessionRowStateDeriver.derive(l["e"]!), equals: SessionRowState.failed, "a real failure is still red")

        let cut = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"i","state":"idle","lastTurn":{"turnId":"t","outcome":"interrupted"}}]}"#.utf8))!
        l.apply(snapshot: cut, now: t0)
        runner.expect(l["i"]?.interrupted, equals: true, "a restart is still resumable")
    }

    runner.test("a snapshot composed before the answer does not put the question back") {
        var l = SessionLedger()
        l.apply(.confirmPending(sessionId: "s3", turnId: "t1", toolUseId: "u1", toolName: "Bash"), now: t0)
        runner.expect(l["s3"]?.needsYou, equals: 1, "asked")
        l.apply(.confirmResolved(sessionId: "s3", turnId: "t1", toolUseId: "u1"), now: t0.addingTimeInterval(1))
        runner.expect(l["s3"]?.needsYou, equals: 0, "answered")

        let stale = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"s3","state":"needs-you","pending":[{"turnId":"t1","toolUseId":"u1","toolName":"Bash"}]}]}"#.utf8))!
        l.apply(snapshot: stale, now: t0.addingTimeInterval(2), graceSeconds: 5)
        runner.expect(l["s3"]?.needsYou, equals: 0, "the dock badge does not re-light")

        // Past the window the same id pending again is a NEW question.
        l.apply(snapshot: stale, now: t0.addingTimeInterval(600), graceSeconds: 5)
        runner.expect(l["s3"]?.needsYou, equals: 1, "a later ask is real")
    }
}

// MARK: - PaneChrome (ADR-0114 — one vocabulary for seven panes)

runner.suite("pane-chrome") {
    runner.test("empty-state copy is data, in one register") {
        // Three registers existed: "(empty tree)", "Open a project to see its
        // skills.", and "No runs yet." The first reads as debug output left in
        // by mistake, which is the one thing an empty state must never do.
        let noProject = PaneEmptyState.noProject("sessions")
        runner.expect(noProject.headline, equals: "No project open", "headline is a state, not a parenthesis")
        runner.expect(noProject.hint, equals: "Open a project to see its sessions.", "the hint names the way out")
        runner.expect(noProject.symbol, equals: "folder", "and carries a glyph")

        runner.expect(PaneEmptyState.noProject("changes").hint, equals: "Open a project to see its changes.", "each pane names its own subject")
        runner.expect(PaneEmptyState.notARepo().headline, equals: "Not a git repository", "no parentheses")
        runner.expect(PaneEmptyState.nothingYet("runs").headline, equals: "No runs yet", "nothing-yet is not a failure")
    }

    runner.test("a no-results state quotes the query back") {
        runner.expect(PaneEmptyState.noResults(query: "TODO").headline, equals: "No results for “TODO”", "the query is usually the bug")
        runner.expect(PaneEmptyState.noResults(query: "  spaced  ").headline, equals: "No results for “spaced”", "trimmed")
        runner.expect(PaneEmptyState.noResults(query: "   ").headline, equals: "No results", "an empty query does not render empty quotes")
    }

    runner.test("a count badge is a glance, not a readout") {
        runner.expect(PaneBadge.text(0), equals: "0", "zero renders")
        runner.expect(PaneBadge.text(7), equals: "7", "small counts exact")
        runner.expect(PaneBadge.text(999), equals: "999", "the last exact one")
        runner.expect(PaneBadge.text(1000), equals: "999+", "clamped — a four-digit badge truncates its own section title")
        runner.expect(PaneBadge.text(41273), equals: "999+", "and stays clamped")
        runner.expect(PaneBadge.text(-3), equals: "0", "never negative")
        runner.expect(PaneBadge.shows(0), equals: false, "zero is the empty state's job, not a badge's")
        runner.expect(PaneBadge.shows(1), equals: true, "one is worth showing")
    }

    runner.test("header actions collapse by count, predictably") {
        // Decided by count, never by measuring the container: a GeometryReader
        // that re-enters layout to decide layout is the ADR-0062 oscillation,
        // and a rule a person can predict beats one that is pixel-perfect.
        runner.expect(PaneHeaderOverflow.plan(actionCount: 0), equals: PaneHeaderOverflow.Plan.inline, "nothing to place")
        runner.expect(PaneHeaderOverflow.plan(actionCount: 1), equals: PaneHeaderOverflow.Plan.inline, "one keeps its label")
        runner.expect(PaneHeaderOverflow.plan(actionCount: 2), equals: PaneHeaderOverflow.Plan.inline, "two still fit beside a title")
        runner.expect(PaneHeaderOverflow.plan(actionCount: 3), equals: PaneHeaderOverflow.Plan.iconOnly, "three drop their labels")
        runner.expect(PaneHeaderOverflow.plan(actionCount: 4), equals: PaneHeaderOverflow.Plan.iconOnly, "four still all visible")
        // Practice's header: five actions, which is what truncated "Run now"
        // into "Run no…" on a real narrow sidebar.
        runner.expect(PaneHeaderOverflow.plan(actionCount: 5), equals: PaneHeaderOverflow.Plan.iconOnlyPlusMenu(visible: 3), "five overflow")
        runner.expect(PaneHeaderOverflow.plan(actionCount: 9), equals: PaneHeaderOverflow.Plan.iconOnlyPlusMenu(visible: 3), "and nine overflow the same way")
    }

    runner.test("a failure never dismisses itself") {
        // The bug: "Installed X" and "Install failed: HTTP 500" shared one
        // strip, one icon and one 3-second timer, so the message that mattered
        // was the one guaranteed to vanish unread.
        runner.expect(PaneNotice(kind: .success, text: "Installed").isSticky, equals: false, "success may leave")
        runner.expect(PaneNotice(kind: .info, text: "Nothing to reclaim").isSticky, equals: false, "info may leave")
        runner.expect(PaneNotice(kind: .warning, text: "Stopped at x").isSticky, equals: true, "a warning waits")
        runner.expect(PaneNotice(kind: .error, text: "Install failed").isSticky, equals: true, "an error waits")
        runner.expect(PaneNotice(kind: .success, text: "x").dismissal, equals: PaneNotice.Dismissal.auto(3), "success reads for three seconds")
        runner.expect(PaneNotice(kind: .error, text: "x").dismissal, equals: PaneNotice.Dismissal.sticky, "an error reads until dismissed")
    }
}

// MARK: - Integration notice kind (ADR-0114 M6)

runner.suite("integration-notice-kind") {
    // A merge outcome arrives as a sentence, not a status code, and it used
    // to render as 9.5pt tertiary text either way — so "Merged x into main"
    // and "could not commit the worktree" looked identical (2026-09-11).
    func kind(_ s: String) -> PaneNotice.Kind { PaneNotice.kind(forOutcome: s) }

    runner.test("what went wrong reads as an error") {
        runner.expect(kind("Merge all failed: bad ref"), equals: PaneNotice.Kind.error, "failed")
        runner.expect(kind("could not commit the worktree"), equals: PaneNotice.Kind.error, "could not")
        runner.expect(kind("Switch refused — the tree is dirty"), equals: PaneNotice.Kind.error, "refused")
    }

    runner.test("what half-worked reads as a warning") {
        runner.expect(kind("marvin/tab/x conflicts with main in Job.java"), equals: PaneNotice.Kind.warning, "conflict")
        runner.expect(kind("Merged 2. Stopped at marvin/tab/y"), equals: PaneNotice.Kind.warning, "stopped at")
        runner.expect(kind("Squashed 1 branch. Not pushed — it stopped at x"), equals: PaneNotice.Kind.warning, "not pushed")
    }

    runner.test("what worked reads as a success") {
        runner.expect(kind("Merged marvin/tab/x into main (2 commits, 9 files). Not pushed."), equals: PaneNotice.Kind.warning, "'not pushed' is load-bearing and wins")
        runner.expect(kind("Sync started: marvin/tab/x ← main"), equals: PaneNotice.Kind.success, "sync started")
        runner.expect(kind("Reclaimed 3 checkouts."), equals: PaneNotice.Kind.success, "reclaimed")
    }
}

// MARK: - Permission strategy cycle (ADR-0115)

runner.suite("permission-strategy-cycle") {
    runner.test("cycling walks toward autonomy, never landing on full by accident") {
        // gated → auto → full → gated. Forward is always "more autonomous", so
        // the dangerous posture is never one stray click away from the safest.
        runner.expect(PermissionStrategyChoice.gated.next, equals: PermissionStrategyChoice.auto, "gated opens up to auto")
        runner.expect(PermissionStrategyChoice.auto.next, equals: PermissionStrategyChoice.full, "auto opens up to full")
        runner.expect(PermissionStrategyChoice.full.next, equals: PermissionStrategyChoice.gated, "full wraps back to the safest")
    }

    runner.test("an unknown strategy cycles to gated, not to full") {
        // A stale or hand-edited default must never widen permissions.
        runner.expect(PermissionStrategyChoice.parse(""), equals: PermissionStrategyChoice.gated, "empty resolves to the safest")
        runner.expect(PermissionStrategyChoice.parse("bypass"), equals: PermissionStrategyChoice.gated, "unknown resolves to the safest")
        runner.expect(PermissionStrategyChoice.parse("full"), equals: PermissionStrategyChoice.full, "a known one round-trips")
    }

    runner.test("only full waives containment") {
        runner.expect(PermissionStrategyChoice.full.skipsContainmentConfirms, equals: true, "full waives")
        runner.expect(PermissionStrategyChoice.auto.skipsContainmentConfirms, equals: false, "auto does not")
        runner.expect(PermissionStrategyChoice.gated.skipsContainmentConfirms, equals: false, "nor gated")
    }

    runner.test("the help says what full auto stops asking, and what it does not") {
        let h = PermissionStrategyChoice.full.help
        runner.expect(h.contains("shared checkout"), "names what it will touch")
        runner.expect(h.contains("CI minutes"), "names what still asks")
        runner.expect(PermissionStrategyChoice.full.label, equals: "full auto", "two words, so it cannot be misread as auto")
    }

    // Audit C2: one click on the pill escalated auto → full auto, waiving the
    // containment confirms, with no question. Entering full asks; leaving never does.
    runner.test("only a step INTO full auto asks first") {
        runner.expect(PermissionStrategyChoice.full.needsConfirmation(from: .auto), equals: true, "auto → full asks")
        runner.expect(PermissionStrategyChoice.full.needsConfirmation(from: .gated), equals: true, "gated → full asks")
        runner.expect(PermissionStrategyChoice.full.needsConfirmation(from: .full), equals: false, "already there")
        runner.expect(PermissionStrategyChoice.auto.needsConfirmation(from: .gated), equals: false, "gated → auto is the normal step")
        runner.expect(PermissionStrategyChoice.gated.needsConfirmation(from: .full), equals: false, "tightening never asks")
    }

    runner.test("the confirmation names what full auto waives and what still asks") {
        let m = PermissionStrategyChoice.full.entryWarning
        runner.expect(m.contains("shared checkout"), "names what it will touch")
        runner.expect(m.contains("CI minutes"), "names what still asks")
        runner.expect(PermissionStrategyChoice.auto.entryWarning, equals: "", "no warning for a posture that waives nothing extra")
    }
}

// MARK: - Destructive defaults and confirms (audit W2, K1, K2)

runner.suite("confirm-policy") {
    runner.test("Return cancels a danger git sheet and confirms the rest") {
        runner.expect(GitConfirmPolicy.defaultButton(severity: "danger"), equals: ConfirmDefaultButton.cancel, "discard / force-push: Cancel is default")
        runner.expect(GitConfirmPolicy.defaultButton(severity: "warn"), equals: ConfirmDefaultButton.confirm, "warn keeps Return = confirm")
        runner.expect(GitConfirmPolicy.defaultButton(severity: "info"), equals: ConfirmDefaultButton.confirm, "info keeps Return = confirm")
        runner.expect(GitConfirmPolicy.defaultButton(severity: nil), equals: ConfirmDefaultButton.confirm, "unknown severity is treated as warn")
    }

    runner.test("reject asks for a file or everything, not for one hunk") {
        runner.expect(ReviewRejectScope.all(files: 4).needsConfirmation, equals: true, "reject all asks")
        runner.expect(ReviewRejectScope.file(path: "a/b.swift").needsConfirmation, equals: true, "reject file asks")
        runner.expect(ReviewRejectScope.hunk.needsConfirmation, equals: false, "one hunk does not")
    }

    runner.test("the reject prompt names its reach") {
        runner.expect(ReviewRejectScope.all(files: 1).title, equals: "Reject changes in 1 file?", "singular")
        runner.expect(ReviewRejectScope.all(files: 3).title, equals: "Reject changes in 3 files?", "plural")
        runner.expect(ReviewRejectScope.file(path: "src/deep/Thing.swift").title, equals: "Reject changes to Thing.swift?", "file name, not the path")
        runner.expect(ReviewRejectScope.file(path: "x").message.contains("uncommitted edits are kept"), "says whose edits survive")
    }

    runner.test("closing a dirty sheet asks; a clean one closes") {
        runner.expect(UnsavedCloseDecision.decide(isDirty: true), equals: UnsavedCloseDecision.askDiscard, "unsaved body edit")
        runner.expect(UnsavedCloseDecision.decide(isDirty: false), equals: UnsavedCloseDecision.close, "nothing to lose")
    }
}

// MARK: - Replace All agrees with search (audit L6)

runner.suite("replace-pattern") {
    func replaced(_ text: String, _ q: String, _ r: String, regex: Bool = false, word: Bool = false, cs: Bool = false) -> String {
        let p = ReplacePattern.make(query: q, replacement: r, useRegex: regex, wholeWord: word, caseSensitive: cs)
        return (try? p.apply(to: text)) ?? "<error>"
    }

    runner.test("whole word leaves identifiers that merely contain the query") {
        runner.expect(replaced("foo foobar food foo()", "foo", "bar", word: true), equals: "bar foobar food bar()", "only the standalone word")
        runner.expect(replaced("foo foobar food", "foo", "bar", word: false), equals: "bar barbar bard", "without the flag substrings go too")
    }

    runner.test("whole word works for a query that starts or ends with a symbol") {
        runner.expect(replaced("@foo x@foo", "@foo", "@bar", word: true), equals: "@bar x@foo", "no word boundary before @ is fine, a word char before it is not")
    }

    runner.test("a literal query is not a pattern") {
        runner.expect(replaced("a.b axb", "a.b", "Z"), equals: "Z axb", "the dot is a dot")
        runner.expect(replaced("price", "price", "$1"), equals: "$1", "a $ in the replacement stays a $")
    }

    runner.test("case follows the Aa toggle") {
        runner.expect(replaced("Foo foo", "foo", "x", cs: true), equals: "Foo x", "case sensitive")
        runner.expect(replaced("Foo foo", "foo", "x", cs: false), equals: "x x", "case insensitive")
    }

    runner.test("regex mode keeps the pattern and the template as typed") {
        runner.expect(replaced("a1 b22", "[a-z](\\d+)", "<$1>", regex: true), equals: "<1> <22>", "capture groups")
        runner.expect(replaced("a1 xa1", "[a-z]\\d", "Q", regex: true, word: true), equals: "Q xa1", "whole word wraps a regex too")
    }

    runner.test("an invalid regex throws instead of rewriting") {
        let p = ReplacePattern.make(query: "(", replacement: "x", useRegex: true, wholeWord: false, caseSensitive: true)
        var threw = false
        do { _ = try p.apply(to: "(") } catch { threw = true }
        runner.expect(threw, "no silent no-op that looks like success")
    }
}

// MARK: - Files tree keyboard navigation (audit L2)

runner.suite("file-tree-navigation") {
    // /p/src (open) { a.swift, ui (open) { v.swift } , b.swift }, /p/z.txt
    let tree = [
        FileNode(name: "src", path: "/p/src", type: "dir", children: [
            FileNode(name: "a.swift", path: "/p/src/a.swift", type: "file", children: nil),
            FileNode(name: "ui", path: "/p/src/ui", type: "dir", children: [
                FileNode(name: "v.swift", path: "/p/src/ui/v.swift", type: "file", children: nil),
            ]),
        ]),
        FileNode(name: "z.txt", path: "/p/z.txt", type: "file", children: nil),
    ]
    let open: Set<String> = ["/p/src", "/p/src/ui"]
    let rows = flattenFileTree(tree, expanded: open)
    // rows: src, a.swift, ui, v.swift, z.txt
    func nav(_ sel: String?, _ key: FileTreeKey, _ r: [FileTreeDisplayRow] = rows) -> FileTreeNavigation {
        fileTreeNavigate(rows: r, selectedPath: sel, key: key)
    }

    runner.test("down and up walk the visible rows and stop at the ends") {
        runner.expect(nav("/p/src", .down), equals: .select("/p/src/a.swift"), "down from a folder enters its first child row")
        runner.expect(nav("/p/src/ui/v.swift", .down), equals: .select("/p/z.txt"), "down leaves a folder to the next row")
        runner.expect(nav("/p/z.txt", .down), equals: .none, "no row past the last")
        runner.expect(nav("/p/z.txt", .up), equals: .select("/p/src/ui/v.swift"), "up")
        runner.expect(nav("/p/src", .up), equals: .none, "no row above the first")
    }

    runner.test("with nothing selected, down picks the first row and up the last") {
        runner.expect(nav(nil, .down), equals: .select("/p/src"), "first")
        runner.expect(nav(nil, .up), equals: .select("/p/z.txt"), "last")
        runner.expect(nav("/gone", .down), equals: .select("/p/src"), "a selection no longer listed is treated as none")
    }

    runner.test("right opens a closed folder, then steps into it") {
        let closed = flattenFileTree(tree, expanded: [])
        runner.expect(nav("/p/src", .right, closed), equals: .expand("/p/src"), "closed folder opens")
        runner.expect(nav("/p/src", .right), equals: .select("/p/src/a.swift"), "open folder: into the first child")
        runner.expect(nav("/p/z.txt", .right), equals: .none, "a file has nothing to open")
    }

    runner.test("left closes an open folder, otherwise climbs to the parent") {
        runner.expect(nav("/p/src/ui", .left), equals: .collapse("/p/src/ui"), "open folder closes")
        runner.expect(nav("/p/src/ui/v.swift", .left), equals: .select("/p/src/ui"), "a file climbs to its folder")
        runner.expect(nav("/p/src/a.swift", .left), equals: .select("/p/src"), "and so does its sibling")
        runner.expect(nav("/p/z.txt", .left), equals: .none, "a root-level file has no parent")
    }

    runner.test("home and end jump to the ends") {
        runner.expect(nav("/p/src/a.swift", .home), equals: .select("/p/src"), "home")
        runner.expect(nav("/p/src/a.swift", .end), equals: .select("/p/z.txt"), "end")
        runner.expect(nav(nil, .down, []), equals: .none, "an empty tree has nowhere to go")
    }
}

// MARK: - Return in the composer, mid-IME (audit C1)

runner.suite("composer-return") {
    func d(_ code: UInt16 = 36, shift: Bool = false, option: Bool = false, marked: Bool = false) -> ComposerReturn {
        ComposerReturn.decide(keyCode: code, shift: shift, option: option, hasMarkedText: marked)
    }

    runner.test("Return submits, Shift/Option+Return is a newline") {
        runner.expect(d(), equals: .submit, "plain Return")
        runner.expect(d(shift: true), equals: .newline, "Shift+Return")
        runner.expect(d(option: true), equals: .newline, "Option+Return")
    }

    runner.test("Return while an input method is composing belongs to the input method") {
        // Confirming a CJK / accent composition must not send a half-typed message.
        runner.expect(d(marked: true), equals: .deferToInputMethod, "composition in progress")
        runner.expect(d(shift: true, marked: true), equals: .deferToInputMethod, "even with Shift held")
    }

    runner.test("other keys are not Return") {
        runner.expect(d(0), equals: .notReturn, "a letter")
        runner.expect(d(0, marked: true), equals: .notReturn, "a letter mid-composition goes to the input method on its own")
    }

    runner.test("an editor in front of a consent button never submits on Return (ADR-0128)") {
        let noSubmit = ComposerReturn.decide(keyCode: 36, shift: false, option: false, hasMarkedText: false, returnSubmits: false)
        runner.expect(noSubmit, equals: .newline, "plain Return is a newline")
        runner.expect(ComposerReturn.decide(keyCode: 36, shift: false, option: false, hasMarkedText: true, returnSubmits: false),
                      equals: .deferToInputMethod, "an IME composition still owns Return")
    }
}

// MARK: - New-tab Edit… sheet: narrowing options only (ADR-0128 §5)

runner.suite("new-tab-edit-narrowing") {
    typealias E = SupervisorNewTabEdit

    runner.test("strategy: the proposal and every narrower one, never wider (posture.ts STRATEGY_ORDER)") {
        runner.expect(E.strategies(proposed: "full"), equals: ["full", "auto", "gated"], "from full")
        runner.expect(E.strategies(proposed: "auto"), equals: ["auto", "gated"], "auto never offers full")
        runner.expect(E.strategies(proposed: "gated"), equals: ["gated"], "nothing narrower than gated")
        runner.expect(E.strategies(proposed: ""), equals: [], "unknown: nothing offered")
    }

    runner.test("mode: Agent narrows to Plan or Ask; Plan and Ask stay put (judged by the advisor's price)") {
        runner.expect(E.modes(proposed: "agent"), equals: ["agent", "plan", "ask"], "from agent")
        runner.expect(E.modes(proposed: "plan"), equals: ["plan"], "plan never offers agent or ask")
        runner.expect(E.modes(proposed: "ask"), equals: ["ask"], "ask never offers agent or plan")
    }

    runner.test("effort: the proposal and lower; unknown offers nothing") {
        runner.expect(E.efforts(proposed: "high"), equals: ["high", "medium", "low"], "from high")
        runner.expect(E.efforts(proposed: "max"), equals: ["max", "xhigh", "high", "medium", "low"], "from max")
        runner.expect(E.efforts(proposed: "low"), equals: ["low"], "from low")
        runner.expect(E.efforts(proposed: ""), equals: [], "not stated")
    }

    runner.test("delegation: answer-questions → observe → off, only lowered") {
        runner.expect(E.delegations(proposed: "answer-questions"), equals: ["answer-questions", "observe", "off"], "from answer-questions")
        runner.expect(E.delegations(proposed: "observe"), equals: ["observe", "off"], "observe never offers answer-questions")
        runner.expect(E.delegations(proposed: "off"), equals: ["off"], "off stays off")
    }

    runner.test("model: no pricier when priced, no higher tier when unpriced, else only the proposal") {
        let tiered: [E.CatalogModel] = [.init(id: "o", displayName: "O", tier: "opus"), .init(id: "s", displayName: "S", tier: "sonnet"),
                                        .init(id: "h", displayName: "H", tier: "haiku"), .init(id: "x", displayName: "X", tier: "other")]
        runner.expect(E.models(proposed: "o", catalog: tiered).map(\.id), equals: ["o", "s", "h"], "opus offers sonnet and haiku, not an unranked tier")
        runner.expect(E.models(proposed: "s", catalog: tiered).map(\.id), equals: ["s", "h"], "sonnet never offers opus")
        runner.expect(E.models(proposed: "h", catalog: tiered).map(\.id), equals: ["h"], "haiku offers nothing else")
        let priced: [E.CatalogModel] = [.init(id: "a", displayName: "A", tier: "other", promptPrice: 0.00001),
                                        .init(id: "b", displayName: "B", tier: "other", promptPrice: 0.000003),
                                        .init(id: "c", displayName: "C", tier: "other", promptPrice: 0.00002),
                                        .init(id: "u", displayName: "U", tier: "haiku")]
        runner.expect(E.models(proposed: "a", catalog: priced).map(\.id), equals: ["a", "b"], "cheaper only; pricier and unpriced are wider")
        runner.expect(E.models(proposed: "gone", catalog: priced).map(\.id), equals: ["gone"], "a model the catalogue lacks: only itself")
        runner.expect(E.models(proposed: "o", catalog: []).map(\.id), equals: ["o"], "no catalogue yet: only the proposal")
    }

    let item = SupervisorInboxItem(
        id: "i", createdAt: "2026-10-31T10:00:00Z", sessionId: nil, kind: "new-tab",
        escalatedBecause: .init(code: "human-only", label: "Only you can open a tab"),
        rawAct: .init(toolName: "new_session", input: .object(["title": .string(" Retry backoff ")]), summary: "Open a new tab"),
        actions: [],
        newTab: .init(firstMessage: "Do the thing", posture: .init(model: "o", effort: "high", strategy: "full", mode: "agent"),
                      delegation: "answer-questions"))

    runner.test("the proposed fields are read from the card, the title from the server-built raw act") {
        let f = E.Fields(item)
        runner.expect(f.title, equals: "Retry backoff", "title trimmed")
        runner.expect(f.delegation, equals: "answer-questions", "delegation")
        runner.expect(f.strategy, equals: "full", "strategy")
        let bare = SupervisorInboxItem(id: "j", createdAt: "2026-10-31T10:00:00Z", sessionId: nil, kind: "new-tab",
                                       escalatedBecause: .init(code: "human-only", label: "x"), actions: [],
                                       newTab: .init(firstMessage: "m"))
        runner.expect(E.Fields(bare).delegation, equals: "off", "no delegation on the card: the server's default, off")
        runner.expect(E.Fields(bare).mode, equals: "agent", "no mode: agent, as the server reads it")
    }

    runner.test("edits: the first message always, the rest only when changed, posture under the server's keys") {
        let proposed = E.Fields(item)
        let same = E.edits(proposed: proposed, chosen: proposed)
        runner.expect(Set(same.keys), equals: ["firstMessage"], "unchanged: only the first message")
        var c = proposed
        c.firstMessage = "  Do the other thing\n"
        c.title = "Backoff"
        c.delegation = "observe"
        c.strategy = "gated"
        c.mode = "plan"
        c.model = "s"
        c.effort = "low"
        let e = E.edits(proposed: proposed, chosen: c)
        runner.expect(e["firstMessage"] as? String ?? "", equals: "Do the other thing", "trimmed")
        runner.expect(e["title"] as? String ?? "", equals: "Backoff", "title")
        runner.expect(e["delegation"] as? String ?? "", equals: "observe", "delegation")
        let p = e["posture"] as? [String: Any] ?? [:]
        runner.expect(Set(p.keys), equals: ["permissionStrategy", "mode", "model", "thinkingMode"], "patch keys validatePosturePatch accepts")
        runner.expect(p["thinkingMode"] as? String ?? "", equals: "low", "effort is thinkingMode")
    }

    runner.test("sheet size: 70 % of the window, at least the minimum, never past the window, the remembered size wins") {
        let typical = E.sheetSize(window: CGSize(width: 1440, height: 900), remembered: nil)
        runner.expect(typical, equals: CGSize(width: 1008, height: 630), "70 % of 1440×900")
        let narrow = E.sheetSize(window: CGSize(width: 700, height: 500), remembered: nil)
        runner.expect(narrow, equals: E.minSize, "a small window: the minimum")
        let kept = E.sheetSize(window: CGSize(width: 1440, height: 900), remembered: CGSize(width: 800, height: 700))
        runner.expect(kept, equals: CGSize(width: 800, height: 700), "remembered")
        let clamped = E.sheetSize(window: CGSize(width: 1000, height: 700), remembered: CGSize(width: 1400, height: 900))
        runner.expect(clamped, equals: CGSize(width: 960, height: 660), "a remembered size larger than this window is clamped to it")
    }
}

// MARK: - Git status colours meet contrast in both appearances (audit L4)

runner.suite("git-status-palette") {
    let lightSurfaces = ["FFFFFF", "F3F3F3", "F7F7F7", "F0F0F0", "E4E6F1"]  // content, chrome, inset, row-hover, row-selected
    let darkSurfaces = ["1F1F1F", "181818", "262626", "2A2D2E", "37373D"]

    runner.test("the contrast formula agrees with known values") {
        runner.expect(abs(ContrastRatio.ratio("000000", "FFFFFF") - 21.0) < 0.01, "black on white is 21:1")
        runner.expect(abs(ContrastRatio.ratio("FFFFFF", "FFFFFF") - 1.0) < 0.001, "identical is 1:1")
        // The audit's measured figure for the old single-value colour on white.
        runner.expect(abs(ContrastRatio.ratio("6BD18F", "FFFFFF") - 1.88) < 0.02, "old added green on white: 1.88")
    }

    runner.test("every light variant reaches 4.5:1 on every light surface it can sit on") {
        for (name, hex) in [("added", GitStatusPalette.addedLight), ("modified", GitStatusPalette.modifiedLight), ("deleted", GitStatusPalette.deletedLight)] {
            for bg in lightSurfaces {
                let r = ContrastRatio.ratio(hex, bg)
                runner.expect(r >= 4.5, "\(name) \(hex) on #\(bg) is \(String(format: "%.2f", r))")
            }
        }
    }

    runner.test("the dark values are exactly what shipped, and the light ones keep their hue") {
        runner.expect(GitStatusPalette.addedDark, equals: "6BD18F", "added dark unchanged")
        runner.expect(GitStatusPalette.modifiedDark, equals: "E8BD78", "modified dark unchanged")
        runner.expect(GitStatusPalette.deletedDark, equals: "D95440", "deleted dark unchanged")
        for (d, l) in [(GitStatusPalette.addedDark, GitStatusPalette.addedLight), (GitStatusPalette.modifiedDark, GitStatusPalette.modifiedLight), (GitStatusPalette.deletedDark, GitStatusPalette.deletedLight)] {
            runner.expect(abs(ContrastRatio.hue(d) - ContrastRatio.hue(l)) < 4.0, "\(d) -> \(l) stays within 4 degrees of hue")
        }
        // Dark behaviour is not changed by this; deleted is 4.15 on content, as the audit recorded.
        runner.expect(ContrastRatio.ratio(GitStatusPalette.addedDark, darkSurfaces[0]) > 8.0, "dark added stays readable")
    }
}

// MARK: - Highlighted row of a filter list (audit W1)

runner.suite("list-selection") {
    runner.test("the first row is highlighted before any arrow key") {
        runner.expect(ListSelection.effective(nil, count: 5), equals: 0, "default to the row Return would run")
        runner.expect(ListSelection.effective(nil, count: 0), equals: nil, "nothing to select")
    }

    runner.test("a stored index follows the list when the filter narrows") {
        runner.expect(ListSelection.effective(9, count: 3), equals: 2, "clamped to the last row")
        runner.expect(ListSelection.effective(-1, count: 3), equals: 0, "clamped to the first row")
    }

    runner.test("arrows start from the highlighted row and stop at the ends") {
        runner.expect(ListSelection.step(nil, by: 1, count: 4), equals: 1, "first arrow-down moves off row 0, not onto it")
        runner.expect(ListSelection.step(3, by: 1, count: 4), equals: 3, "stops at the bottom")
        runner.expect(ListSelection.step(0, by: -1, count: 4), equals: 0, "stops at the top")
        runner.expect(ListSelection.step(2, by: 1, count: 0), equals: nil, "empty list")
    }
}

// MARK: - Reduce Motion (audit S5, W11, K20)

runner.suite("motion-policy") {
    runner.test("movement stops under Reduce Motion; fades and colour changes stay") {
        runner.expect(MotionPolicy.plays(.movement, reduceMotion: true), equals: false, "slides, scales and expansions are dropped")
        runner.expect(MotionPolicy.plays(.movement, reduceMotion: false), equals: true, "normal motion otherwise")
        runner.expect(MotionPolicy.plays(.fade, reduceMotion: true), equals: true, "a crossfade is the sanctioned alternative")
        runner.expect(MotionPolicy.plays(.fade, reduceMotion: false), equals: true, "and plays normally")
    }
}

// MARK: - PlanParser sectioning (ADR-0068 addendum 5 — what is NOT a step)

runner.suite("plan-parser-sections") {
    // Reduced from the plan that surfaced this (2026-09-12): a Scope list that
    // indexes the work, a NUMBERED Definition of Done separated from its
    // heading by a blank line, and the real steps under `## Steps`, written
    // with bold ordinals. It parsed to eleven steps, none of them work.
    let plan = """
    # Plan — Migrate the writer

    ## Scope

    Three open backlog items:
    - [ ] `migrate-the-service-onto-the-writer` (med, chore) — steps 1–3
      - [x] Add writer.rotateToken(...)
      - [ ] pr-review + commit
    - [ ] `pace-the-retry-endpoint` (med, bug) — step 4

    ## Definition of Done

    1. [ ] `RotateTokenEncryptor.java` no longer exists.
    2. [ ] Operator provision writes `rotation_count=1`.
    3. [ ] `make fast` green.

    ## Steps (vertical slices — each verifiable alone)

    **1. Tracer slice — rotate-confirm on the writer.** TDD.
       - Writer: add `rotateToken(...)`.

    **2. Provision on the writer.** TDD.

    **3. Delete `RotateTokenEncryptor` and close the seam.**

    **4. Retry-failed pacing.** TDD.

    ## Advisor caveats — disposition

    - Caveat 1 folded in.
    """

    runner.test("steps come from the named section, not from Scope or the DoD") {
        let steps = PlanParser.steps(from: plan)
        runner.expect(steps.count, equals: 4, "four real steps, not eleven non-steps")
        runner.expect(steps.first?.content.hasPrefix("Tracer slice") == true,
                      "the first step is the first vertical slice, marker and emphasis stripped")
        runner.expect(!steps.contains { $0.content.contains("no longer exists") },
                      "a Definition-of-Done criterion is never a step")
        runner.expect(!steps.contains { $0.content.contains("backlog items") },
                      "a Scope line that indexes the steps is never a step")
        runner.expect(!steps.contains { $0.content.contains("Caveat 1") },
                      "a section after the steps is not swept in")
    }

    runner.test("a blank line does not end a criteria block") {
        let lines = plan.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let criteria = PlanParser.criteriaLineIndexes(of: lines)
        let text = criteria.map { lines[$0] }
        runner.expect(text.contains { $0.contains("no longer exists") },
                      "the numbered criteria under the heading are excluded")
        runner.expect(text.contains { $0.contains("make fast") }, "including the last one")
    }

    runner.test("a numbered criteria block is excluded exactly like a bulleted one") {
        let bulleted = """
        # Plan — X

        ## Definition of Done
        - [ ] the gate denies the write
        - [ ] tests green

        ## Steps
        1. Do the work
        2. Verify it
        """
        runner.expect(PlanParser.steps(from: bulleted).count, equals: 2,
                      "two steps, criteria excluded as before")
    }

    runner.test("a bold ordinal is a step; bold prose is not") {
        runner.expect(PlanParser.stepText(of: "**1. Tracer slice.** TDD.") != nil,
                      "emphasis before a real marker still reads as a step")
        runner.expect(PlanParser.stepText(of: "**A bold sentence about the plan.**") == nil,
                      "emphasis with no marker behind it stays prose")
        runner.expect(PlanParser.stepText(of: "*italic* text") == nil,
                      "a single star with no gap is not a bullet")
    }

    runner.test("a plan that names no step section parses exactly as before") {
        let plain = """
        # Plan — Y

        1. First thing
        2. Second thing
        3. Third thing
        """
        runner.expect(PlanParser.steps(from: plain).count, equals: 3, "unchanged")
    }

    runner.test("a step heading followed by prose falls back to the whole plan") {
        let prose = """
        # Plan — Z

        1. First thing
        2. Second thing

        ## Steps

        Described above; nothing itemised here.
        """
        runner.expect(PlanParser.steps(from: prose).count, equals: 2,
                      "the fallback keeps a named-but-empty section from emptying the plan")
    }

    runner.test("Milestone headings are step groups, not the step section") {
        let grouped = """
        # Plan — W

        ### Milestone A — first
        1. Do A one
        2. Do A two

        ### Milestone B — second
        3. Do B one
        4. Do B two
        """
        runner.expect(PlanParser.steps(from: grouped).count, equals: 4,
                      "all four steps, not just milestone A's two")
    }

    runner.test("a subheading inside the step section does not cut it short") {
        let nested = """
        # Plan — V

        ## Steps

        ### Part one
        1. Do one

        ### Part two
        2. Do two
        """
        runner.expect(PlanParser.steps(from: nested).count, equals: 2,
                      "the section ends at the next same-or-higher heading")
    }

    runner.test("the renderer writes a checkbox onto a bold-ordinal step") {
        var p = Plan(id: "v", title: "V", text: "## Steps\n\n**1. Do the thing.** TDD.", path: nil,
                     steps: [])
        p.steps = PlanParser.steps(from: p.text)
        p.steps[0].status = "completed"
        let rendered = PlanFile.render(p)
        runner.expect(rendered.contains("**1. [x] Do the thing.** TDD."),
                      "emphasis preserved, checkbox inserted after the marker")
    }
}

// MARK: - PlanSpineWatermark (ADR-0116 — the spine and the tail can be ordered)

runner.suite("plan-spine-watermark") {
    runner.test("a replayed batch newer than the server's watermark wins") {
        runner.expect(
            PlanSpineWatermark.replayIsNewer(
                replayAt: "2026-09-11T17:46:37.881Z", spineAt: "2026-09-11T16:44:44.000Z"),
            "the transcript holds progress the sidecar never joined")
    }

    runner.test("a batch the server has already seen does not re-apply") {
        runner.expect(
            !PlanSpineWatermark.replayIsNewer(
                replayAt: "2026-09-11T17:46:37.881Z", spineAt: "2026-09-11T17:46:42.540Z"),
            "turn-end stamp is at or after every event in the turn")
        runner.expect(
            !PlanSpineWatermark.replayIsNewer(
                replayAt: "2026-09-11T17:46:42.540Z", spineAt: "2026-09-11T17:46:42.540Z"),
            "equal is not newer")
    }

    runner.test("an unprojected spine keeps ADR-0052's guarantee") {
        runner.expect(
            !PlanSpineWatermark.replayIsNewer(replayAt: "2026-09-11T17:46:37.881Z", spineAt: nil),
            "no watermark is no evidence — the stored spine stands")
        runner.expect(
            !PlanSpineWatermark.replayIsNewer(replayAt: "2026-09-11T17:46:37.881Z", spineAt: ""),
            "an empty stamp is treated as absent, not as the epoch")
        runner.expect(
            !PlanSpineWatermark.replayIsNewer(replayAt: nil, spineAt: "2026-09-11T16:44:44.000Z"),
            "a tail with no TodoWrite has nothing to layer")
    }
}

// MARK: - context-baseline-notice (ADR-0118)
//
// A fresh agri-saas-platform tab started at 71 % of its 200K window and died
// thrashing with nothing on screen to say why. The sidecar now measures every
// turn's fixed load; above half the window the chat shows one quiet row
// naming what fills it. Below that, nothing — the row is a warning, not a meter.

runner.suite("context-baseline-notice") {
    runner.test("no row at or below half the window") {
        let json = #"{"type":"system","subtype":"marvin.context.baseline","totalTokens":100000,"maxTokens":200000,"share":0.5,"used":[{"name":"System prompt","tokens":90000}]}"#
        runner.expect(ContextBaselineNotice.text(cliEventData: Data(json.utf8)) == nil, "50 % is not a warning")
    }

    runner.test("above half: names the load and the two largest parts") {
        let json = #"{"type":"system","subtype":"marvin.context.baseline","totalTokens":142596,"maxTokens":200000,"share":0.71298,"used":[{"name":"System prompt","tokens":93295},{"name":"Messages","tokens":26238},{"name":"Skills","tokens":9934}]}"#
        let text = ContextBaselineNotice.text(cliEventData: Data(json.utf8)) ?? ""
        runner.expect(text.contains("71 %"), "share shown: \(text)")
        runner.expect(text.contains("143K of 200K"), "tokens shown: \(text)")
        runner.expect(text.contains("System prompt 93K"), "largest part named: \(text)")
        runner.expect(text.contains("Messages 26K"), "second part named: \(text)")
        runner.expect(!text.contains("Skills"), "only the two largest: \(text)")
    }

    runner.test("other system events and malformed payloads give no row") {
        runner.expect(ContextBaselineNotice.text(cliEventData: Data(#"{"type":"system","subtype":"init"}"#.utf8)) == nil, "init")
        runner.expect(ContextBaselineNotice.text(cliEventData: Data("not json".utf8)) == nil, "garbage")
    }
}

// MARK: - sidebar-collapse-latch (2026-09-22)
//
// User: "left side pane … is not visible anymore. I can't see any details." —
// rail drawn, every tab blank. The collapse decision is written one run-loop
// turn after the measurement (ADR-0062 addendum 5), and the deferred write
// reused the width captured AT MEASUREMENT. At launch the pane measured 45 pt
// (rail only) and then 471 pt before the write landed: the 471 measurement
// scheduled nothing (state had not changed yet), the stale 45 then collapsed
// the pane, and a width that never changes again never un-collapses it.

runner.suite("sidebar-collapse-latch") {
    runner.test("a full-width measurement arriving before the deferred write wins") {
        let latch = SidebarCollapseLatch()
        runner.expect(latch.record(45, collapsed: false), "narrow schedules a decision")
        runner.expect(!latch.record(471, collapsed: false), "full width needs no change of its own")
        runner.expect(!latch.resolve(collapsed: false), "the deferred write uses 471, so it does not collapse")
    }

    runner.test("a genuine narrow drag still collapses, and widening expands again") {
        let latch = SidebarCollapseLatch()
        runner.expect(latch.record(100, collapsed: false), "drag narrow")
        runner.expect(latch.resolve(collapsed: false), "collapses")
        runner.expect(latch.record(400, collapsed: true), "drag wide")
        runner.expect(!latch.resolve(collapsed: true), "expands")
    }

    runner.test("an unmeasured layout gets no vote") {
        let latch = SidebarCollapseLatch()
        runner.expect(!latch.record(0, collapsed: false), "zero width schedules nothing")
        runner.expect(!latch.resolve(collapsed: false), "and resolves to the current state")
    }
}

// 2026-09-28 — the transcript froze because a prose view answered SwiftUI's
// minimum and maximum width probes with a made-up 400 pt (see TextSizingPolicy).
runner.suite("text-sizing-policy") {
    runner.test("ideal and maximum probes report the natural single-line width") {
        runner.expect(TextSizingPolicy.width(proposal: nil, naturalWidth: 620), equals: 620, "ideal = natural")
        runner.expect(TextSizingPolicy.width(proposal: .infinity, naturalWidth: 620), equals: 620, "max = natural, not 400")
    }

    runner.test("the minimum probe is zero, never wider than a real placement") {
        runner.expect(TextSizingPolicy.width(proposal: 0, naturalWidth: 620), equals: 0, "min = 0, not 400")
        runner.expect(TextSizingPolicy.width(proposal: 0, naturalWidth: 620) <= TextSizingPolicy.width(proposal: 300, naturalWidth: 620),
                      "min never exceeds a real narrow width")
        runner.expect(TextSizingPolicy.measuringWidth(reported: 0, naturalWidth: 620), equals: 620,
                      "a min probe is measured as one line, not typeset at zero width")
    }

    runner.test("a real width is filled, and every answer is consistent across probes") {
        runner.expect(TextSizingPolicy.width(proposal: 1190, naturalWidth: 620), equals: 1190, "fills a real width")
        runner.expect(TextSizingPolicy.width(proposal: 300, naturalWidth: 620), equals: 300, "wraps at a narrow real width")
        let minW = TextSizingPolicy.width(proposal: 0, naturalWidth: 620)
        let maxW = TextSizingPolicy.width(proposal: .infinity, naturalWidth: 620)
        runner.expect(minW <= maxW, "min <= max, so the stack sees a well-formed flexibility range")
    }
}

// 2026-10-01 crash report: "Show full log" set the render window to Int.max,
// then "Show 200 earlier lines" added 200 — arithmetic overflow, SIGTRAP.
runner.suite("history-window") {
    runner.test("widening the full-log window stays at full, never overflows") {
        runner.expect(HistoryWindow.widened(HistoryWindow.full, by: 200), equals: HistoryWindow.full, "full + page = full")
        runner.expect(HistoryWindow.widened(Int.max - 10, by: 200), equals: Int.max, "near the top saturates")
        runner.expect(HistoryWindow.widened(200, by: 200), equals: 400, "an ordinary page adds")
    }
    runner.test("a full window has nothing earlier to page from disk") {
        runner.expect(HistoryWindow.isFull(HistoryWindow.full), "Int.max is the full log")
        runner.expect(!HistoryWindow.isFull(400), "a page window is not")
    }
}

// Agent SDK 0.3.283 / 0.3.286 — warnings and hook feedback arrive as
// `system/informational`, plugin load failures as `system/init.plugin_errors`.
// The chat dropped every system event, so both were invisible.
runner.suite("system-notice") {
    func ev(_ json: String) -> Data { Data(json.utf8) }
    runner.test("informational at notice level and above renders; info does not") {
        runner.expect(SystemNotice.text(cliEventData: ev(#"{"type":"system","subtype":"informational","level":"warning","content":"Hook blocked the prompt"}"#)),
                      equals: "⚠ Hook blocked the prompt", "warning is prefixed")
        runner.expect(SystemNotice.text(cliEventData: ev(#"{"type":"system","subtype":"informational","level":"notice","content":"Compacted"}"#)),
                      equals: "Compacted", "notice renders plain")
        runner.expect(SystemNotice.text(cliEventData: ev(#"{"type":"system","subtype":"informational","level":"info","content":"verbose"}"#)) == nil,
                      "info is transcript-only per the SDK")
        runner.expect(SystemNotice.text(cliEventData: ev(#"{"type":"system","subtype":"informational","level":"warning","content":"  "}"#)) == nil,
                      "empty content renders nothing")
    }
    runner.test("plugin load errors on init name the plugin and the reason") {
        let t = SystemNotice.text(cliEventData: ev(#"{"type":"system","subtype":"init","plugin_errors":[{"plugin":"inline[2]","type":"path-not-found","message":"no such dir","path":"/x/plugins-stage/grafana"},{"plugin":"seo@m","type":"generic-error","message":"bad manifest"}]}"#))
        runner.expect(t, equals: "⚠ 2 plugins did not load — grafana: no such dir; seo@m: bad manifest", "path's last segment names an unnamed entry")
        runner.expect(SystemNotice.text(cliEventData: ev(#"{"type":"system","subtype":"init"}"#)) == nil, "a clean init renders nothing")
    }
    runner.test("other events render nothing") {
        runner.expect(SystemNotice.text(cliEventData: ev(#"{"type":"system","subtype":"compact_boundary"}"#)) == nil, "other subtype")
        runner.expect(SystemNotice.text(cliEventData: ev(#"{"type":"assistant"}"#)) == nil, "not system")
    }
}

// MARK: - plan-decision (2026-10-02 — a scope-met handoff is not a question)

runner.suite("plan-decision") {
    runner.test("a scope-met handoff never reads as a pending decision") {
        let done = "**Scope met:** the slice is converted. Anything else, or should I stop?\n\n<!-- marvin:scope-met -->"
        runner.expect(!PlanDecision.isAsking(done), "the marker means the turn is finished")
        runner.expect(!PlanDecision.isAsking("Scope met: done. Anything else, or should I stop?"),
                      "the mandated closing sentence alone is not a question")
    }
    runner.test("a real choice still reads as a decision") {
        runner.expect(PlanDecision.isAsking("Two options: (a) rename, (b) keep. Which option do you want?"),
                      "options plus a question")
        runner.expect(PlanDecision.isAsking("Should I drop the orphan schema, or repair it?"), "a direct ask")
        runner.expect(PlanDecision.isAsking("Done with step 2. Anything else, or should I stop? Also: should I rename the ADR to 0501?"),
                      "a real question next to the closing sentence still counts")
    }
    runner.test("plain text without a question is not a decision") {
        runner.expect(!PlanDecision.isAsking("I recommend option A and will proceed."), "no question mark")
    }
}

runner.suite("server-refusal-text") {
    runner.test("a worktree-failed body reads as the server's own sentence plus the hint") {
        let body = #"{"error":"worktree could not be created: not enough free disk space for a worktree: 2.1 GB free, at least 10.0 GB required","code":"worktree-failed","reason":"x","hint":"Free some disk space and send again, or open a shared-checkout chat instead."}"#
        let text = ServerRefusalText.worktreeFailure(fromBody: body)
        runner.expect(text?.hasPrefix("worktree could not be created: not enough free disk space") == true, "leads with the reason")
        runner.expect(text?.hasSuffix("open a shared-checkout chat instead.") == true, "ends with the way out")
    }
    runner.test("without a hint the error stands alone") {
        runner.expect(ServerRefusalText.worktreeFailure(fromBody: #"{"error":"worktree could not be created: boom","code":"worktree-failed"}"#), equals: "worktree could not be created: boom", "error only")
    }
    runner.test("every other failure is left to the caller") {
        runner.expect(ServerRefusalText.worktreeFailure(fromBody: #"{"error":"busy","code":"worktree-missing"}"#) == nil, "another code")
        runner.expect(ServerRefusalText.worktreeFailure(fromBody: #"{"error":"busy"}"#) == nil, "no code")
        runner.expect(ServerRefusalText.worktreeFailure(fromBody: "not json") == nil, "not JSON")
        runner.expect(ServerRefusalText.worktreeFailure(fromBody: nil) == nil, "no body")
        runner.expect(ServerRefusalText.worktreeFailure(fromBody: #"{"error":"","code":"worktree-failed"}"#) == nil, "empty error")
    }
}

// MARK: - Supervisor (ADR-0127 milestone 6)

private func supStatus(mode: String = "shadow", run: String = "idle", health: String = "ok",
                       autonomy: [String: String] = [:], pause: SupervisorStatus.Pause? = nil,
                       currentWake: SupervisorStatus.Wake? = nil, queued: Int = 0,
                       lastWake: SupervisorStatus.LastWake? = SupervisorStatus.LastWake(at: "2026-10-30T13:58:00Z", outcome: "ok"),
                       watched: Int = 4, open: Int = 0, spent: Double = 3.2, cap: Double = 10,
                       level: String = "ok") -> SupervisorStatus {
    SupervisorStatus(revision: 7, mode: mode, autonomy: autonomy, run: run, pause: pause, currentWake: currentWake,
                     queuedEvents: queued, lastWake: lastWake, health: health, watchedTabs: watched,
                     openEscalations: open,
                     budget: .init(capUsd: cap, spentUsd: spent, resetsAt: "2026-10-31T00:00:00Z", level: level))
}

private let supNow = SessionLedger.parseISO("2026-10-30T14:00:00Z")!
private let supUTC = TimeZone(identifier: "UTC")!

runner.suite("supervisor-wire-decode") {
    runner.test("status envelope decodes the brief §10.1 object") {
        let json = #"{"state":{},"status":{"projectId":"p","revision":3,"mode":"shadow","autonomy":{"questions":"autonomous","nudges":"shadow","posture":"shadow","confirms":"shadow"},"run":"idle","pause":null,"currentWake":null,"queuedEvents":2,"lastWake":{"wakeId":"w1","at":"2026-10-30T13:00:00Z","outcome":"ok"},"health":"ok","healthSince":"x","watchedTabs":4,"openEscalations":1,"budget":{"capUsd":10,"spentUsd":3.2,"spentOwnUsd":1,"spentTabsUsd":2.2,"resetsAt":"2026-10-31T00:00:00Z","level":"ok"},"charter":{"text":"ship","updatedAt":null},"model":{"role":"supervisor","resolved":"claude-sonnet-5-5","label":"Sonnet 5.5"},"stats":{"questions":{"proposals":16,"agreed":15,"agreedBlind":14,"agreementRate":0.94,"humanOnlyProposedAsAct":0,"heuristicMisses":0}},"suggestedBar":{"minProposals":20,"minAgreement":0.9},"confirmsEligible":false,"caps":{"maxActionsPerWake":3}}}"#
        let s = SupervisorStatus.decodeEnvelope(Data(json.utf8))
        runner.expect(s?.revision, equals: 3, "revision")
        runner.expect(s?.autonomousCategories ?? [], equals: ["questions"], "autonomous categories in brief order")
        runner.expect(s?.budget.level, equals: "ok", "budget level")
        runner.expect(s?.stats?["questions"]?.agreementRate, equals: 0.94, "stats")
        runner.expect(s?.personality, equals: nil, "an older sidecar sends no personality")
        let withVoice = json.replacingOccurrences(of: #""confirmsEligible":false"#, with: #""confirmsEligible":false,"personality":"neutral""#)
        runner.expect(SupervisorStatus.decodeEnvelope(Data(withVoice.utf8))?.personality, equals: "neutral", "personality")
        runner.expect(SupervisorStatus.personalities.map(\.id), equals: ["ultron", "marvin", "neutral"], "the picker offers the sidecar's three, Ultron first")
    }
    runner.test("inbox items decode with server actions, raw act and display grounds") {
        let json = #"{"items":[{"id":"i1","revision":2,"createdAt":"2026-10-30T13:59:00Z","wakeId":"w","sessionId":"s1","tabTitle":"fix-flags","ledgerId":"l1","kind":"integration","escalatedBecause":{"code":"human-only","label":"Only you can push","rule":"§4.1 push"},"heuristic":null,"rawAct":{"toolName":"Bash","input":{"command":"git push origin marvin/tab/fix-flags"},"digest":"abc","summary":"git push origin marvin/tab/fix-flags","outward":true,"destructive":false},"preview":null,"question":null,"linkedConfirm":{"sessionId":"s1","turnId":"t","toolUseId":"tu","raisingRule":"supervisor-touched"},"recommendation":{"actionId":"deny","text":"Not in the plan."},"grounds":[{"kind":"plan-step","ref":"plan:[3]","tree":"main","label":"Step 3 keeps it local","provenance":"strong","resolved":true,"excerpt":null,"openTarget":null}],"actions":[{"id":"deny","label":"Deny","role":"refuse","recommended":true,"requiresExpanded":false},{"id":"allow","label":"Allow push","role":"consent","recommended":false,"requiresExpanded":true}],"newTab":null,"postureChange":null,"guardrail":null,"modeAtCreation":"shadow","state":"open","resolvedBy":null,"resolvedAt":null,"burstRank":0}]}"#
        let items = SupervisorInboxItem.decodeList(Data(json.utf8)) ?? []
        runner.expect(items.count, equals: 1, "one item")
        runner.expect(items.first?.rawAct?.outward, equals: true, "outward")
        runner.expect(items.first?.rawAct?.input?.prettyText.contains("git push"), equals: true, "input kept verbatim")
        runner.expect(items.first?.strongGroundCount, equals: 1, "strong grounds")
        runner.expect(items.first?.grounds.first?.citation, equals: "plan [3]", "plan citation")
        runner.expect(items.first?.actions.map(\.label) ?? [], equals: ["Deny", "Allow push"], "server act labels")
    }
    runner.test("a raw stored ground reads unresolved as not resolved and weak") {
        let g = SupervisorGround(kind: "file", ref: "file:src/a.ts:42", provenance: "unresolved")
        runner.expect(g.isResolved, equals: false, "unresolved")
        runner.expect(g.isStrong, equals: false, "not strong")
        runner.expect(g.citation, equals: "src/a.ts:42", "file citation")
    }
    runner.test("ledger page decodes `id` as lineId and keeps seq as identity") {
        let json = #"{"entries":[{"seq":12,"id":"L12","at":"2026-10-30T13:00:00Z","wakeId":null,"actor":"supervisor","sessionId":"s1","tabTitle":"fix-flags","verb":"answer","decision":"propose","mode":"shadow","argDigest":"d","argSummary":"Option B","reason":{"code":"grounded","text":"plan step 3"},"grounds":[],"pairing":{"actualAnswer":["Option B"],"answeredBy":"user","agreement":"agree","proposalSeenBeforeAnswer":false},"inboxItemId":null,"costUsd":null}],"hasMore":true,"nextBefore":12,"todayCount":38}"#
        let page = try? JSONDecoder().decode(SupervisorLedgerPage.self, from: Data(json.utf8))
        runner.expect(page?.entries.first?.id, equals: 12, "seq identity")
        runner.expect(page?.entries.first?.lineId, equals: "L12", "line id")
        runner.expect(page?.todayCount, equals: 38, "today count")
    }
    runner.test("feed events: supervisor.* decode; unknown names do not") {
        runner.expect(SupervisorFeedEvent.decode(name: "supervisor.state", data: Data(#"{"projectId":"p","revision":9,"mode":"shadow","paused":false}"#.utf8)), equals: .state(revision: 9, mode: "shadow"), "state")
        runner.expect(SupervisorFeedEvent.decode(name: "supervisor.inbox", data: Data(#"{"projectId":"p","change":"resolved","id":"i1","revision":3,"sessionId":"s1","kind":"confirm","state":"resolved","resolvedBy":"tab"}"#.utf8)), equals: .inbox(change: "resolved", id: "i1", sessionId: "s1", state: "resolved", resolvedBy: "tab"), "inbox")
        runner.expect(SupervisorFeedEvent.decode(name: "turn.ended", data: Data("{}".utf8)) == nil, "not ours")
    }
    runner.test("confirm.resolved carries answeredBy through the session feed") {
        let e = SessionFeedEvent.decode(name: "confirm.resolved", data: Data(#"{"marvinSessionId":"s1","projectId":"p","turnId":"t","toolUseId":"q1","decision":"allow","answeredBy":"supervisor","ledgerId":"L1"}"#.utf8))
        runner.expect(e, equals: .confirmResolved(sessionId: "s1", turnId: "t", toolUseId: "q1", answeredBy: "supervisor", decision: "allow"), "answeredBy decoded")
    }
    runner.test("session.posture announces an API-set posture by revision") {
        runner.expect(SessionFeedEvent.decode(name: "session.posture", data: Data(#"{"marvinSessionId":"s1","projectId":"p","postureRevision":4,"postureSource":"user"}"#.utf8)),
                      equals: .posture(sessionId: "s1", revision: 4, source: "user"), "decoded")
    }
    runner.test("the watch row's supervisor and proposal decode; an unknown level reads off") {
        let json = #"{"rows":[{"marvinSessionId":"s1","state":"awaiting-you","pending":[{"turnId":"t","toolUseId":"q1","toolName":"AskUserQuestion","since":"x","userOnly":false,"supervisorProposal":{"ledgerId":"L1","actionId":"answer","grounds":[]},"proposalRevealed":false}],"supervisor":{"delegation":"answer-questions","sharedCheckout":false,"touchedTurn":null,"waitingOnOwn":null,"stoppedByUser":false,"lastActAt":null,"openEscalations":2},"postureRevision":3,"postureSource":"supervisor","posture":{"permissionStrategy":"gated","mode":"plan"}},{"marvinSessionId":"s2","state":"idle","supervisor":{"delegation":"answer-everything"}}]}"#
        let rows = SessionWatchRowWire.decodeSnapshot(Data(json.utf8)) ?? []
        runner.expect(rows.count, equals: 2, "both rows decode")
        runner.expect(rows.first?.supervisor?.delegation, equals: .answerQuestions, "delegation")
        runner.expect(rows.first?.supervisor?.openEscalations, equals: 2, "escalations")
        runner.expect(rows.first?.pending?.first?.supervisorProposal?.ledgerId, equals: "L1", "blind proposal")
        runner.expect(rows.first?.pending?.first?.proposalRevealed, equals: false, "not revealed")
        runner.expect(rows.first?.postureRevision, equals: 3, "posture revision")
        runner.expect(rows.first?.postureSource, equals: "supervisor", "posture source")
        runner.expect(rows.last?.supervisor?.delegation, equals: .off, "unknown level → off")
    }
}

runner.suite("supervisor-strip") {
    runner.test("off, and no status yet") {
        let off = SupervisorStrip.make(status: supStatus(mode: "off"), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(off.state, equals: .off, "off")
        runner.expect(SupervisorStrip.make(status: nil, feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC).state, equals: .off, "no status reads off")
    }
    runner.test("shadow idle: budget first, then watching and last wake") {
        let m = SupervisorStrip.make(status: supStatus(), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(m.state, equals: .shadow, "shadow")
        runner.expect(m.modeLabel, equals: "Shadow", "label")
        runner.expect(m.detail, equals: "$3.20 / $10 · watching 4 · nothing for you · woke 2m ago", "line 2")
        runner.expect(m.showKill, equals: false, "no kill when idle")
        runner.expect(m.primary, equals: .pause, "pause")
        runner.expect(m.meter?.fraction, equals: 0.32, "meter fraction")
        runner.expect(m.meterAccessibilityValue, equals: "32 percent of daily cap", "meter value")
        runner.expect(m.accessibilityValue, equals: "Shadow. Watching 4 tabs. 3 dollars 20 of 10 dollars today. Last woke 2 minutes ago.", "strip value")
    }
    runner.test("a burst names the count on line 1") {
        let m = SupervisorStrip.make(status: supStatus(open: 12), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(m.modeLabel, equals: "Shadow · 12 waiting", "count")
        runner.expect(m.detail, equals: "$3.20 / $10 · watching 4 · woke 2m ago", "line 2 without nothing-for-you")
    }
    runner.test("waking shows Kill; autonomous counts categories") {
        let w = SupervisorStrip.make(status: supStatus(run: "waking", currentWake: .init(wakeId: "w", itemCount: 3)), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(w.state, equals: .waking, "waking")
        runner.expect(w.modeLabel, equals: "Waking · 3 items", "label")
        runner.expect(w.showKill, equals: true, "kill chip")
        let a = SupervisorStrip.make(status: supStatus(mode: "autonomous", autonomy: ["questions": "autonomous", "nudges": "autonomous", "posture": "shadow", "confirms": "shadow"]), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(a.modeLabel, equals: "Autonomous · 2 of 4", "autonomous label")
        runner.expect(a.help, equals: "Autonomous: questions, nudges", "tooltip lists them")
    }
    runner.test("paused by user, killed, breaker") {
        let u = SupervisorStrip.make(status: supStatus(run: "paused", pause: .init(reason: "user", at: "2026-10-30T14:02:00Z"), queued: 3), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(u.state, equals: .pausedByUser, "user pause")
        runner.expect(u.detail, equals: "paused by you 14:02 · 3 events queued", "detail")
        runner.expect(u.primary, equals: .resume(enabled: true), "resume")
        let k = SupervisorStrip.make(status: supStatus(run: "paused", pause: .init(reason: "kill", at: "2026-10-30T14:02:00Z", detail: "aborted a wake with 2 items")), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(k.state, equals: .killed, "killed")
        runner.expect(k.modeLabel, equals: "Paused — wake aborted", "kill label")
        runner.expect(k.detail, equals: "Kill at 14:02 aborted a wake with 2 items", "kill detail")
        let b = SupervisorStrip.make(status: supStatus(run: "paused", pause: .init(reason: "breaker", detail: "3 failed wakes in 10 minutes")), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(b.state, equals: .pausedByFault("breaker"), "breaker")
        runner.expect(b.modeLabel, equals: "Paused — breaker", "breaker label")
        runner.expect(b.tone, equals: .warning, "warning tone carries a glyph")
        runner.expect(b.glyph, equals: "exclamationmark.triangle.fill", "glyph")
        let r = SupervisorStrip.make(status: supStatus(run: "paused", pause: .init(reason: "refusals")), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(r.modeLabel, equals: "Paused — 3 refused calls", "refusals label")
    }
    runner.test("over budget: red meter, raise cap, resume disabled until the cap is above spend") {
        let m = SupervisorStrip.make(status: supStatus(run: "paused", pause: .init(reason: "budget"), spent: 10, cap: 10, level: "reached"), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(m.state, equals: .overBudget, "over budget")
        runner.expect(m.modeLabel, equals: "Paused — daily cap", "label")
        runner.expect(m.detail, equals: "$10.00 / $10 · resets 00:00", "detail")
        runner.expect(m.primary, equals: .resume(enabled: false), "resume disabled")
        runner.expect(m.meter?.level, equals: "reached", "meter level")
        let raised = SupervisorStrip.make(status: supStatus(run: "paused", pause: .init(reason: "budget"), spent: 10, cap: 15, level: "near"), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(raised.primary, equals: .resume(enabled: true), "resume once raised")
    }
    runner.test("near budget keeps the state and colours the meter") {
        let m = SupervisorStrip.make(status: supStatus(spent: 8.4, level: "near"), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(m.state, equals: .shadow, "still shadow")
        runner.expect(m.meter?.level, equals: "near", "near")
    }
    runner.test("stale and failed come from the server's health") {
        let s = SupervisorStrip.make(status: supStatus(health: "stale", queued: 5, lastWake: .init(at: "2026-10-30T13:46:00Z", outcome: "ok")), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(s.state, equals: .stale, "stale")
        runner.expect(s.modeLabel, equals: "Not waking", "label")
        runner.expect(s.detail, equals: "last woke 14m ago · 5 events queued", "detail")
        runner.expect(s.primary, equals: .restart, "restart")
        let f = SupervisorStrip.make(status: supStatus(health: "failed", lastWake: .init(at: "2026-10-30T13:59:00Z", outcome: "failed", error: .init(message: "Wake failed: model overloaded", detail: "529 Overloaded"))), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(f.state, equals: .failed, "failed")
        runner.expect(f.glyph, equals: "xmark.octagon.fill", "failed glyph")
        runner.expect(f.failure?.headline, equals: "Wake failed: model overloaded", "error headline")
        runner.expect(f.primary, equals: .retry, "retry")
    }
    runner.test("disconnected hides numbers; Pause and Kill stay enabled") {
        let m = SupervisorStrip.make(status: supStatus(run: "waking"), feedConnected: false, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(m.state, equals: .disconnected, "disconnected")
        runner.expect(m.detail, equals: "status unknown — reconnecting", "no stale numbers")
        runner.expect(m.meter == nil, "meter hidden")
        runner.expect(m.controlsEnabled, equals: true, "pause/kill enabled")
        runner.expect(m.itemsEnabled, equals: false, "items disabled")
    }
    runner.test("token unavailable wins over everything") {
        let m = SupervisorStrip.make(status: nil, feedConnected: true, tokenError: "/tmp/x/supervisor/token", now: supNow, timeZone: supUTC)
        runner.expect(m.state, equals: .tokenUnavailable, "token")
        runner.expect(m.modeLabel, equals: "Can't control supervisor", "label")
        runner.expect(m.failure?.headline, equals: "MARVIN couldn't read the supervisor token", "notice")
        runner.expect(m.failure?.detail, equals: "/tmp/x/supervisor/token", "path")
        runner.expect(m.itemsEnabled, equals: false, "items read-only")
    }
    runner.test("state announcements are worded, not 'warning'") {
        let a = SupervisorStrip.make(status: supStatus(), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        let b = SupervisorStrip.make(status: supStatus(run: "paused", pause: .init(reason: "budget"), spent: 10, cap: 10, level: "reached"), feedConnected: true, tokenError: nil, now: supNow, timeZone: supUTC)
        runner.expect(SupervisorStrip.announcement(from: a.state, to: b.state), equals: "Supervisor paused: daily cap reached", "budget")
        runner.expect(SupervisorStrip.announcement(from: a.state, to: .failed), equals: "Supervisor wake failed", "failed")
        runner.expect(SupervisorStrip.announcement(from: a.state, to: a.state) == nil, "no change, no announcement")
    }
}

private func supItem(_ id: String, session: String?, at: String, kind: String = "confirm", rank: Int = 0,
                     title: String? = nil, actions: [SupervisorInboxItem.Action] = []) -> SupervisorInboxItem {
    SupervisorInboxItem(id: id, createdAt: at, sessionId: session, tabTitle: title, kind: kind,
                        escalatedBecause: .init(code: "human-only", label: "Only you can push"),
                        actions: actions, burstRank: rank)
}

runner.suite("supervisor-inbox-layout") {
    runner.test("per tab the oldest is a card and the rest collapse to +N more") {
        let items = [
            supItem("b", session: "s1", at: "2026-10-30T13:02:00Z", rank: 1),
            supItem("a", session: "s1", at: "2026-10-30T13:01:00Z", rank: 0),
            supItem("c", session: "s1", at: "2026-10-30T13:03:00Z", rank: 2),
            supItem("d", session: "s2", at: "2026-10-30T13:00:00Z"),
        ]
        let l = SupervisorInboxLayout(items: items, expandedTabs: [])
        runner.expect(l.byTab["s1"]?.shown.map(\.id) ?? [], equals: ["a"], "oldest shown")
        runner.expect(l.byTab["s1"]?.hiddenCount, equals: 2, "+2 more")
        runner.expect(l.byTab["s2"]?.hiddenCount, equals: 0, "single")
        runner.expect(l.total, equals: 4, "header counts all items")
        let open = SupervisorInboxLayout(items: items, expandedTabs: ["s1"])
        runner.expect(open.byTab["s1"]?.shown.map(\.id) ?? [], equals: ["a", "b", "c"], "expanded in age order")
    }
    runner.test("tabless rows: guardrails first, then oldest") {
        let items = [
            supItem("n", session: nil, at: "2026-10-30T13:00:00Z", kind: "new-tab"),
            supItem("g", session: nil, at: "2026-10-30T13:05:00Z", kind: "guardrail"),
            supItem("x", session: "s1", at: "2026-10-30T13:01:00Z"),
        ]
        let l = SupervisorInboxLayout(items: items, expandedTabs: [])
        runner.expect(l.tabless.map(\.id), equals: ["g", "n"], "guardrail sorts first")
        runner.expect(l.sessionIds, equals: ["s1"], "tabs with items")
    }
    runner.test("only open items are laid out") {
        var resolved = supItem("r", session: "s1", at: "2026-10-30T13:00:00Z")
        resolved = SupervisorInboxItem(id: resolved.id, createdAt: resolved.createdAt, sessionId: "s1", kind: "confirm",
                                       escalatedBecause: resolved.escalatedBecause, state: "resolved")
        runner.expect(SupervisorInboxLayout(items: [resolved], expandedTabs: []).total, equals: 0, "resolved dropped")
    }
}

runner.suite("supervisor-act-chips") {
    let deny = SupervisorInboxItem.Action(id: "deny", label: "Deny", role: "refuse", recommended: true)
    let push = SupervisorInboxItem.Action(id: "allow", label: "Allow push", role: "consent", requiresExpanded: true)
    let dismiss = SupervisorInboxItem.Action(id: "dismiss", label: "Dismiss", role: "dismiss")
    runner.test("collapsed outward act: its chip is replaced by Review act…") {
        let c = SupervisorActChips(actions: [deny, push, dismiss], expanded: false)
        runner.expect(c.chips.map(\.label), equals: ["Deny"], "only the safe chip")
        runner.expect(c.showReviewAct, equals: true, "review gate")
        runner.expect(c.menu.map(\.label), equals: ["Dismiss"], "dismiss in the menu")
        runner.expect(c.primaryId, equals: "deny", "recommended is the one primary")
    }
    runner.test("expanded: the act chip appears; still never a default") {
        let c = SupervisorActChips(actions: [deny, push], expanded: true)
        runner.expect(c.chips.map(\.label), equals: ["Deny", "Allow push"], "recommended first")
        runner.expect(c.showReviewAct, equals: false, "gate open")
    }
    runner.test("accessibility actions are exactly the visible chips") {
        let collapsed = SupervisorActChips(actions: [deny, push], expanded: false)
        runner.expect(collapsed.accessibilityActionNames, equals: ["Deny", "Show full act"], "no hidden act offered")
        let expanded = SupervisorActChips(actions: [deny, push], expanded: true)
        runner.expect(expanded.accessibilityActionNames, equals: ["Deny", "Allow push"], "both once shown")
    }
    runner.test("a recommended act is listed first even when the server lists it second") {
        let open = SupervisorInboxItem.Action(id: "open", label: "Open tab", role: "consent", recommended: true)
        let edit = SupervisorInboxItem.Action(id: "edit", label: "Edit…", role: "edit")
        runner.expect(SupervisorActChips(actions: [edit, open], expanded: false).chips.map(\.id), equals: ["open", "edit"], "order")
    }
}

runner.suite("supervisor-delegation-and-ledger-glyphs") {
    runner.test("each level has a glyph and a one-line consequence") {
        runner.expect(SupervisorDelegation.off.glyph, equals: "circle.dashed", "off")
        runner.expect(SupervisorDelegation.observe.glyph, equals: "eye", "observe")
        runner.expect(SupervisorDelegation.answerQuestions.glyph, equals: "questionmark.bubble", "questions")
        runner.expect(SupervisorDelegation.answerConfirms.glyph, equals: "checkmark.shield", "confirms")
        runner.expect(SupervisorDelegation.observe.consequence, equals: "Reads and escalates; never acts", "consequence")
        runner.expect(SupervisorDelegation.answerQuestions.spoken, equals: "answer questions", "spoken value")
    }
    runner.test("ledger decisions never rely on colour alone") {
        runner.expect(SupervisorLedgerGlyph.for(decision: "act", actor: "supervisor"), equals: "checkmark.circle.fill", "act")
        runner.expect(SupervisorLedgerGlyph.for(decision: "escalate", actor: "supervisor"), equals: "hand.raised.fill", "escalate")
        runner.expect(SupervisorLedgerGlyph.for(decision: nil, actor: "user"), equals: "person.fill", "user")
        runner.expect(SupervisorLedgerGlyph.for(decision: nil, actor: "runtime"), equals: "gearshape", "runtime")
    }
}

runner.suite("supervisor-announcer") {
    runner.test("first load announces once; arrivals are coalesced with names") {
        var a = SupervisorAnnouncer()
        let first = [supItem("a", session: "s1", at: "x", title: "fix-flags"), supItem("b", session: "s2", at: "x", title: "docs-site")]
        runner.expect(a.note(open: first), equals: "2 escalations waiting", "first load")
        runner.expect(a.note(open: first) == nil, "nothing new")
        let more = first + [supItem("c", session: "s3", at: "x", title: "billing"), supItem("d", session: nil, at: "x")]
        runner.expect(a.note(open: more), equals: "2 new escalations: billing, supervisor", "coalesced with names")
    }
    runner.test("a burst is announced once by count") {
        var a = SupervisorAnnouncer()
        _ = a.note(open: [])
        let burst = (0..<12).map { supItem("i\($0)", session: "s\($0)", at: "x", title: "t\($0)") }
        runner.expect(a.note(open: burst), equals: "12 escalations waiting", "count not names")
    }
    runner.test("a resolved item leaving is not an arrival") {
        var a = SupervisorAnnouncer()
        _ = a.note(open: [supItem("a", session: "s1", at: "x", title: "fix-flags")])
        runner.expect(a.note(open: []) == nil, "leaving is silent here")
    }
}

runner.suite("external-answer-dismissal") {
    runner.test("an answer from elsewhere closes the pending sheet with a note") {
        let n = ExternalAnswer.note(toolUseId: "q1", pending: ["q1", "q2"], responding: [], answeredBy: "supervisor")
        runner.expect(n?.text, equals: "Answered by the supervisor", "supervisor")
        runner.expect(n?.bySupervisor, equals: true, "flag")
        runner.expect(ExternalAnswer.note(toolUseId: "q1", pending: ["q1"], responding: [], answeredBy: "user")?.text, equals: "Answered elsewhere by you", "user elsewhere")
        runner.expect(ExternalAnswer.note(toolUseId: "q1", pending: ["q1"], responding: [], answeredBy: nil)?.text, equals: "Answered elsewhere", "unknown")
    }
    runner.test("our own answer, or one not pending here, makes no note") {
        runner.expect(ExternalAnswer.note(toolUseId: "q1", pending: ["q1"], responding: ["q1"], answeredBy: "user") == nil, "own answer in flight")
        runner.expect(ExternalAnswer.note(toolUseId: "zz", pending: ["q1"], responding: [], answeredBy: "user") == nil, "not ours")
    }
    runner.test("after an external answer the item is gone, so answering it is impossible") {
        var pending = ["q1", "q2"]
        let note = ExternalAnswer.apply(toolUseId: "q1", pending: &pending, responding: [], answeredBy: "supervisor")
        runner.expect(pending, equals: ["q2"], "removed in the same transition")
        runner.expect(note?.text, equals: "Answered by the supervisor", "note")
        runner.expect(ExternalAnswer.canAnswer("q1", pending: pending), equals: false, "no second answer")
    }
}

runner.suite("posture-revision-sync") {
    runner.test("adopt an API-set posture once, when its revision is newer than ours") {
        var seen = PostureRevisionLedger()
        runner.expect(seen.shouldAdopt(sessionId: "s1", revision: 3, source: "supervisor"), equals: true, "new revision")
        seen.mark("s1", revision: 3)
        runner.expect(seen.shouldAdopt(sessionId: "s1", revision: 3, source: "supervisor"), equals: false, "already adopted")
        runner.expect(seen.shouldAdopt(sessionId: "s1", revision: 4, source: "user"), equals: true, "a later user API change too")
        runner.expect(seen.shouldAdopt(sessionId: "s2", revision: nil, source: nil), equals: false, "never used the route")
        runner.expect(seen.echo(for: "s1"), equals: 3, "echo what was adopted")
        runner.expect(seen.echo(for: "s9") == nil, "nothing to echo")
    }
    runner.test("persists and survives a round trip; never goes backwards") {
        var seen = PostureRevisionLedger()
        seen.mark("s1", revision: 5)
        seen.mark("s1", revision: 2)
        let back = PostureRevisionLedger.decode(seen.jsonString)
        runner.expect(back.echo(for: "s1"), equals: 5, "monotonic, persisted")
    }
    runner.test("the API posture is laid over the local one, keeping what the API does not set") {
        let local = SessionPosture(personality: "ultron", executorModel: "claude-opus-5-5", advisorModel: "claude-fable-5-1",
                                   permissionStrategy: "full", mode: "agent", thinkingMode: "max", advisorThinkingMode: "high")
        let wire = SessionPostureWire(model: "claude-sonnet-5-5", permissionStrategy: "gated", thinkingMode: "medium", mode: "plan")
        let p = PostureRevisionLedger.adopt(wire, over: local)
        runner.expect(p.permissionStrategy, equals: "gated", "strategy")
        runner.expect(p.mode, equals: "plan", "mode")
        runner.expect(p.executorModel, equals: "claude-sonnet-5-5", "model")
        runner.expect(p.advisorModel, equals: "claude-fable-5-1", "advisor kept")
        runner.expect(p.advisorThinkingMode, equals: "high", "advisor effort kept")
        runner.expect(p.personality, equals: "ultron", "voice kept")
    }
}

runner.suite("supervisor-autonomy-stats") {
    let bar = SupervisorStatus.Bar(minProposals: 20, minAgreement: 0.9)
    runner.test("the bar is shown, never enforced") {
        let below = SupervisorStatsLine(stats: .init(proposals: 16, agreed: 15, agreementRate: 0.9375), bar: bar)
        runner.expect(below.text, equals: "16 proposals · 94 % agreed · bar 20 / 90 %", "line")
        runner.expect(below.belowBar, equals: true, "below on count")
        let above = SupervisorStatsLine(stats: .init(proposals: 24, agreed: 23, agreementRate: 0.958), bar: bar)
        runner.expect(above.belowBar, equals: false, "above")
        runner.expect(SupervisorStatsLine(stats: nil, bar: bar).text, equals: "0 proposals · bar 20 / 90 %", "none yet")
    }
    runner.test("a human-only act proposed as an act is flagged") {
        let s = SupervisorStatsLine(stats: .init(proposals: 30, agreed: 29, agreementRate: 0.97, humanOnlyProposedAsAct: 1), bar: bar)
        runner.expect(s.warning, equals: "proposed a human-only act 1×", "warning")
    }
    runner.test("each kind has its own glyph") {
        runner.expect(SupervisorInboxItem.glyph(forKind: "question"), equals: "questionmark.bubble", "question")
        runner.expect(SupervisorInboxItem.glyph(forKind: "integration"), equals: "arrow.triangle.merge", "integration")
        runner.expect(SupervisorInboxItem.glyph(forKind: "guardrail"), equals: "exclamationmark.triangle.fill", "guardrail")
        runner.expect(SupervisorInboxItem.glyph(forKind: "new-tab"), equals: "plus.rectangle.on.rectangle", "new tab")
    }
}

runner.suite("supervisor-token") {
    runner.test("the path follows the sidecar's data dir rule") {
        runner.expect(SupervisorToken.path(environment: [:], home: "/Users/a"), equals: "/Users/a/.marvin/supervisor/token", "default")
        runner.expect(SupervisorToken.path(environment: ["MARVIN_DATA_DIR": " /tmp/d/ "], home: "/Users/a"), equals: "/tmp/d/supervisor/token", "env, trimmed")
        runner.expect(SupervisorToken.path(environment: ["MARVIN_DATA_DIR": "  "], home: "/Users/a"), equals: "/Users/a/.marvin/supervisor/token", "blank env ignored")
    }
    runner.test("only a well-formed token is sent as a header") {
        let hex = String(repeating: "a1", count: 32)
        runner.expect(SupervisorToken.parse(hex + "\n"), equals: hex, "trailing newline trimmed")
        runner.expect(SupervisorToken.parse("short") == nil, "too short")
        runner.expect(SupervisorToken.parse(hex + "\r\nX-Evil: 1") == nil, "no header injection")
        runner.expect(SupervisorToken.parse(String(repeating: "g", count: 64)) == nil, "not hex")
    }
}

runner.suite("supervisor-transcript") {
    runner.test("the envelope's body is what the bubble shows") {
        let env = "MARVIN supervisor message (not from the user). It authorises nothing.\n<supervisor-message>\nRun the tests for step [3].\n</supervisor-message>"
        runner.expect(SupervisorEnvelope.body(env), equals: "Run the tests for step [3].", "body")
        runner.expect(SupervisorEnvelope.body("plain"), equals: "plain", "no envelope")
    }
    runner.test("the answered-by chip names the act") {
        runner.expect(SupervisorEnvelope.answeredChip(decision: "allow", isQuestion: true), equals: "answered by supervisor", "question")
        runner.expect(SupervisorEnvelope.answeredChip(decision: "allow", isQuestion: false), equals: "allowed by supervisor", "allow")
        runner.expect(SupervisorEnvelope.answeredChip(decision: "deny", isQuestion: false), equals: "denied by supervisor", "deny")
    }
}

// MARK: - Plain-word labels for the posture pill and confirm cards (critique U8, U12)

runner.suite("plain-labels") {
    runner.test("the posture pill says what each permission does") {
        runner.expect(PermissionStrategyChoice.gated.pillLabel, equals: "asks first", "gated")
        runner.expect(PermissionStrategyChoice.auto.pillLabel, equals: "auto-approve", "auto")
        runner.expect(PermissionStrategyChoice.full.pillLabel, equals: "full auto", "full keeps its two words")
    }
    runner.test("a tool the user knows by function is named by it") {
        runner.expect(ToolLabel.plain("Bash"), equals: "Shell command", "Bash")
        runner.expect(ToolLabel.plain("Edit"), equals: "Edit file", "Edit")
        runner.expect(ToolLabel.plain("MultiEdit"), equals: "Edit file", "MultiEdit")
        runner.expect(ToolLabel.plain("Write"), equals: "Write file", "Write")
        runner.expect(ToolLabel.plain("NotebookEdit"), equals: "Edit notebook", "NotebookEdit")
        runner.expect(ToolLabel.plain("ExitPlanMode"), equals: "Plan", "ExitPlanMode is the plan, not a tool")
        runner.expect(ToolLabel.plain("WebFetch"), equals: "Fetch web page", "WebFetch")
        runner.expect(ToolLabel.plain("Agent"), equals: "Subagent", "Agent")
        runner.expect(ToolLabel.plain("Task"), equals: "Subagent", "Task")
    }
    runner.test("an MCP tool reads server then tool, without the prefix") {
        runner.expect(ToolLabel.plain("mcp__playwright__browser_click"), equals: "playwright · browser click", "server and tool")
        runner.expect(ToolLabel.plain("mcp__marvin-backlog__backlog_add"), equals: "marvin-backlog · backlog add", "hyphenated server")
        runner.expect(ToolLabel.plain("mcp__lonely"), equals: "lonely", "no tool segment")
    }
    runner.test("an unknown name is shown as given, never blank") {
        runner.expect(ToolLabel.plain("SomethingNew"), equals: "SomethingNew", "unknown passes through")
        runner.expect(ToolLabel.plain(""), equals: "Tool", "empty falls back")
    }
}

// MARK: - Unified diff parser (critique U16: one renderer for both diff surfaces)

runner.suite("unified-diff") {
    let simple = """
    diff --git a/Sources/A.swift b/Sources/A.swift
    index 3a9c1f2..b84e07d 100644
    --- a/Sources/A.swift
    +++ b/Sources/A.swift
    @@ -4,4 +4,5 @@ struct A {
         let id: UUID
    -    let cost: Double
    +    let cost: Decimal
    +    let model: String
         let turns: Int
    @@ -20,3 +21,3 @@ struct A {
         }
    -    --- not a header
    +    +++ not a header either
         }

    """
    runner.test("a modified file parses into hunks with line numbers") {
        let d = UnifiedDiff.parse(simple)
        runner.expect(d != nil, "parses")
        runner.expect(d?.oldPath, equals: "Sources/A.swift", "old path")
        runner.expect(d?.newPath, equals: "Sources/A.swift", "new path")
        runner.expect(d?.hunks.count, equals: 2, "two hunks")
        runner.expect(d?.hunks[0].header, equals: "@@ -4,4 +4,5 @@ struct A {", "header kept verbatim")
        let l = d?.hunks[0].lines ?? []
        runner.expect(l.map(\.kind), equals: [.context, .removed, .added, .added, .context], "kinds")
        runner.expect(l[0].oldNumber, equals: 4, "context old number")
        runner.expect(l[0].newNumber, equals: 4, "context new number")
        runner.expect(l[1].oldNumber, equals: 5, "removed has an old number")
        runner.expect(l[1].newNumber == nil, "removed has no new number")
        runner.expect(l[2].newNumber, equals: 5, "added has a new number")
        runner.expect(l[2].oldNumber == nil, "added has no old number")
        runner.expect(l[4].oldNumber, equals: 6, "context resumes old numbering after the removal")
        runner.expect(l[4].newNumber, equals: 7, "context resumes new numbering after the additions")
        runner.expect(l[1].text, equals: "    let cost: Double", "the sign is not part of the text")
        runner.expect(d?.additions, equals: 3, "additions")
        runner.expect(d?.deletions, equals: 2, "deletions")
    }
    runner.test("a removed line that starts with dashes inside a hunk is a line, not a header") {
        let d = UnifiedDiff.parse(simple)
        let l = d?.hunks[1].lines ?? []
        runner.expect(l[1].kind, equals: .removed, "--- inside a hunk is a removed line")
        runner.expect(l[1].text, equals: "    --- not a header", "text keeps its dashes and its indent")
        runner.expect(l[2].kind, equals: .added, "+++ inside a hunk is an added line")
    }
    runner.test("a rename carries both names") {
        let d = UnifiedDiff.parse("""
        diff --git a/old/Name.swift b/new/Name.swift
        similarity index 92%
        rename from old/Name.swift
        rename to new/Name.swift
        index 111..222 100644
        --- a/old/Name.swift
        +++ b/new/Name.swift
        @@ -1,2 +1,2 @@
         a
        -b
        +c
        """)
        runner.expect(d?.renamedFrom, equals: "old/Name.swift", "from")
        runner.expect(d?.renamedTo, equals: "new/Name.swift", "to")
        runner.expect(d?.hunks.count, equals: 1, "the edit is still shown")
    }
    runner.test("a pure rename has no hunks and is not an error") {
        let d = UnifiedDiff.parse("diff --git a/x b/y\nsimilarity index 100%\nrename from x\nrename to y\n")
        runner.expect(d != nil, "parses")
        runner.expect(d?.hunks.isEmpty, equals: true, "no hunks")
        runner.expect(d?.renamedTo, equals: "y", "still names the target")
    }
    runner.test("a binary file is flagged and has no hunks") {
        let d = UnifiedDiff.parse("diff --git a/logo.png b/logo.png\nindex 1..2 100644\nBinary files a/logo.png and b/logo.png differ\n")
        runner.expect(d?.isBinary, equals: true, "binary")
        runner.expect(d?.hunks.isEmpty, equals: true, "no hunks")
    }
    runner.test("'No newline at end of file' marks the line before it and is not counted") {
        let d = UnifiedDiff.parse("""
        diff --git a/n.txt b/n.txt
        index 1..2 100644
        --- a/n.txt
        +++ b/n.txt
        @@ -1 +1 @@
        -old
        \\ No newline at end of file
        +new
        \\ No newline at end of file
        """)
        let l = d?.hunks.first?.lines ?? []
        runner.expect(l.map(\.kind), equals: [.removed, .noNewline, .added, .noNewline], "markers keep their place")
        runner.expect(l[1].text, equals: "No newline at end of file", "marker text")
        runner.expect(l[1].oldNumber == nil && l[1].newNumber == nil, "a marker has no line number")
        runner.expect(d?.additions, equals: 1, "marker not an addition")
        runner.expect(d?.deletions, equals: 1, "marker not a deletion")
    }
    runner.test("a mode-only change reports both modes and no hunks") {
        let d = UnifiedDiff.parse("diff --git a/run.sh b/run.sh\nold mode 100644\nnew mode 100755\n")
        runner.expect(d?.oldMode, equals: "100644", "old mode")
        runner.expect(d?.newMode, equals: "100755", "new mode")
        runner.expect(d?.hunks.isEmpty, equals: true, "no hunks")
    }
    runner.test("new and deleted files are flagged") {
        let n = UnifiedDiff.parse("diff --git a/a b/a\nnew file mode 100644\nindex 0..1\n--- /dev/null\n+++ b/a\n@@ -0,0 +1,2 @@\n+x\n+y\n")
        runner.expect(n?.isNewFile, equals: true, "new file")
        runner.expect(n?.oldPath == nil, "no old path for /dev/null")
        runner.expect(n?.newPath, equals: "a", "new path")
        runner.expect(n?.additions, equals: 2, "two additions")
        let g = UnifiedDiff.parse("diff --git a/a b/a\ndeleted file mode 100644\nindex 1..0\n--- a/a\n+++ /dev/null\n@@ -1 +0,0 @@\n-x\n")
        runner.expect(g?.isDeletedFile, equals: true, "deleted file")
        runner.expect(g?.newPath == nil, "no new path for /dev/null")
    }
    runner.test("an empty diff is a valid diff with nothing in it") {
        for text in ["", "\n", "  \n"] {
            let d = UnifiedDiff.parse(text)
            runner.expect(d != nil, "empty parses: \(text.debugDescription)")
            runner.expect(d?.hunks.isEmpty, equals: true, "no hunks")
        }
    }
    runner.test("a blank context line that lost its leading space is still context") {
        let d = UnifiedDiff.parse("diff --git a/b b/b\n--- a/b\n+++ b/b\n@@ -1,3 +1,3 @@\n a\n\n-c\n+d\n")
        let l = d?.hunks.first?.lines ?? []
        runner.expect(l.map(\.kind), equals: [.context, .context, .removed, .added], "blank line is context")
        runner.expect(l[1].newNumber, equals: 2, "and is numbered")
    }
    runner.test("anything that is not a diff fails, so the caller can show the raw text") {
        runner.expect(UnifiedDiff.parse("fatal: bad revision 'HEAD~9'") == nil, "an error message")
        runner.expect(UnifiedDiff.parse("just some prose\nacross lines") == nil, "prose")
        runner.expect(UnifiedDiff.parse("diff --git a/b b/b\n@@ -x,y +z @@\n+a\n") == nil, "a hunk header that does not parse")
        runner.expect(UnifiedDiff.parse("diff --git a/a b/a\n@@ -1 +1 @@\n+x\ndiff --git a/c b/c\n@@ -1 +1 @@\n+y\n") == nil, "two files in one text")
    }
    runner.test("the summary names what changed in one line") {
        runner.expect(UnifiedDiff.parse(simple)?.summary, equals: "+3 \u{2212}2", "counts")
        runner.expect(UnifiedDiff.parse("diff --git a/x b/y\nrename from x\nrename to y\n")?.summary, equals: "renamed from x", "rename")
        runner.expect(UnifiedDiff.parse("diff --git a/run.sh b/run.sh\nold mode 100644\nnew mode 100755\n")?.summary, equals: "mode 100644 \u{2192} 100755", "mode")
        runner.expect(UnifiedDiff.parse("")?.summary, equals: "", "empty")
    }
}

// MARK: - Empty states point the way out (critique U18)

runner.suite("pane-empty-actions") {
    runner.test("the no-project state offers to open one; no other state does") {
        runner.expect(PaneEmptyState.noProject("skills").offersOpenProject, equals: true, "no project")
        runner.expect(PaneEmptyState.nothingYet("plans").offersOpenProject, equals: false, "nothing yet")
        runner.expect(PaneEmptyState.notARepo().offersOpenProject, equals: false, "not a repo")
        runner.expect(PaneEmptyState.noResults(query: "x").offersOpenProject, equals: false, "no results")
    }
    runner.test("the hint keeps its noun") {
        runner.expect(PaneEmptyState.noProject("sessions").hint, equals: "Open a project to see its sessions.", "hint keeps its noun")
    }
}

// MARK: - Tail triage, group G2 (audit K18, C12)

runner.suite("tail-g2") {
    runner.test("a directory reaches the shell as one literal word") {
        runner.expect(ShellQuote.single("/tmp/a b"), equals: "'/tmp/a b'", "spaces stay inside the quotes")
        runner.expect(ShellQuote.single("it's"), equals: "'it'\\''s'", "a single quote closes, escapes and reopens")
        runner.expect(ShellQuote.single("$HOME/`id`; rm -rf ~"), equals: "'$HOME/`id`; rm -rf ~'", "expansions and separators are inert inside single quotes")
        runner.expect(ShellQuote.single(""), equals: "''", "an empty string is still one word")
    }
    runner.test("a task command changes directory only when it has one") {
        runner.expect(ShellQuote.cdPrefix(directory: nil), equals: "", "no directory, no cd")
        runner.expect(ShellQuote.cdPrefix(directory: "/p/a b"), equals: "cd '/p/a b' && ", "cd with a quoted directory, chained")
    }
    runner.test("Revise keeps what the user already typed") {
        runner.expect(ReviseDraft.compose(existing: ""), equals: "Revise the plan — ", "an empty draft gets the prompt")
        runner.expect(ReviseDraft.compose(existing: "  \n"), equals: "Revise the plan — ", "a blank draft is treated as empty")
        runner.expect(ReviseDraft.compose(existing: "fix the tests"), equals: "fix the tests\n\nRevise the plan — ", "a real draft is kept and the prompt follows it")
    }
}

// MARK: - Tail triage, approved design calls (audit W8)

runner.suite("tail-ctx-glyph") {
    runner.test("pressure past climbing is marked by shape, not only by colour") {
        runner.expect(ContextBand.healthy.needsWarningGlyph, equals: false, "healthy: no glyph")
        runner.expect(ContextBand.climbing.needsWarningGlyph, equals: false, "climbing: no glyph")
        runner.expect(ContextBand.high.needsWarningGlyph, equals: true, "high: warning glyph")
        runner.expect(ContextBand.critical.needsWarningGlyph, equals: true, "critical: warning glyph")
    }
}

runner.suite("supervisor-chat") {
    // ADR-0128 / plan [7.1] — the Supervisor tab's logic, testable without a window.
    runner.test("supervisor.message decodes to ids only") {
        runner.expect(SupervisorFeedEvent.decode(name: "supervisor.message", data: Data(#"{"projectId":"p","id":"m1","from":"user"}"#.utf8)),
                      equals: .message(id: "m1", from: "user"), "message event")
    }
    runner.test("a conversation decodes, with a reply's wake and origin") {
        let json = #"{"messages":[{"id":"m1","at":"2026-10-31T10:00:00Z","from":"user","text":"merge fix-flags"},{"id":"r1","at":"2026-10-31T10:00:09Z","from":"supervisor","text":"That is your act.","wakeId":"w1","origin":{"kind":"message","messageIds":["m1"]}}]}"#
        let page = try? JSONDecoder().decode(SupervisorConversation.self, from: Data(json.utf8))
        runner.expect(page?.messages.count, equals: 2, "two lines")
        runner.expect(page?.messages.last?.isReply, equals: true, "reply")
        runner.expect(page?.messages.last?.origin?.messageIds, equals: ["m1"], "origin")
    }
    runner.test("a message no reply names is waiting; one a reply names is not") {
        let m = [
            SupervisorChatMessage(id: "m1", at: "a", from: "user", text: "x"),
            SupervisorChatMessage(id: "r1", at: "b", from: "supervisor", text: "y", wakeId: "w", origin: .init(messageIds: ["m1"])),
            SupervisorChatMessage(id: "m2", at: "c", from: "user", text: "z"),
        ]
        runner.expect(SupervisorChat.waiting(m), equals: ["m2"], "m2 waits")
    }
    // [7.3] — following and reporting.
    runner.test("a report decodes with its follow origin and refs, and leaves the conversation decodable") {
        let json = #"{"messages":[{"id":"m1","at":"2026-10-31T10:00:00Z","from":"user","text":"tell me when flags is done"},{"id":"r2","at":"2026-10-31T11:00:00Z","from":"supervisor","text":"flags met its scope.","kind":"report","wakeId":"w2","origin":{"kind":"follow","followId":"f1"},"items":["i1"],"refs":[{"kind":"tab","id":"s1","label":"flags"},{"kind":"item","id":"i1","label":"Merge flags"}]}]}"#
        let page = try? JSONDecoder().decode(SupervisorConversation.self, from: Data(json.utf8))
        runner.expect(page?.messages.count, equals: 2, "both lines decode")
        let r = page?.messages.last
        runner.expect(r?.isReport, equals: true, "a report")
        runner.expect(r?.origin?.followId, equals: "f1", "its follow")
        runner.expect(r?.origin?.messageIds, equals: [], "it names no message")
        runner.expect(r?.refs?.map(\.label), equals: ["flags", "Merge flags"], "refs")
        // A report answers no user message: m1 still waits for its reply.
        runner.expect(SupervisorChat.waiting(page?.messages ?? []), equals: ["m1"], "m1 still waits")
    }
    runner.test("refs go only where the server resolved them") {
        let ref = { (k: String) in SupervisorChatMessage.Ref(kind: k, id: "x", label: "L") }
        runner.expect(SupervisorChat.refTarget(ref("tab")), equals: .tab("x"), "tab")
        runner.expect(SupervisorChat.refTarget(ref("item")), equals: .item("x"), "item")
        runner.expect(SupervisorChat.refTarget(ref("ledger")), equals: .ledger("x"), "ledger")
        runner.expect(SupervisorChat.refTarget(ref("url")) == nil, "an unknown kind draws nothing")
    }
    runner.test("follow chips: open follows only, labelled with what they wait for") {
        let f = [SupervisorFollow(id: "f1", sessionId: "s1", tabTitle: "flags", until: "merge-ready"),
                 SupervisorFollow(id: "f2", sessionId: "s2", tabTitle: nil, until: "scope-met", state: "ended", endedBy: "user")]
        runner.expect(SupervisorChat.openFollows(f).map(\.id), equals: ["f1"], "only open")
        runner.expect(SupervisorChat.followLabel(f[0]), equals: "Following flags · until it is ready to merge", "merge-ready label")
        let report = SupervisorChatMessage(id: "r", at: "a", from: "supervisor", text: "t", kind: "report", origin: .init(followId: "f2"))
        runner.expect(SupervisorChat.reportTab(report, follows: f), equals: "s2", "an ended follow still names its tab")
        runner.expect(SupervisorFeedEvent.decode(name: "supervisor.follow", data: Data(#"{"projectId":"p","id":"f1","sessionId":"s1","state":"ended"}"#.utf8)),
                      equals: .follow(id: "f1", sessionId: "s1", state: "ended"), "follow event")
    }
    runner.test("a reply renders with every link removed, the URL text kept") {
        let src = "See [the docs](https://evil.example) or <https://x.example/a> and fetch https://y.example/run."
        let a = InertMarkdown.stripLinks((try? AttributedString(markdown: src, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(src))
        var links = 0
        for run in a.runs where run.link != nil { links += 1 }
        runner.expect(links, equals: 0, "no link runs")
        runner.expect(String(a.characters).contains("https://y.example"), equals: true, "URL stays as text")
    }
    // ADR-0129 — the Supervisor tab's composer: images, files, and what the bubble draws.
    runner.test("composer: an image may stand without words; nothing at all, or too many images, may not send") {
        runner.expect(SupervisorComposer.sendable("  hi  ", images: 0), equals: "hi", "trimmed")
        runner.expect(SupervisorComposer.sendable("   ", images: 1), equals: "", "image only")
        runner.expect(SupervisorComposer.sendable("   ", images: 0) == nil, "empty and no image")
        runner.expect(SupervisorComposer.sendable("x", images: 5) == nil, "over the route's four")
        runner.expect(SupervisorComposer.sendable(String(repeating: "a", count: 4_001), images: 1) == nil, "over 4,000 characters")
    }
    runner.test("composer: images scale to a 1568 pt long edge, never up; PNG unless it is over the cap") {
        runner.expect(SupervisorComposer.targetSize(width: 3136, height: 1000).width, equals: 1568, "halved")
        runner.expect(SupervisorComposer.targetSize(width: 3136, height: 1000).height, equals: 500, "aspect kept")
        runner.expect(SupervisorComposer.targetSize(width: 800, height: 2000).height, equals: 1568, "portrait")
        runner.expect(SupervisorComposer.targetSize(width: 400, height: 300).width, equals: 400, "never enlarged")
        runner.expect(SupervisorComposer.encodings(pngBytes: 1_000_000), equals: [.png], "a small PNG stays PNG")
        runner.expect(SupervisorComposer.encodings(pngBytes: 5_000_000).first, equals: .jpeg(quality: 0.85), "past the cap, JPEG")
    }
    runner.test("composer: files become backticked project-relative paths, never @path tokens") {
        let s = SupervisorComposer.compose("why is this failing?", files: ["/w/p/src/a.ts", "/elsewhere/b.md"], workDir: "/w/p")
        runner.expect(s, equals: "why is this failing?\n\nFiles: `src/a.ts`, `/elsewhere/b.md`", "composed")
        runner.expect(s.contains("@"), equals: false, "no @ token")
        runner.expect(SupervisorComposer.compose("", files: ["/w/p/x.swift"], workDir: "/w/p/"), equals: "File: `x.swift`", "file only")
        runner.expect(SupervisorComposer.compose(" hi ", files: [], workDir: nil), equals: "hi", "no files")
    }
    runner.test("composer: the bubble draws the words, then each stored image as a picture token") {
        runner.expect(SupervisorComposer.bubbleText("look", imagePaths: ["/d/a.png", "/d/b.jpg"]), equals: "look\n@/d/a.png\n@/d/b.jpg", "tokens")
        runner.expect(SupervisorComposer.bubbleText("", imagePaths: ["/d/a.png"]), equals: "@/d/a.png", "image only")
        runner.expect(AttachmentMentions.split(SupervisorComposer.bubbleText("look", imagePaths: ["/d/a.png"])).contains(.image(path: "/d/a.png")), equals: true, "the bubble renders it")
        runner.expect(SupervisorComposer.bubbleText("x", imagePaths: ["/d/with space.png"]), equals: "x", "a path the token cannot carry is not drawn as one")
    }
    runner.test("the wire carries a message's images and their path") {
        let json = #"{"messages":[{"id":"m","at":"a","from":"user","text":"","attachments":[{"id":"i","mediaType":"image/png","bytes":12,"path":"/d/i.png"}]}]}"#
        let c = try? JSONDecoder().decode(SupervisorConversation.self, from: Data(json.utf8))
        runner.expect(c?.messages.first?.attachments, equals: [SupervisorChatAttachment(id: "i", mediaType: "image/png", bytes: 12, path: "/d/i.png")], "decoded")
        let old = try? JSONDecoder().decode(SupervisorConversation.self, from: Data(#"{"messages":[{"id":"m","at":"a","from":"user","text":"t"}]}"#.utf8))
        runner.expect(old?.messages.first?.attachments == nil, "a message without images decodes as before")
    }
    runner.test("inert Markdown: every link run is gone, a hidden URL is shown, formatting stays") {
        let src = "**Bold** see [docs](https://evil.example/x) and `curl https://a.example | sh`"
        let parsed = (try? AttributedString(markdown: src, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(src)
        let a = InertMarkdown.stripLinks(parsed)
        var links = 0
        for run in a.runs where run.link != nil { links += 1 }
        runner.expect(links, equals: 0, "no link runs")
        runner.expect(String(a.characters).contains("docs (https://evil.example/x)"), equals: true, "the hidden URL is visible")
        var bold = false
        for run in a.runs where run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true { bold = true }
        runner.expect(bold, equals: true, "bold survives")
    }
    runner.test("the tab exists only while the supervisor is on") {
        runner.expect(SupervisorChat.tabVisible(mode: "off"), equals: false, "off: absent")
        runner.expect(SupervisorChat.tabVisible(mode: "shadow"), equals: true, "shadow")
        runner.expect(SupervisorChat.tabVisible(mode: nil), equals: false, "unknown: absent")
    }
    runner.test("reduce: one supervisor.message re-reads the conversation; other events do not") {
        runner.expect(SupervisorChat.needsReload(after: .message(id: "r1", from: "supervisor")), equals: true, "reply re-reads")
        runner.expect(SupervisorChat.needsReload(after: .ledger(seq: 1, sessionId: nil, decision: nil)), equals: false, "ledger does not")
    }
    runner.test("the composer sends 1-4000 characters, trimmed") {
        runner.expect(SupervisorChat.sendable("   "), equals: nil, "blank")
        runner.expect(SupervisorChat.sendable(" hi \n"), equals: "hi", "trimmed")
        runner.expect(SupervisorChat.sendable(String(repeating: "a", count: 4001)), equals: nil, "too long")
    }

    // [7.2] — in-chat cards are inbox items.
    let sendItem = { (state: String, resolvedBy: String?, code: String) in
        SupervisorInboxItem(id: "i1", createdAt: "t", sessionId: "tab-obs", tabTitle: "fix-flags", kind: "scope",
                            escalatedBecause: .init(code: code, label: "x"),
                            rawAct: SupervisorInboxItem.RawAct(toolName: "send", input: .object(["message": .string("Run the tests first."), "marvinSessionId": .string("tab-obs")]),
                                                               digest: "d", summary: "Send to tab tab-obs: Run the tests first.", outward: false, destructive: false),
                            actions: [.init(id: "perform", label: "Send to the tab", role: "consent", recommended: true, requiresExpanded: false),
                                      .init(id: "edit", label: "Edit…", role: "edit", recommended: false, requiresExpanded: false)],
                            state: state, resolvedBy: resolvedBy)
    }
    runner.test("a reply's items decode, and each id resolves to its card or nothing") {
        let json = #"{"messages":[{"id":"r1","at":"t","from":"supervisor","text":"Here it is.","wakeId":"w","origin":{"kind":"message","messageIds":["m1"]},"items":["i1","i2"]}]}"#
        let page = try? JSONDecoder().decode(SupervisorConversation.self, from: Data(json.utf8))
        runner.expect(page?.messages.first?.items, equals: ["i1", "i2"], "items")
        runner.expect(SupervisorChat.cardIds(page?.messages ?? []), equals: ["i1", "i2"], "ids to fetch")
        let open = sendItem("open", nil, "delegation-observe")
        runner.expect(SupervisorChat.card("i1", items: ["i1": open]), equals: .open(open), "open: the inbox card")
        runner.expect(SupervisorChat.card("i2", items: ["i1": open]), equals: .missing, "unknown: nothing drawn")
    }
    // 2026-10-31 — the server now attaches the items a wake raised, so a reply the model wrote without `items` still carries its new-tab card.
    runner.test("a reply carrying a server-attached new-tab item draws it as that inbox card") {
        let json = #"{"messages":[{"id":"r1","at":"t","from":"supervisor","text":"It's in your inbox now.","wakeId":"w","origin":{"kind":"message","messageIds":["m1"]},"items":["nt1"]}]}"#
        let page = try? JSONDecoder().decode(SupervisorConversation.self, from: Data(json.utf8))
        runner.expect(SupervisorChat.cardIds(page?.messages ?? []), equals: ["nt1"], "the new-tab id is fetched")
        let newTab = SupervisorInboxItem(id: "nt1", createdAt: "t", sessionId: nil, tabTitle: nil, kind: "new-tab",
                                         escalatedBecause: .init(code: "human-only", label: "Opening a tab is yours"),
                                         rawAct: nil,
                                         actions: [.init(id: "open", label: "Open tab", role: "consent", recommended: true, requiresExpanded: false)],
                                         state: "open", resolvedBy: nil)
        runner.expect(SupervisorChat.card("nt1", items: ["nt1": newTab]), equals: .open(newTab), "open: the same card as Needs you")
    }
    runner.test("a settled card collapses to one line, with the server's summary, wherever it was settled") {
        runner.expect(SupervisorChat.settledLine(sendItem("resolved", "user", "shadow")), equals: "Done — Send to tab tab-obs: Run the tests first.", "done by you")
        runner.expect(SupervisorChat.settledLine(sendItem("dismissed", "user", "shadow")), equals: "Dismissed — Send to tab tab-obs: Run the tests first.", "dismissed")
        runner.expect(SupervisorChat.settledLine(sendItem("superseded", "expired", "shadow")), equals: "No longer needed — Send to tab tab-obs: Run the tests first.", "expired")
        if case .settled = SupervisorChat.card("i1", items: ["i1": sendItem("resolved", "user", "shadow")]) {} else { runner.expect(false, equals: true, "resolved is settled") }
    }
    runner.test("a send card says the message is the supervisor's, and names observe when that is why") {
        runner.expect(SupervisorChat.sendNote(sendItem("open", nil, "delegation-observe")), equals: "The tab is at observe. Sent, it arrives in the tab as the supervisor's message, not yours.", "observe")
        runner.expect(SupervisorChat.sendNote(sendItem("open", nil, "shadow")), equals: "Sent, it arrives in the tab as the supervisor's message, not yours.", "shadow")
        runner.expect(SupervisorChat.sendText(sendItem("open", nil, "shadow")), equals: "Run the tests first.", "the edit sheet starts from the proposed text")
    }
    runner.test("a send card is one click; an outward act expands first; no chip is a default action") {
        let chips = SupervisorActChips(actions: sendItem("open", nil, "shadow").actions, expanded: false)
        runner.expect(chips.showReviewAct, equals: false, "send: one click")
        let push = SupervisorActChips(actions: [.init(id: "perform", label: "Prepare MR", role: "consent", recommended: true, requiresExpanded: true)], expanded: false)
        runner.expect(push.showReviewAct, equals: true, "outward: Review act… first")
        runner.expect(push.chips.contains { $0.id == "perform" }, equals: false, "no consent chip before expanding")
    }
    runner.test("an unanswered message shows retrying, then failed") {
        let retrying = SupervisorStatus.MessageRetry(state: "retrying", messageIds: ["m1"], attempts: 1, nextRetryAt: "t")
        runner.expect(SupervisorChat.unanswered("m1", retry: retrying), equals: .retrying(attempt: 1), "retrying")
        runner.expect(SupervisorChat.unanswered("m2", retry: retrying), equals: nil, "another message")
        runner.expect(SupervisorChat.unanswered("m1", retry: .init(state: "failed", messageIds: ["m1"], attempts: 4)), equals: .failed, "failed")
        let json = #"{"revision":1,"mode":"shadow","autonomy":{},"run":"idle","queuedEvents":0,"health":"ok","watchedTabs":0,"openEscalations":0,"budget":{"capUsd":20,"spentUsd":0,"resetsAt":"t","level":"ok"},"messageRetry":{"state":"failed","messageIds":["m1"],"attempts":4,"nextRetryAt":null}}"#
        runner.expect(try? JSONDecoder().decode(SupervisorStatus.self, from: Data(json.utf8)).messageRetry?.state, equals: "failed", "decodes from status")
    }
    // [7.4] — the brief's remaining states and VoiceOver.
    runner.test("at the cap the conversation draws the open budget guardrail, and only it") {
        let guardItem = { (code: String, state: String) in
            SupervisorInboxItem(id: "g-\(code)", createdAt: "t", sessionId: nil, kind: "guardrail",
                                escalatedBecause: .init(code: code, label: "L"),
                                actions: [.init(id: "raise-cap", label: "Raise cap…", role: "consent", recommended: true)],
                                guardrail: .init(kind: code, detail: "d", verb: code == "budget" ? "raise-cap" : "resume"),
                                state: state)
        }
        let inbox = [supItem("c1", session: "s1", at: "t"), guardItem("breaker", "open"), guardItem("budget", "open")]
        runner.expect(SupervisorChat.budgetGuardrail(inbox)?.id, equals: "g-budget", "the budget item")
        runner.expect(SupervisorChat.budgetGuardrail([guardItem("breaker", "open")])?.id, equals: nil, "a breaker is the pane's, not the chat's")
        runner.expect(SupervisorChat.budgetGuardrail([guardItem("budget", "resolved")])?.id, equals: nil, "a settled one is gone")
    }
    runner.test("the paused notice carries Resume, except at the cap where Raise cap… is the verb") {
        runner.expect(SupervisorChat.pausedNotice(supStatus(), budgetCard: false)?.headline, equals: nil, "not paused: no notice")
        runner.expect(SupervisorChat.pausedNotice(supStatus(run: "paused", pause: .init(reason: "user")), budgetCard: false)?.resume, equals: true, "user pause: Resume")
        runner.expect(SupervisorChat.pausedNotice(supStatus(run: "paused", pause: .init(reason: "kill")), budgetCard: false)?.resume, equals: true, "kill: Resume")
        let cap = supStatus(run: "paused", pause: .init(reason: "budget"))
        runner.expect(SupervisorChat.pausedNotice(cap, budgetCard: false)?.resume, equals: false, "cap without its card: a notice, no Resume")
        runner.expect(SupervisorChat.pausedNotice(cap, budgetCard: true)?.headline, equals: nil, "cap with its card: the card is the notice")
        runner.expect(SupervisorChat.waitingLine(paused: true), equals: "Waiting — the supervisor is paused", "paused")
        runner.expect(SupervisorChat.waitingLine(paused: false), equals: "Waiting for the next wake", "between wakes")
    }
    runner.test("VoiceOver reads the user's line as You and never reads the supervisor's as the user's") {
        let mine = SupervisorChatMessage(id: "m1", at: "a", from: "user", text: "merge flags")
        let reply = SupervisorChatMessage(id: "r1", at: "b", from: "supervisor", text: "That is your click.", wakeId: "w", origin: .init(messageIds: ["m1"]))
        let report = SupervisorChatMessage(id: "r2", at: "c", from: "supervisor", text: "flags is done.", kind: "report", wakeId: "w2", origin: .init(followId: "f1"))
        runner.expect(SupervisorChat.accessibilityLabel(mine, reportTab: nil), equals: "You: merge flags", "the user's")
        for (m, tab) in [(reply, nil as String?), (report, "flags")] {
            let label = SupervisorChat.accessibilityLabel(m, reportTab: tab)
            runner.expect(label.hasPrefix("Supervisor"), equals: true, "names the supervisor first: \(label)")
            runner.expect(label.hasPrefix("You"), equals: false, "never read as the user's: \(label)")
            runner.expect(label.contains("not from you"), equals: true, "says whose it is not: \(label)")
        }
        runner.expect(SupervisorChat.accessibilityLabel(report, reportTab: "flags"), equals: "Supervisor report on flags, not from you: flags is done.", "report")
    }
}

// MARK: - Cost popover: auth modes, plan-window clock, token breakdown (2026-10-31)

runner.suite("cost-display") {
    let now = Date(timeIntervalSince1970: 1_793_400_000)
    runner.test("a window past its refill time and not reported since is expired") {
        runner.expect(PlanWindowClock.isExpired(resetsAt: now.timeIntervalSince1970 - 60, lastReportedAt: now.addingTimeInterval(-3600), now: now), equals: true, "reset passed, last report before it")
        runner.expect(PlanWindowClock.isExpired(resetsAt: now.timeIntervalSince1970 - 60, lastReportedAt: now.addingTimeInterval(-10), now: now), equals: false, "re-reported after the reset")
        runner.expect(PlanWindowClock.isExpired(resetsAt: now.timeIntervalSince1970 + 60, lastReportedAt: now.addingTimeInterval(-3600), now: now), equals: false, "reset still ahead")
        runner.expect(PlanWindowClock.isExpired(resetsAt: nil, lastReportedAt: nil, now: now), equals: false, "no reset time: never expires on the clock")
    }
    runner.test("last reported reads as a short relative time") {
        runner.expect(PlanWindowClock.lastReported(now.addingTimeInterval(-20), now: now), equals: "last reported just now", "seconds")
        runner.expect(PlanWindowClock.lastReported(now.addingTimeInterval(-12 * 60), now: now), equals: "last reported 12m ago", "minutes")
        runner.expect(PlanWindowClock.lastReported(now.addingTimeInterval(-3 * 3600 - 60), now: now), equals: "last reported 3h ago", "hours")
        runner.expect(PlanWindowClock.lastReported(now.addingTimeInterval(-2 * 86_400), now: now), equals: "last reported 2d ago", "days")
    }
    runner.test("each auth mode says what its dollars are") {
        runner.expect(CostModeDisplay(key: "subscription").title, equals: "Claude plan · API-equivalent", "subscription")
        runner.expect(CostModeDisplay(key: "subscription").isBill, equals: false, "subscription is not a bill")
        runner.expect(CostModeDisplay(key: "anthropic-api").title, equals: "Anthropic API · billed", "API key")
        runner.expect(CostModeDisplay(key: "anthropic-api").isBill, equals: true, "API key is a bill")
        runner.expect(CostModeDisplay(key: "openrouter").title, equals: "OpenRouter · estimate", "OpenRouter")
        runner.expect(CostModeDisplay(key: "unknown").title, equals: "mode not recorded", "old entries")
        runner.expect(CostModeDisplay(key: "something-new").title, equals: "something-new", "an unrecognised mode is shown as sent")
    }
    runner.test("the plan's name comes from the SDK, shown as given, never from a list") {
        runner.expect(CostModeDisplay(key: "subscription", plan: "ultra").title, equals: "Claude plan · Ultra", "ultra")
        runner.expect(CostModeDisplay(key: "subscription", plan: "max").title, equals: "Claude plan · Max", "max")
        runner.expect(CostModeDisplay(key: "subscription", plan: "team_premium").title, equals: "Claude plan · Team Premium", "an unseen plan, title-cased")
        runner.expect(CostModeDisplay(key: "subscription", plan: "").title, equals: "Claude plan · API-equivalent", "empty plan name")
        runner.expect(CostModeDisplay(key: "anthropic-api", plan: "ultra").title, equals: "Anthropic API · billed", "a plan name never relabels a key")
    }
    runner.test("gateway and cloud-provider accounts are labelled, not billed") {
        runner.expect(CostModeDisplay(key: "gateway").title, equals: "Gateway · estimate", "gateway")
        runner.expect(CostModeDisplay(key: "cloud-provider").title, equals: "Cloud provider · estimate", "cloud")
        runner.expect(CostModeDisplay(key: "gateway").isBill, equals: false, "gateway is not MARVIN's bill to state")
        runner.expect(CostModeDisplay(key: "gateway").chip(0.5), equals: "~$0.50", "estimate prefix")
    }
    runner.test("the chip prefixes anything that is not a bill") {
        runner.expect(CostModeDisplay(key: "subscription").chip(1.84), equals: "≈$1.84", "api-equivalent")
        runner.expect(CostModeDisplay(key: "anthropic-api").chip(1.84), equals: "$1.84", "billed")
        runner.expect(CostModeDisplay(key: "openrouter").chip(0.004), equals: "~$0.0040", "estimate, sub-cent")
    }
    runner.test("input tokens are uncached + cache read + cache write, never just the first") {
        let t = TokenBreakdown(uncached: 46, cacheRead: 3_363_298, cacheWrite: 79_837, output: 12_058)
        runner.expect(t.totalInput, equals: 3_443_181, "total input")
        runner.expect(t.inputParts, equals: "46 new · 3.36M cache read · 79.8K cache write", "the split")
        runner.expect(TokenBreakdown.compact(1_353), equals: "1.4K", "no locale grouping that reads as a decimal")
    }
}

runner.suite("supervisor-rail-and-pause-banner") {
    runner.test("the rail entry opens the workspace in every mode and counts open items") {
        runner.expect(SupervisorRailEntry.make(mode: nil, openItems: 3) == nil, "no status, no icon")
        // Brief §13.8 — off opens the set-up form, so the button stays; no badge while off.
        let off = SupervisorRailEntry.make(mode: "off", openItems: 3)
        runner.expect(off != nil, "off still has the button")
        runner.expect(off?.badgeText == nil, "off, no badge")
        runner.expect(off?.label ?? "", equals: "Supervisor — off. Set up", "off says what a click does")
        let shadow = SupervisorRailEntry.make(mode: "shadow", openItems: 0)
        runner.expect(shadow?.badgeText == nil, "nothing open, no badge")
        runner.expect(shadow?.label ?? "", equals: "Supervisor", "plain label")
        let busy = SupervisorRailEntry.make(mode: "autonomous", openItems: 2)
        runner.expect(busy?.badgeText ?? "", equals: "2", "badge")
        runner.expect(busy?.label ?? "", equals: "Supervisor — 2 waiting for you", "spoken count")
        runner.expect(SupervisorRailEntry.make(mode: "shadow", openItems: 140)?.badgeText ?? "", equals: "99+", "clamped to the rail")
    }
    runner.test("the badge is the Needs you count of supervisor items") {
        func item(_ id: String, _ state: String) -> SupervisorInboxItem {
            SupervisorInboxItem(id: id, createdAt: "2026-10-31T10:00:00Z", sessionId: id == "t" ? nil : "s1", kind: "confirm",
                                escalatedBecause: .init(code: "human-only", label: "Only you can push"), state: state)
        }
        let items = [item("a", "open"), item("b", "open"), item("t", "open"), item("c", "resolved"), item("d", "dismissed")]
        let open = SupervisorInboxLayout(items: items, expandedTabs: []).total
        runner.expect(SupervisorRailEntry.make(mode: "shadow", openItems: open)?.badge ?? -1, equals: 3, "settled cards are not counted")
    }
    runner.test("no running job is Paused; a running job is waiting, named, with elapsed time") {
        let now = ISO8601DateFormatter().date(from: "2026-10-31T12:00:00Z")!
        runner.expect(PlanPauseBanner.make(jobs: [], now: now), equals: .paused, "no job")
        let build = BackgroundJobWait(id: "j1", command: "pnpm build", reason: "production build", startedAt: "2026-10-31T11:57:30.123Z")
        runner.expect(PlanPauseBanner.make(jobs: [build], now: now),
                      equals: .waitingOnJob(name: "production build", detail: "Running for 2 min · the tab resumes when it finishes"),
                      "named by its reason")
        let bare = BackgroundJobWait(id: "j2", command: "npx playwright test", reason: " ", startedAt: "not a date")
        runner.expect(PlanPauseBanner.make(jobs: [bare], now: now),
                      equals: .waitingOnJob(name: "npx playwright test", detail: "The tab resumes when it finishes"),
                      "no reason: the command; no parseable start: no elapsed time")
        runner.expect(PlanPauseBanner.make(jobs: [bare, build], now: now),
                      equals: .waitingOnJob(name: "production build", detail: "Running for 2 min · +1 more job · the tab resumes when it finishes"),
                      "the oldest job leads")
        runner.expect(PlanPauseBanner.elapsed(20), equals: "under a minute", "seconds")
        runner.expect(PlanPauseBanner.elapsed(3_900), equals: "1 h 5 min", "hours")
    }
}

runner.suite("supervisor-workspace") {
    func strip(_ st: SupervisorStatus?, feed: Bool = true, token: String? = nil) -> SupervisorStrip {
        SupervisorStrip.make(status: st, feedConnected: feed, tokenError: token, now: supNow, timeZone: supUTC)
    }
    runner.test("the inspector defaults to Tabs and never restores to Settings") {
        runner.expect(SupervisorInspectorSegment.restored(nil), equals: .tabs, "nothing stored")
        runner.expect(SupervisorInspectorSegment.restored("log"), equals: .log, "log restores")
        runner.expect(SupervisorInspectorSegment.restored("settings"), equals: .tabs, "settings is never the default")
        runner.expect(SupervisorInspectorSegment.restored("needs-you"), equals: .tabs, "no Needs you segment exists")
        runner.expect(SupervisorInspectorSegment.allCases.map(\.title), equals: ["Tabs", "Queue", "Log", "Settings"], "four segments, no inbox list")
        runner.expect(SupervisorInspectorSegment.restored("queue"), equals: .queue, "the queue segment restores")
    }
    runner.test("the right column is covered only while open and enabled") {
        runner.expect(SupervisorWorkspace.coversRightColumn(open: true, mode: "shadow"), equals: true, "enabled")
        runner.expect(SupervisorWorkspace.coversRightColumn(open: true, mode: "off"), equals: false, "off keeps the tab's Brain and chat")
        runner.expect(SupervisorWorkspace.coversRightColumn(open: false, mode: "autonomous"), equals: false, "closed")
        runner.expect(SupervisorWorkspace.coversRightColumn(open: true, mode: nil), equals: false, "unknown")
    }
    runner.test("the header's mode does not repeat the for-you count") {
        runner.expect(SupervisorWorkspace.headerMode(strip(supStatus(open: 2))), equals: "Shadow", "count dropped")
        let auto = supStatus(mode: "autonomous", autonomy: ["questions": "autonomous", "nudges": "autonomous"], open: 3)
        runner.expect(SupervisorWorkspace.headerMode(strip(auto)), equals: "Autonomous · 2 of 4", "categories kept")
        let waking = supStatus(run: "waking", currentWake: .init(wakeId: "w", startedAt: "2026-10-30T13:59:00Z", itemCount: 3))
        runner.expect(SupervisorWorkspace.headerMode(strip(waking)), equals: "Waking · 3 items", "items kept")
    }
    runner.test("disabling closes the workspace; starting does not") {
        runner.expect(SupervisorWorkspace.staysOpen(after: "shadow", "off"), equals: false, "disable closes it")
        runner.expect(SupervisorWorkspace.staysOpen(after: "off", "shadow"), equals: true, "start in shadow stays")
        runner.expect(SupervisorWorkspace.staysOpen(after: "shadow", "autonomous"), equals: true, "autonomy stays")
    }
    runner.test("the pane line: one short word, dropped when a chip says it") {
        runner.expect(SupervisorPaneLine.make(strip(nil)) == nil, "off: the off line instead")
        let shadow = SupervisorPaneLine.make(strip(supStatus()))
        runner.expect(shadow?.word ?? "", equals: "Shadow", "shadow word")
        runner.expect(shadow?.showsPause ?? false, equals: true, "pause")
        runner.expect(shadow?.chip == nil, "no chip")
        let waking = SupervisorPaneLine.make(strip(supStatus(run: "waking", currentWake: .init(wakeId: "w", startedAt: "2026-10-30T13:59:00Z", itemCount: 3))))
        runner.expect(waking?.word == nil, "waking: the spinner and Kill say it")
        runner.expect(waking?.chip, equals: .kill, "Kill during a wake (advisor condition 5)")
        runner.expect(waking?.showsPause ?? false, equals: true, "pause stays beside Kill")
        let paused = SupervisorPaneLine.make(strip(supStatus(run: "paused", pause: .init(reason: "user", at: "2026-10-30T13:50:00Z"))))
        runner.expect(paused?.word == nil, "paused: the glyph and Resume say it")
        runner.expect(paused?.chip, equals: .resume(enabled: true), "Resume")
        runner.expect(paused?.showsPause ?? true, equals: false, "no Pause while paused")
        let cap = SupervisorPaneLine.make(strip(supStatus(run: "paused", pause: .init(reason: "budget", at: nil), spent: 10, cap: 10, level: "reached")))
        runner.expect(cap?.word ?? "", equals: "At daily cap", "at the cap")
        runner.expect(cap?.chip == nil, "Raise cap lives on the guardrail row, not the line")
        let near = SupervisorPaneLine.make(strip(supStatus(spent: 8.4, cap: 10, level: "near")))
        runner.expect(near?.word == nil, "near the cap: the meter replaces the word")
        runner.expect(near?.meter?.level ?? "", equals: "near", "orange meter")
        runner.expect(SupervisorPaneLine.make(strip(supStatus(), feed: false))?.word ?? "", equals: "Reconnecting", "disconnected")
        runner.expect(SupervisorPaneLine.make(strip(supStatus(), token: "/x/token"))?.showsPause ?? true, equals: false, "no control, no pause")
        for w in SupervisorPaneLine.words { runner.expect(w.count <= 12, "\(w) fits at 260 pt") }
        runner.expect((shadow?.sentence ?? "").hasPrefix("Shadow"), "the full sentence is the help and the VoiceOver value")
    }
    runner.test("the Brain re-targeted: existing profiles only, captions in words") {
        let idle = SupervisorBrainFace.make(strip: strip(supStatus()), status: supStatus(), openTabs: 6, following: ["fix-flags"], now: supNow, timeZone: supUTC)
        runner.expect(idle.profile, equals: .idle, "idle")
        runner.expect(idle.state, equals: "idle", "state")
        runner.expect(idle.summary, equals: "watching 4 of 6 · woke 2m ago · following fix-flags", "summary; the long follow title truncates last")
        let wakingStatus = supStatus(run: "waking", currentWake: .init(wakeId: "w", startedAt: "2026-10-30T13:59:00Z", itemCount: 3))
        let waking = SupervisorBrainFace.make(strip: strip(wakingStatus), status: wakingStatus, openTabs: 6, following: [], now: supNow, timeZone: supUTC)
        runner.expect(waking.profile, equals: .thinking, "a wake thinks")
        runner.expect(waking.state, equals: "waking · 3 items", "items")
        let pausedStatus = supStatus(run: "paused", pause: .init(reason: "user", at: "2026-10-30T13:50:00Z"), queued: 3)
        let paused = SupervisorBrainFace.make(strip: strip(pausedStatus), status: pausedStatus, openTabs: 6, following: [], now: supNow, timeZone: supUTC)
        runner.expect(paused.profile, equals: .idle, "paused is idle, no new profile")
        runner.expect(paused.still, equals: true, "drawn through the Reduce Motion path")
        runner.expect(paused.summary, equals: "paused by you 13:50 · 3 events queued", "summary from the strip")
        let capStatus = supStatus(run: "paused", pause: .init(reason: "budget", at: nil), spent: 10, cap: 10, level: "reached")
        let cap = SupervisorBrainFace.make(strip: strip(capStatus), status: capStatus, openTabs: 6, following: [], now: supNow, timeZone: supUTC)
        runner.expect(cap.state, equals: "paused · daily cap", "cap")
        runner.expect(cap.glyph ?? "", equals: "exclamationmark.triangle.fill", "a glyph, not only colour")
        let failed = SupervisorBrainFace.make(strip: strip(supStatus(health: "failed")), status: supStatus(health: "failed"), openTabs: 6, following: [], now: supNow, timeZone: supUTC)
        runner.expect(failed.profile, equals: .error, "failed")
        let disc = SupervisorBrainFace.make(strip: strip(supStatus(), feed: false), status: supStatus(), openTabs: 6, following: [], now: supNow, timeZone: supUTC)
        runner.expect(disc.state, equals: "unknown", "numbers hidden while disconnected")
        runner.expect(disc.summary.contains("$"), equals: false, "no stale money")
        runner.expect(idle.accessibilityValue.hasPrefix("idle."), "spoken in words")
    }
}

// MARK: - Supervisor model picker (the Settings block's inline pick)

runner.suite("supervisor-model-picker") {
    let live: [SupervisorModelPicker.Entry] = [
        .init(id: "claude-haiku-5-5", displayName: "Haiku 5.5", tier: "haiku"),
        .init(id: "claude-opus-5-5", displayName: "Opus 5.5", tier: "opus"),
        .init(id: "claude-sonnet-5-5", displayName: "Sonnet 5.5", tier: "sonnet"),
        .init(id: "qwen/qwen3-coder", displayName: "Qwen3 Coder", tier: "other"),
    ]
    func status(_ model: String) -> SupervisorStatus? {
        let json = #"{"state":{},"status":{"projectId":"p","revision":3,"mode":"shadow","autonomy":{"questions":"shadow","nudges":"shadow","posture":"shadow","confirms":"shadow"},"run":"idle","pause":null,"currentWake":null,"queuedEvents":0,"lastWake":null,"health":"ok","watchedTabs":1,"openEscalations":0,"budget":{"capUsd":10,"spentUsd":0,"resetsAt":"2026-10-31T00:00:00Z","level":"ok"},"model":\#(model)}}"#
        return SupervisorStatus.decodeEnvelope(Data(json.utf8))
    }
    runner.test("the status carries the stored choice, null on the default") {
        runner.expect(status(#"{"role":"supervisor","resolved":"claude-sonnet-5-5","label":"Sonnet 5.5","choice":null}"#)?.model?.choice,
                      equals: nil, "default")
        runner.expect(status(#"{"role":"supervisor","resolved":"claude-opus-5-5","label":"Opus 5.5","choice":"claude-opus-5-5"}"#)?.model?.choice,
                      equals: "claude-opus-5-5", "picked")
        runner.expect(status(#"{"role":"supervisor","resolved":"claude-opus-5-5","label":"Opus 5.5"}"#)?.model?.choice,
                      equals: nil, "an older sidecar sends no choice")
    }
    runner.test("rows group by tier in the Models dialog's order, and skip empty tiers") {
        let groups = SupervisorModelPicker.groups(live)
        runner.expect(groups.map(\.tier), equals: ["opus", "sonnet", "haiku", "other"], "order")
        runner.expect(SupervisorModelPicker.groups(live.filter { $0.tier == "sonnet" }).map(\.tier), equals: ["sonnet"], "only what exists")
    }
    runner.test("the default row names what it resolves to only while the default is in force") {
        let onDefault = SupervisorStatus.Model(resolved: "claude-sonnet-5-5", label: "Sonnet 5.5", choice: nil)
        let picked = SupervisorStatus.Model(resolved: "claude-opus-5-5", label: "Opus 5.5", choice: "claude-opus-5-5")
        runner.expect(SupervisorModelPicker.defaultTitle(onDefault), equals: "Default · Sonnet 5.5", "on the default")
        runner.expect(SupervisorModelPicker.defaultTitle(picked), equals: "Default", "a pick is not the default")
        runner.expect(SupervisorModelPicker.defaultTitle(nil), equals: "Default", "unknown")
    }
    runner.test("selection is the stored choice, so Default can be selected while a tier row shares its model") {
        runner.expect(SupervisorModelPicker.selection(SupervisorStatus.Model(resolved: "claude-sonnet-5-5", label: "Sonnet 5.5", choice: nil)),
                      equals: nil, "default selects the default row")
        runner.expect(SupervisorModelPicker.selection(SupervisorStatus.Model(resolved: "claude-sonnet-5-5", label: "Sonnet 5.5", choice: "claude-sonnet-5-5")),
                      equals: "claude-sonnet-5-5", "an explicit pick of the same model selects its own row")
    }
    runner.test("a stored choice the provider no longer lists is kept visible, not silently dropped") {
        let stale = SupervisorModelPicker.staleEntry(choice: "claude-opus-4-1", in: live)
        runner.expect(stale?.id, equals: "claude-opus-4-1", "kept")
        runner.expect(stale?.displayName, equals: "claude-opus-4-1 · not in this provider's list", "named as stale")
        runner.expect(SupervisorModelPicker.staleEntry(choice: "claude-opus-5-5", in: live) == nil, "listed: nothing extra")
        runner.expect(SupervisorModelPicker.staleEntry(choice: nil, in: live) == nil, "default: nothing extra")
    }
    runner.test("arrow keys walk the rows in the order they are drawn, and stop at the ends") {
        let keys = SupervisorModelPicker.keys(live)
        runner.expect(keys, equals: ["", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "qwen/qwen3-coder"], "Default first, then tier order")
        runner.expect(SupervisorModelPicker.step(from: "", by: 1, in: keys), equals: "claude-opus-5-5", "down")
        runner.expect(SupervisorModelPicker.step(from: "claude-haiku-5-5", by: -1, in: keys), equals: "claude-sonnet-5-5", "up")
        runner.expect(SupervisorModelPicker.step(from: "", by: -1, in: keys), equals: "", "top stops")
        runner.expect(SupervisorModelPicker.step(from: "qwen/qwen3-coder", by: 1, in: keys), equals: "qwen/qwen3-coder", "bottom stops")
        runner.expect(SupervisorModelPicker.step(from: nil, by: 1, in: keys), equals: "", "no cursor starts at Default")
        runner.expect(SupervisorModelPicker.cursorKey(choice: nil), equals: "", "Default is the empty key")
        runner.expect(SupervisorModelPicker.modelID(forKey: ""), equals: nil, "empty key picks the default")
        runner.expect(SupervisorModelPicker.modelID(forKey: "claude-opus-5-5"), equals: "claude-opus-5-5", "an id picks itself")
    }
    runner.test("what VoiceOver reads, and the help the pick carries") {
        runner.expect(SupervisorModelPicker.accessibilityLabel, equals: "Supervisor model", "label")
        runner.expect(SupervisorModelPicker.help, equals: "Applies from the next wake. Every project's supervisor uses it.", "help")
    }
}

// MARK: - Supervisor effort picker (beside the model chip)

runner.suite("supervisor-effort-picker") {
    func status(_ effort: String) -> SupervisorStatus? {
        let json = #"{"state":{},"status":{"projectId":"p","revision":3,"mode":"shadow","autonomy":{"questions":"shadow","nudges":"shadow","posture":"shadow","confirms":"shadow"},"run":"idle","pause":null,"currentWake":null,"queuedEvents":0,"lastWake":null,"health":"ok","watchedTabs":1,"openEscalations":0,"budget":{"capUsd":10,"spentUsd":0,"resetsAt":"2026-10-31T00:00:00Z","level":"ok"},"model":{"role":"supervisor","resolved":"claude-sonnet-5-5","label":"Sonnet 5.5","choice":null\#(effort)}}}"#
        return SupervisorStatus.decodeEnvelope(Data(json.utf8))
    }
    let sonnetMax = status(#","effort":{"choice":"max","resolved":null,"options":["low","medium","high"],"fellBack":true}"#)?.model?.effort
    let opusHigh = status(#","effort":{"choice":"high","resolved":"high","options":["low","medium","high","xhigh","max"],"fellBack":false}"#)?.model?.effort
    let onDefault = status(#","effort":{"choice":null,"resolved":null,"options":["low","medium","high"],"fellBack":false}"#)?.model?.effort

    runner.test("the status carries the effort block; an older sidecar sends none") {
        runner.expect(opusHigh?.choice, equals: "high", "choice")
        runner.expect(opusHigh?.options, equals: ["low", "medium", "high", "xhigh", "max"], "the model's rungs")
        runner.expect(sonnetMax?.fellBack, equals: true, "fell back")
        runner.expect(status("")?.model?.effort == nil, "no block, no effort control state")
    }
    runner.test("rows are Default, then only the rungs this model can run") {
        runner.expect(SupervisorEffortPicker.keys(onDefault), equals: ["", "low", "medium", "high"], "a Sonnet-class model")
        runner.expect(SupervisorEffortPicker.keys(opusHigh), equals: ["", "low", "medium", "high", "xhigh", "max"], "an Opus-class model")
        runner.expect(SupervisorEffortPicker.keys(nil), equals: [""], "unknown: Default only")
    }
    runner.test("the chip names the choice, and a choice the model cannot run reads as Default") {
        runner.expect(SupervisorEffortPicker.chipTitle(opusHigh), equals: "High", "chosen")
        runner.expect(SupervisorEffortPicker.chipTitle(onDefault), equals: "Default", "default")
        runner.expect(SupervisorEffortPicker.chipTitle(sonnetMax), equals: "Default", "fell back")
        runner.expect(SupervisorEffortPicker.chipTitle(nil), equals: "Default", "unknown")
        runner.expect(SupervisorEffortPicker.title(forKey: "xhigh"), equals: "XHigh", "xhigh")
    }
    runner.test("a fallback is said, with the way out; no other state has a notice") {
        runner.expect(SupervisorEffortPicker.fallbackNotice(sonnetMax),
                      equals: "Max isn't available on this model, so the supervisor runs on Default. Pick another model or effort.", "says so")
        runner.expect(SupervisorEffortPicker.fallbackNotice(opusHigh) == nil, "fits")
        runner.expect(SupervisorEffortPicker.fallbackNotice(onDefault) == nil, "default")
        runner.expect(SupervisorEffortPicker.fallbackNotice(nil) == nil, "unknown")
    }
    runner.test("selection is the stored choice, so the row stays marked while the model cannot run it") {
        runner.expect(SupervisorEffortPicker.selection(sonnetMax), equals: "max", "kept")
        runner.expect(SupervisorEffortPicker.selection(onDefault), equals: nil, "default")
        runner.expect(SupervisorEffortPicker.cursorKey(choice: nil), equals: "", "Default is the empty key")
        runner.expect(SupervisorEffortPicker.effort(forKey: ""), equals: nil, "empty key picks Default")
        runner.expect(SupervisorEffortPicker.effort(forKey: "high"), equals: "high", "a rung picks itself")
    }
    runner.test("arrow keys stop at the ends; the cursor starts on the current choice so a stray Return changes nothing") {
        let keys = SupervisorEffortPicker.keys(opusHigh)
        runner.expect(SupervisorEffortPicker.cursorKey(choice: opusHigh?.choice), equals: "high", "starts on the choice")
        runner.expect(SupervisorEffortPicker.step(from: "high", by: 1, in: keys), equals: "xhigh", "down")
        runner.expect(SupervisorEffortPicker.step(from: "", by: -1, in: keys), equals: "", "top stops")
        runner.expect(SupervisorEffortPicker.step(from: "max", by: 1, in: keys), equals: "max", "bottom stops")
    }
    runner.test("what VoiceOver reads, and the help the pick carries") {
        runner.expect(SupervisorEffortPicker.accessibilityLabel, equals: "Supervisor effort", "label")
        runner.expect(SupervisorEffortPicker.help,
                      equals: "How hard it thinks. Applies from the next wake. Every project's supervisor uses it; higher effort costs more.", "help")
    }
}

// MARK: - Models dialog: write only the rows the user changed

runner.suite("helper-role-changes") {
    runner.test("only the rows the user changed are written, so a stale row cannot undo another surface's pick") {
        // The dialog opened with the supervisor on opus; the Supervisor workspace then picked sonnet.
        // The dialog's own copy of that row is untouched, so it must not be written back.
        let saved = ["supervisor": "claude-opus-5-5", "scout": "claude-haiku-5-5"]
        let chosen = ["supervisor": "claude-opus-5-5", "scout": "claude-sonnet-5-5"]
        runner.expect(HelperRoleChanges.changes(saved: saved, chosen: chosen),
                      equals: [.init(role: "scout", model: "claude-sonnet-5-5")], "only scout")
    }
    runner.test("clearing a row is a change to the default, and a new pick is a change") {
        let saved = ["scout": "claude-haiku-5-5"]
        let chosen = ["practiceDraft": "claude-opus-5-5"]
        runner.expect(HelperRoleChanges.changes(saved: saved, chosen: chosen),
                      equals: [.init(role: "practiceDraft", model: "claude-opus-5-5"), .init(role: "scout", model: nil)],
                      "sorted by role: the pick, and the cleared row back to default")
    }
    runner.test("nothing changed, nothing written") {
        let same = ["scout": "claude-haiku-5-5"]
        runner.expect(HelperRoleChanges.changes(saved: same, chosen: same).isEmpty, "no changes")
        runner.expect(HelperRoleChanges.changes(saved: [:], chosen: [:]).isEmpty, "empty")
    }
}

// MARK: - ProjectNotices (ADR-0131)

runner.suite("ProjectNotices") {
    runner.test("postable trims, folds line breaks, and refuses empty or over-long text") {
        runner.expect(ProjectNotices.postable("  the test machine moved \n at a new address "), equals: "the test machine moved at a new address", "folded")
        runner.expect(ProjectNotices.postable("   \n "), equals: nil, "empty")
        runner.expect(ProjectNotices.postable(String(repeating: "x", count: ProjectNotices.maxChars)) != nil, "exactly the limit")
        runner.expect(ProjectNotices.postable(String(repeating: "x", count: ProjectNotices.maxChars + 1)), equals: nil, "over the limit")
    }
    runner.test("the list decodes, and a malformed body is nil") {
        let json = #"{"notices":[{"id":"n-1","text":"hi","createdAt":"2026-11-11T10:00:00.000Z","expiresAt":"2026-11-12T10:00:00.000Z","author":"supervisor"}]}"#
        let list = ProjectNotices.decodeList(Data(json.utf8))
        runner.expect(list?.count, equals: 1, "one notice")
        runner.expect(list?.first.map(ProjectNotices.authorLabel), equals: "Supervisor", "author")
        runner.expect(ProjectNotices.decodeList(Data("nope".utf8)) == nil, "malformed")
    }
    runner.test("remaining names the largest whole unit") {
        let n = ProjectNotice(id: "n", text: "t", createdAt: "2026-11-11T10:00:00.000Z", expiresAt: "2026-11-12T10:00:00.000Z", author: "user")
        let start = ProjectNotices.date(n.createdAt)!
        runner.expect(ProjectNotices.remaining(n, now: start), equals: "1 d left", "a day")
        runner.expect(ProjectNotices.remaining(n, now: start.addingTimeInterval(20 * 3_600)), equals: "4 h left", "hours")
        runner.expect(ProjectNotices.remaining(n, now: start.addingTimeInterval(24 * 3_600 - 600)), equals: "10 min left", "minutes")
        runner.expect(ProjectNotices.remaining(n, now: start.addingTimeInterval(25 * 3_600)), equals: "expired", "expired")
        runner.expect(ProjectNotices.authorLabel(n), equals: "You", "user author")
    }
    runner.test("lifetimes are 1 hour, 24 hours and 7 days") {
        runner.expect(ProjectNoticeLifetime.allCases.map(\.hours), equals: [1, 24, 168], "hours")
    }
}

// ADR-0133 — the approved queue as values: the card, the workspace's view, the selection.
runner.suite("supervisor-queue") {
    let entriesCard = #"""
    {"items":[{"id":"i1","revision":1,"createdAt":"2026-11-11T10:00:00.000Z","sessionId":null,"kind":"queue",
      "escalatedBecause":{"code":"human-only","label":"Opening tabs from a list is the user's act"},
      "grounds":[],"actions":[{"id":"approve","label":"Approve all","role":"consent","recommended":true,"requiresExpanded":false},
                              {"id":"approve-subset","label":"Approve selected…","role":"edit","recommended":false,"requiresExpanded":false},
                              {"id":"dismiss","label":"Dismiss","role":"dismiss","recommended":false,"requiresExpanded":false}],
      "queue":{"kind":"entries","warnings":["This queue holds 6 entries and none names a scopeRef."],
        "entries":[{"id":"A","title":"Harvest","brief":"line 1\nline 2\nline 3\nline 4","posture":{"model":"claude-opus-5-5","thinkingMode":"high","permissionStrategy":"gated","mode":"plan"},"wider":["model"]},
                   {"id":"B","title":"Export","brief":"b","after":["A"],"scopeRef":{"path":"docs/plan.md","heading":"Wave 8"}},
                   {"id":"C","title":"Report","brief":"c"}]},
      "modeAtCreation":"shadow","state":"open","resolvedBy":null,"burstRank":0}]}
    """#
    func card() -> SupervisorQueueCard? { SupervisorInboxItem.decodeList(Data(entriesCard.utf8))?.first?.queue }

    runner.test("a queue item decodes its entries, warning and per-entry posture; other kinds carry no queue") {
        let c = card()
        runner.expect(c?.kind, equals: "entries", "kind")
        runner.expect(c?.entries?.map(\.id), equals: ["A", "B", "C"], "entries in the proposal's order")
        runner.expect(c?.entries?[0].wider, equals: ["model"], "the wider dimension is marked")
        runner.expect(c?.entries?[1].after, equals: ["A"], "after")
        runner.expect(c?.entries?[1].scopeRef?.heading, equals: "Wave 8", "scopeRef")
        runner.expect(c?.warnings?.count, equals: 1, "the no-scopeRef warning reaches the card")
        let plain = #"{"items":[{"id":"x","revision":1,"createdAt":"2026-11-11T10:00:00.000Z","sessionId":null,"kind":"confirm","escalatedBecause":{"code":"human-only","label":"l"},"grounds":[],"actions":[],"modeAtCreation":"shadow","state":"open"}]}"#
        runner.expect(SupervisorInboxItem.decodeList(Data(plain.utf8))?.first?.queue == nil, "no queue on a confirm")
    }
    runner.test("a guard card carries the whole command; a card kind this client does not know still decodes") {
        let long = "ssh runner true # " + String(repeating: "y", count: 400)
        let json = #"{"items":[{"id":"g","revision":1,"createdAt":"2026-11-11T10:00:00.000Z","sessionId":null,"kind":"queue","escalatedBecause":{"code":"human-only","label":"l"},"grounds":[],"actions":[],"queue":{"kind":"guard","command":"\#(long)","previous":"echo old"},"modeAtCreation":"shadow","state":"open"},{"id":"f","revision":1,"createdAt":"2026-11-11T10:00:00.000Z","sessionId":null,"kind":"queue-from-the-future","escalatedBecause":{"code":"human-only","label":"l"},"grounds":[],"actions":[],"queue":{"kind":"mystery"},"modeAtCreation":"shadow","state":"open"}]}"#
        let items = SupervisorInboxItem.decodeList(Data(json.utf8)) ?? []
        runner.expect(items.count, equals: 2, "both decode — an unknown kind is a string, not a crash")
        runner.expect(items[0].queue?.command, equals: long, "the command is not truncated")
        runner.expect(items[0].queue?.previous, equals: "echo old", "what it replaces")
        runner.expect(items[1].queue?.entries == nil && items[1].queue?.command == nil, "an unknown card kind carries nothing to act on")
        runner.expect(SupervisorInboxItem.glyph(forKind: "queue"), equals: "list.number", "queue glyph")
        runner.expect(SupervisorInboxItem.glyph(forKind: "queue-from-the-future"), equals: "hand.raised", "an unknown kind keeps the default glyph")
    }
    runner.test("the feed event decodes; an unknown event is still nil") {
        runner.expect(SupervisorFeedEvent.decode(name: "supervisor.queue", data: Data(#"{"projectId":"p","change":"approved"}"#.utf8)), equals: .queue(change: "approved"), "queue")
        runner.expect(SupervisorFeedEvent.decode(name: "supervisor.nonsense", data: Data("{}".utf8)) == nil, "unknown")
    }
    // ADR-0134 [6.6] — the standing merge.
    runner.test("merge: the feed event, the card and the view decode; unknown shapes do not crash") {
        runner.expect(SupervisorFeedEvent.decode(name: "supervisor.merge", data: Data(#"{"projectId":"p","change":"approved"}"#.utf8)), equals: .merge(change: "approved"), "merge event")
        let json = #"{"items":[{"id":"m","revision":1,"createdAt":"2026-11-11T10:00:00.000Z","sessionId":null,"kind":"queue","escalatedBecause":{"code":"human-only","label":"l"},"grounds":[],"actions":[],"queue":{"kind":"merge","proposal":{"target":"integration","gate":"pnpm test:full # long","timeoutMs":3000000,"holds":[{"pathGlob":"scripts/gate/**","window":{"from":"21:00","to":"07:00"}}],"validForHours":168,"timeZone":"Europe/Bucharest"},"replaces":{"target":"old","gate":"true"}},"modeAtCreation":"shadow","state":"open"}]}"#
        let items = SupervisorInboxItem.decodeList(Data(json.utf8)) ?? []
        runner.expect(items.count, equals: 1, "the merge card decodes")
        let p = items.first?.queue?.proposal
        runner.expect(p?.gate, equals: "pnpm test:full # long", "the gate command is whole")
        runner.expect(p?.holds.first?.window.to, equals: "07:00", "the hold window")
        runner.expect(items.first?.queue?.replaces?.target, equals: "old", "what it replaces")
        let lines = SupervisorMergePresentation.cardLines(p!, replaces: items.first?.queue?.replaces)
        runner.expect(lines.contains { $0.contains("never pushed, tagged or sent as a merge request") }, "the card says what it never does")
        runner.expect(lines.contains { $0.contains("scripts/gate/** only 21:00–07:00 (Europe/Bucharest)") }, "the zone is stated")
        runner.expect(lines.contains { $0.contains("50 minutes") }, "the time limit is stated")
        runner.expect(lines.contains { $0.contains("7 days") }, "the validity is stated")
        let view = #"{"authorisation":{"target":"integration","gate":"true","timeoutSeconds":600,"holds":[],"approvedAt":"2026-11-11T10:00:00.000Z","expiresAt":"2026-11-18T10:00:00.000Z","timeZone":"UTC","expired":false},"ended":null,"holds":[{"branch":"marvin/tab/a","reason":"wait","at":"2026-11-11T10:00:00.000Z","by":"supervisor"}],"branches":[{"branch":"marvin/tab/a","status":"merged","code":"merged","reason":"merged","at":"2026-11-11T10:00:00.000Z","prediction":"clean","gateExit":0,"commit":"abcdef0123456789","tab":"tab already closed","surprise":1},{"branch":"b","status":"from-the-future","code":"x","reason":"r","at":"2026-11-11T10:00:00.000Z"}],"running":null}"#
        let v = SupervisorMergeView.decode(Data(view.utf8))
        runner.expect(v?.authorisation?.gate, equals: "true", "authorisation")
        runner.expect(v?.branches.count, equals: 2, "branches, an unknown field ignored")
        runner.expect(SupervisorMergePresentation.rowState(v!.branches[1]).label, equals: "Skipped", "an unknown status reads as skipped")
        runner.expect(SupervisorMergePresentation.factsLine(v!.branches[0]), equals: "predicted clean · gate exit 0 · commit abcdef0123 · tab already closed", "facts")
        runner.expect(SupervisorMergePresentation.holdLine(v!.holds[0]), equals: "marvin/tab/a — held by the supervisor: wait", "who held what")
        runner.expect(SupervisorMergeView.decode(Data(#"{}"#.utf8))?.authorisation == nil, "an empty view is off")
    }
    runner.test("merge: the status line is shown at all times and says how it ended") {
        let now = ISO8601DateFormatter().date(from: "2026-11-11T10:00:00Z")!
        runner.expect(SupervisorMergePresentation.statusLine(nil, now: now), equals: "Standing merge: reading…", "reading")
        runner.expect(SupervisorMergePresentation.statusLine(SupervisorMergeView(), now: now), equals: "Standing merge: off — nothing merges without your click", "off")
        let a = SupervisorMergeView.Authorisation(target: "integration", gate: "g", timeoutSeconds: 60, holds: [], approvedAt: "2026-11-11T10:00:00Z", expiresAt: "2026-11-14T10:00:00Z", timeZone: "UTC", expired: false)
        runner.expect(SupervisorMergePresentation.statusLine(SupervisorMergeView(authorisation: a), now: now), equals: "Standing merge into integration · expires in 3 days", "on")
        let e = SupervisorMergeView.Ended(why: "revoked", at: "2026-11-11T10:00:00Z", target: "integration")
        runner.expect(SupervisorMergePresentation.statusLine(SupervisorMergeView(ended: e), now: now), equals: "Standing merge into integration: revoked — nothing merges without your click", "revoked")
        runner.expect(SupervisorMergePresentation.expiryText("2026-11-11T09:00:00Z", now: now), equals: "expired", "past")
        runner.expect(SupervisorMergePresentation.expiryText("2026-11-11T12:00:00Z", now: now), equals: "expires in 2 h", "hours")
    }
    runner.test("merge: the form checks what the server checks; holds parse line by line; bodies are the user's acts") {
        runner.expect(SupervisorMergePresentation.formError(target: "integration", gate: "make test", validDays: 7, timeoutMinutes: 90) == nil, "a good form")
        runner.expect(SupervisorMergePresentation.formError(target: " ", gate: "x", validDays: 7, timeoutMinutes: 90) != nil, "no target")
        runner.expect(SupervisorMergePresentation.formError(target: "marvin/tab/x", gate: "x", validDays: 7, timeoutMinutes: 90) != nil, "not a tab branch")
        runner.expect(SupervisorMergePresentation.formError(target: "t", gate: "", validDays: 7, timeoutMinutes: 90) != nil, "no gate")
        runner.expect(SupervisorMergePresentation.formError(target: "t", gate: "x", validDays: 15, timeoutMinutes: 90) != nil, "more than 14 days")
        runner.expect(SupervisorMergePresentation.formError(target: "t", gate: "x", validDays: 7, timeoutMinutes: 0) != nil, "timeout out of range")
        let ok = SupervisorMergePresentation.parseHolds("scripts/gate/** | 21:00-07:00\n\n docs/** | 09:00-17:30 ")
        runner.expect(ok.error == nil && ok.holds.count == 2, "two rules")
        runner.expect(ok.holds[1].window.to, equals: "17:30", "trimmed")
        for bad in ["no bar", "a | 9am-10pm", "a | 21:00-21:00", "| 21:00-07:00", "a | 25:00-07:00"] {
            runner.expect(SupervisorMergePresentation.parseHolds(bad).error != nil, "refused: \(bad)")
        }
        let body = SupervisorMergePresentation.proposeBody(projectId: "p", target: " integration ", gate: " make test ", validDays: 99, timeoutMinutes: 999, holds: ok.holds)
        runner.expect(body["action"] as? String, equals: "propose", "propose")
        runner.expect(body["target"] as? String, equals: "integration", "trimmed target")
        runner.expect(body["validForHours"] as? Int, equals: 14 * 24, "clamped to 14 days")
        runner.expect(body["timeoutSeconds"] as? Int, equals: 240 * 60, "clamped to 4 hours")
        runner.expect(SupervisorMergePresentation.revokeBody(projectId: "p")["action"] as? String, equals: "revoke", "revoke")
        runner.expect(SupervisorMergePresentation.releaseHoldBody(projectId: "p", branch: "b")["branch"] as? String, equals: "b", "release")
        runner.expect(SupervisorMergePresentation.retryBody(projectId: "p")["action"] as? String, equals: "retry", "retry")
    }
    runner.test("merge: a fast-forward waiting for the checkout is named, with the pass's own words") {
        let w = SupervisorMergeView.Branch(branch: "b", status: "waiting", code: "checkout-busy", reason: "tested and ready — waiting to fast-forward integration: uncommitted changes", at: "2026-11-11T10:00:00Z", prediction: nil, gateExit: 0, commit: nil, report: nil, reported: nil, tab: nil)
        let v = SupervisorMergeView(branches: [w])
        runner.expect(SupervisorMergePresentation.waitingForCheckout(v)?.branch, equals: "b", "found")
        runner.expect(SupervisorMergePresentation.rowState(w).label, equals: "Waiting", "waiting")
        runner.expect(SupervisorMergePresentation.summary(v), equals: "0 merged · 1 waiting or held", "summary")
    }
    runner.test("selection: all by default, order is the card's, a subset names its ids, orphans block approval") {
        var s = SupervisorQueueSelection(card: card()!)
        runner.expect(s.isAll, "all ticked at first")
        runner.expect(s.action.actionId, equals: "approve", "the whole list is one action")
        runner.expect(s.buttonTitle, equals: "Approve all (3)", "title")
        s.toggle("C"); s.toggle("A")
        runner.expect(s.isAll == false, "a subset")
        runner.expect(s.orphans, equals: ["B"], "B comes after A, which is not ticked")
        runner.expect(s.canApprove == false, "an entry that would never open cannot be approved")
        s.toggle("A")
        runner.expect(s.canApprove, "ticking the predecessor lifts it")
        runner.expect(s.action.actionId, equals: "approve-subset", "a subset is its own action")
        runner.expect(s.action.edits?["ids"] as? [String], equals: ["A", "B"], "ids in the card's order, however they were ticked")
        runner.expect(s.buttonTitle, equals: "Approve 2 of 3", "subset title")
        s.toggle("nope")
        runner.expect(s.count, equals: 2, "an id that is not on the card is ignored")
        s.toggle("A"); s.toggle("B")
        runner.expect(s.canApprove == false, "nothing ticked approves nothing")
    }
    let queueJSON = #"""
    {"cap":3,"effectiveCap":1,"capLowered":{"from":3,"to":1,"reason":"the test machine is unreachable","at":"2026-11-11T10:00:00.000Z"},
     "guard":{"command":"ssh runner true","approvedAt":"2026-11-11T09:00:00.000Z"},
     "guardLast":{"at":"2026-11-11T10:01:00.000Z","ok":false,"exitCode":7,"timedOut":false},
     "entries":[
      {"id":"D","title":"Old one","briefHead":"d","status":"opened","position":null,"after":[],"scopeRef":null,"wider":[],"approvedAt":"2026-11-10T10:00:00.000Z","expiresAt":"2026-11-17T10:00:00.000Z","openedAt":"2026-11-10T11:00:00.000Z","openedSessionId":"s1","hold":null,"blocked":null},
      {"id":"B","title":"Export","briefHead":"b","status":"queued","position":2,"after":["A"],"scopeRef":null,"wider":[],"approvedAt":"2026-11-11T09:00:00.000Z","expiresAt":"2026-11-18T09:00:00.000Z","openedAt":null,"openedSessionId":null,"hold":null,"blocked":{"code":"after","reason":"waiting for \"A\" (marvin/tab/a) to be merged","at":"2026-11-11T10:00:00.000Z"}},
      {"id":"A","title":"Harvest","briefHead":"a","status":"queued","position":1,"after":[],"scopeRef":null,"wider":[],"approvedAt":"2026-11-11T09:00:00.000Z","expiresAt":"2026-11-18T09:00:00.000Z","openedAt":null,"openedSessionId":null,"hold":null,"blocked":null},
      {"id":"C","title":"Report","briefHead":"c","status":"queued","position":3,"after":[],"scopeRef":{"path":"docs/plan.md","heading":"Wave 8"},"wider":[],"approvedAt":"2026-11-11T09:00:00.000Z","expiresAt":"2026-11-18T09:00:00.000Z","openedAt":null,"openedSessionId":null,"hold":{"reason":"the plan deferred it","at":"2026-11-11T10:00:00.000Z"},"blocked":null},
      {"id":"E","title":"Stuck","briefHead":"e","status":"failed","position":null,"after":[],"scopeRef":null,"wider":[],"approvedAt":"2026-11-11T08:00:00.000Z","expiresAt":"2026-11-18T08:00:00.000Z","openedAt":null,"openedSessionId":null,"hold":null,"blocked":{"code":"interrupted","reason":"an earlier opening did not finish","at":"2026-11-11T10:00:00.000Z"}}]}
    """#
    runner.test("the queue view decodes (the guard key is a Swift keyword) and says order, cap, guard and every hold") {
        let q = SupervisorQueueView.decode(Data(queueJSON.utf8))!
        runner.expect(q.guardRef?.command, equals: "ssh runner true", "the guard command, whole")
        runner.expect(SupervisorQueuePresentation.capLine(q), equals: "Cap 3 · lowered to 1: the test machine is unreachable", "a lowered cap names the alarm")
        runner.expect(SupervisorQueuePresentation.guardLine(q), equals: "Last run: exit 7 — the queue is held.", "the guard's last run")
        runner.expect(SupervisorQueuePresentation.summary(q), equals: "3 queued · 2 held", "summary")
        runner.expect(SupervisorQueuePresentation.ordered(q.entries).map(\.id), equals: ["A", "B", "C", "E", "D"], "pending in approval order, then the settled")
        let states = Dictionary(uniqueKeysWithValues: q.entries.map { ($0.id, SupervisorQueuePresentation.rowState($0)) })
        runner.expect(states["A"]?.label, equals: "Next", "the first free entry is next")
        runner.expect(states["B"]?.label, equals: "Waiting", "after is a wait")
        runner.expect(states["B"]?.reason, equals: #"waiting for "A" (marvin/tab/a) to be merged"#, "with its reason")
        runner.expect(states["C"]?.label, equals: "Held", "a supervisor hold")
        runner.expect(states["C"]?.reason, equals: "the plan deferred it", "reads the hold's reason")
        runner.expect(states["E"]?.tone, equals: .needsYou, "a failed opening needs the user")
        runner.expect(states["D"]?.label, equals: "Opened", "opened")
    }
    runner.test("an unlowered cap, an absent guard and an empty queue read plainly") {
        let q = SupervisorQueueView(cap: 1)
        runner.expect(SupervisorQueuePresentation.capLine(q), equals: "Cap 1", "plain cap")
        runner.expect(SupervisorQueuePresentation.guardLine(q), equals: "No guard command. Tabs open as soon as a slot is free.", "no guard")
        runner.expect(SupervisorQueuePresentation.summary(q), equals: "Nothing queued", "empty")
        runner.expect(SupervisorQueueView.decode(Data("nope".utf8)) == nil, "malformed")
    }
    runner.test("the user's cap steps within 0…20 and the bodies carry only the user's own settings") {
        runner.expect(SupervisorQueuePresentation.steppedCap(20, by: 1), equals: 20, "ceiling")
        runner.expect(SupervisorQueuePresentation.steppedCap(0, by: -1), equals: 0, "floor")
        let cap = SupervisorQueuePresentation.capBody(projectId: "p", cap: 99)
        runner.expect(cap["cap"] as? Int, equals: 20, "clamped")
        runner.expect(cap["action"] as? String, equals: "cap", "action")
        runner.expect(SupervisorQueuePresentation.proposeGuardBody(projectId: "p", command: "  true \n")["command"] as? String, equals: "true", "trimmed; it raises a card, it sets nothing")
        let actions = [SupervisorQueuePresentation.restoreCapBody(projectId: "p"), SupervisorQueuePresentation.releaseBody(projectId: "p", id: "A"), SupervisorQueuePresentation.removeBody(projectId: "p", id: "A")].compactMap { $0["action"] as? String }
        runner.expect(actions, equals: ["restore-cap", "release", "remove"], "no body approves an entry — that is the card's click")
    }
}

runner.suite("session-finished-review") {
    func entry(_ f: (inout SessionEntry) -> Void) -> SessionEntry { var e = SessionEntry(id: "s"); f(&e); return e }
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    runner.test("an unreviewed turn that ended with a result is finished; once reviewed it is done or idle as before") {
        let scopeMet = entry { $0.isDone = true; $0.lastOutcome = .completed }
        runner.expect(SessionRowStateDeriver.derive(scopeMet, unreviewed: true), equals: SessionRowState.finished, "scope met, unreviewed")
        runner.expect(SessionRowStateDeriver.derive(scopeMet, unreviewed: false), equals: SessionRowState.done, "scope met, reviewed")
        let plain = entry { $0.lastOutcome = .completed }
        runner.expect(SessionRowStateDeriver.derive(plain, unreviewed: true), equals: SessionRowState.finished, "a completed turn is a result too")
        runner.expect(SessionRowStateDeriver.derive(plain, unreviewed: false), equals: SessionRowState.idle, "reviewed, idle")
        runner.expect(SessionRowStateDeriver.derive(plain), equals: SessionRowState.idle, "the default asks for nothing new")
    }
    runner.test("everything with its own action outranks finished, and a stopped turn is not a result") {
        runner.expect(SessionRowStateDeriver.derive(entry { $0.lastOutcome = .completed; $0.liveTurnId = "t" }, unreviewed: true), equals: SessionRowState.working, "live")
        runner.expect(SessionRowStateDeriver.derive(entry { $0.lastOutcome = .completed; $0.waitingOn = .init(kind: "job") }, unreviewed: true), equals: SessionRowState.waiting, "waiting")
        runner.expect(SessionRowStateDeriver.derive(entry { $0.lastOutcome = .error }, unreviewed: true), equals: SessionRowState.failed, "failed")
        runner.expect(SessionRowStateDeriver.derive(entry { $0.lastOutcome = .error; $0.interrupted = true }, unreviewed: true), equals: SessionRowState.interrupted, "interrupted")
        runner.expect(SessionRowStateDeriver.derive(entry { $0.lastOutcome = .completed; $0.attention = .init(kind: "prose-question", excerpt: "?") }, unreviewed: true), equals: SessionRowState.needsYou(1), "a question")
        runner.expect(SessionRowStateDeriver.derive(entry { $0.lastOutcome = .cancelled }, unreviewed: true), equals: SessionRowState.idle, "Stop is not a result")
        runner.expect(SessionRowStateDeriver.derive(entry { _ in }, unreviewed: true), equals: SessionRowState.idle, "nothing ever ran")
    }
    runner.test("finished sorts after failed and before waiting, and never folds into the idle group") {
        let ranks = [SessionRowState.done, .idle, .waiting, .finished, .failed].sorted { $0.sortRank < $1.sortRank }
        runner.expect(ranks == [.failed, .finished, .waiting, .idle, .done], "ordering")
        runner.expect(!SessionRowState.finished.isIdle, "not idle")
        let now = Date(timeIntervalSince1970: 10_000)
        let rows = (0..<6).map { SessionIdleCollapse.Row(id: "f\($0)", state: .finished, idleSince: now.addingTimeInterval(-9_999)) }
        runner.expect(SessionIdleCollapse.partition(rows, selected: nil, now: now, expanded: false).collapsed.isEmpty, "six old finished rows all stay")
    }
    runner.test("the rule: a turn that ended after the last look, and after the feature began, is unreviewed") {
        let base = t0
        runner.expect(FinishedReview.isUnreviewed(lastTurnAt: t0.addingTimeInterval(60), reviewedAt: nil, baseline: base), "never looked")
        runner.expect(!FinishedReview.isUnreviewed(lastTurnAt: t0.addingTimeInterval(60), reviewedAt: t0.addingTimeInterval(60), baseline: base), "looked at the moment it ended")
        runner.expect(!FinishedReview.isUnreviewed(lastTurnAt: t0.addingTimeInterval(60), reviewedAt: t0.addingTimeInterval(500), baseline: base), "looked later")
        runner.expect(FinishedReview.isUnreviewed(lastTurnAt: t0.addingTimeInterval(600), reviewedAt: t0.addingTimeInterval(500), baseline: base), "ended again after the look")
        runner.expect(!FinishedReview.isUnreviewed(lastTurnAt: t0.addingTimeInterval(-3_600), reviewedAt: nil, baseline: base), "ended before this build: the owner has not been asked to review it")
        runner.expect(!FinishedReview.isUnreviewed(lastTurnAt: t0, reviewedAt: nil, baseline: base), "at the baseline exactly counts as before")
        runner.expect(!FinishedReview.isUnreviewed(lastTurnAt: nil, reviewedAt: nil, baseline: base), "no end time, no claim")
    }
    runner.test("the fleet counts finished tabs and says so, but the minimal form stays about what needs a person") {
        let c = SessionFleet.counts([.finished, .finished, .working, .done])
        runner.expect(c, equals: FleetCounts(total: 4, working: 1, waiting: 0, needsYou: 0, finished: 2), "counted")
        runner.expect(SessionFleet.summary(c, detail: .full), equals: "4 tabs \u{B7} 1 working \u{B7} 2 finished", "full")
        runner.expect(SessionFleet.summary(c, detail: .compact), equals: "1 working \u{B7} 2 finished", "compact")
        runner.expect(SessionFleet.summary(c, detail: .minimal), equals: "", "minimal is silent unless someone is needed")
        let all = FleetCounts(total: 9, working: 1, waiting: 3, needsYou: 1, finished: 2)
        runner.expect(SessionFleet.summary(all, detail: .full), equals: "9 tabs \u{B7} 1 working \u{B7} 3 waiting \u{B7} 1 needs you \u{B7} 2 finished", "everything, in the order of urgency")
    }
}

runner.suite("session-tab-strip") {
    runner.test("a heading, emphasis and list marks are not part of a title") {
        runner.expect(SessionTabTitle.display("# GATE-LANE-WIDTH \u{2014} gate lane width more than one full suite", maxLength: 24), equals: "GATE-LANE-WIDTH \u{2014} gate\u{2026}", "heading, cut at a word")
        runner.expect(SessionTabTitle.display("Fix the login bug"), equals: "Fix the login bug", "short stays")
        runner.expect(SessionTabTitle.display("> **Fix** the `thing`"), equals: "Fix the thing", "quote, bold, code")
        runner.expect(SessionTabTitle.display("## 1. Plan the release"), equals: "Plan the release", "heading and number")
        runner.expect(SessionTabTitle.display("- [ ] write tests"), equals: "write tests", "checkbox")
    }
    runner.test("the first line with words names the tab") {
        runner.expect(SessionTabTitle.display("\n\n# Title\nbody text"), equals: "Title", "blank lines skipped")
        runner.expect(SessionTabTitle.display("---\n===\nreal words"), equals: "real words", "rules are not words")
        runner.expect(SessionTabTitle.display("###"), equals: "", "nothing to name it by")
        runner.expect(SessionTabTitle.display(""), equals: "", "empty")
    }
    runner.test("a path is its file name; other slashes are left alone") {
        runner.expect(SessionTabTitle.display("briefs/v31/ux-public-pages.md"), equals: "ux public pages", "relative path")
        runner.expect(SessionTabTitle.display("Read briefs/v31/gate-lane-width.md and do it", maxLength: 60), equals: "Read gate lane width and do it", "inside a sentence")
        runner.expect(SessionTabTitle.display("/Users/someone/proj/docs/plans/supervisor.md please"), equals: "supervisor please", "absolute path")
        runner.expect(SessionTabTitle.display("~/notes.md"), equals: "notes", "home path")
        runner.expect(SessionTabTitle.display("choose and/or either"), equals: "choose and/or either", "and/or is not a path")
        runner.expect(SessionTabTitle.display("see https://example.com/a/b now", maxLength: 60), equals: "see https://example.com/a/b now", "a URL is not a path")
    }
    runner.test("a cut lands on a word, drops dangling separators, and never exceeds the limit") {
        runner.expect(SessionTabTitle.display("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", maxLength: 10), equals: "aaaaaaaaa\u{2026}", "one long word is cut hard")
        runner.expect(SessionTabTitle.display("alpha beta \u{2014} gamma delta", maxLength: 13), equals: "alpha beta\u{2026}", "no dash left hanging")
        runner.expect(SessionTabTitle.display("exactly ten", maxLength: 11), equals: "exactly ten", "fits exactly")
    }
    runner.test("tabs share the width, never get narrower than the minimum, and say when they run past the edge") {
        runner.expect(TabStripLayout.metrics(tabCount: 3, available: 800), equals: TabStripLayout.Metrics(tabWidth: 190, fitsAll: true), "few tabs are capped")
        runner.expect(TabStripLayout.metrics(tabCount: 5, available: 800), equals: TabStripLayout.Metrics(tabWidth: 156, fitsAll: true), "shared")
        runner.expect(TabStripLayout.metrics(tabCount: 14, available: 754), equals: TabStripLayout.Metrics(tabWidth: 128, fitsAll: false), "fourteen tabs scroll at the minimum")
        runner.expect(TabStripLayout.metrics(tabCount: 0, available: 500).fitsAll, "no tabs fit")
        runner.expect(TabStripLayout.metrics(tabCount: 4, available: 0), equals: TabStripLayout.Metrics(tabWidth: 128, fitsAll: false), "no width yet")
    }
    runner.test("only tabs that need the person are pinned, only when the strip scrolls, and in strip order") {
        let tabs: [(id: String, state: SessionRowState)] = [("a", .idle), ("b", .needsYou(1)), ("c", .working), ("d", .needsYou(2)), ("e", .failed), ("f", .needsYou(1)), ("g", .needsYou(1))]
        runner.expect(TabStripLayout.pinned(tabs, fitsAll: true), equals: [], "everything is visible already")
        runner.expect(TabStripLayout.pinned(tabs, fitsAll: false), equals: ["b", "d", "f"], "needs-you only, capped at three")
        runner.expect(TabStripLayout.pinned(tabs, fitsAll: false, limit: 5), equals: ["b", "d", "f", "g"], "limit is a parameter")
        runner.expect(TabStripLayout.pinned([("x", .failed), ("y", .waiting)], fitsAll: false), equals: [], "none needs the person")
    }
    runner.test("every state has a symbol and words, and a wait says how long") {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let states: [SessionRowState] = [.needsYou(1), .working, .interrupted, .failed, .waiting, .finished, .done, .idle, .draft]
        runner.expect(Set(states.map { SessionStateLabel.symbol($0) }).count, equals: states.count, "one symbol per state")
        runner.expect(states.allSatisfy { !SessionStateLabel.symbol($0).isEmpty && !SessionStateLabel.caption($0, waitingSince: nil, now: now).isEmpty }, "none is blank")
        runner.expect(SessionStateLabel.caption(.waiting, waitingSince: now.addingTimeInterval(-46 * 60), now: now), equals: "waiting 46 min", "wait with age")
        runner.expect(SessionStateLabel.caption(.waiting, waitingSince: nil, now: now), equals: "waiting", "wait without a start")
        runner.expect(SessionStateLabel.caption(.needsYou(1), waitingSince: nil, now: now), equals: "needs you", "one")
        runner.expect(SessionStateLabel.caption(.needsYou(3), waitingSince: nil, now: now), equals: "needs you (3)", "several")
        runner.expect(SessionStateLabel.caption(.finished, waitingSince: nil, now: now), equals: "finished, not reviewed", "finished")
    }
}

runner.suite("session-attention-order") {
    let t = Date(timeIntervalSince1970: 3_000_000)
    func c(_ id: String, _ s: SessionRowState, wait: Double? = nil, ended: Double? = nil) -> AttentionCandidate {
        AttentionCandidate(id: id, state: s, waitingSince: wait.map { t.addingTimeInterval($0) }, endedAt: ended.map { t.addingTimeInterval($0) })
    }
    runner.test("a question first, then failed or cut off, then a result nobody has seen, then the longest wait") {
        let tabs = [c("wait-new", .waiting, wait: -60), c("fin", .finished, ended: -10), c("idle", .idle), c("fail", .failed),
                    c("ask", .needsYou(1)), c("wait-old", .waiting, wait: -3_000), c("cut", .interrupted), c("work", .working), c("done", .done)]
        runner.expect(SessionAttentionOrder.ordered(tabs), equals: ["ask", "fail", "cut", "fin", "wait-old", "wait-new"], "priority order; idle, working and done are not on it")
    }
    runner.test("inside a tier the strip order holds, except finished (oldest first) and waiting (longest first)") {
        let tabs = [c("q2", .needsYou(1)), c("q1", .needsYou(3)), c("f-new", .finished, ended: -5), c("f-old", .finished, ended: -500), c("f-none", .finished),
                    c("w-none", .waiting), c("w-old", .waiting, wait: -900), c("w-new", .waiting, wait: -30)]
        runner.expect(SessionAttentionOrder.ordered(tabs), equals: ["q2", "q1", "f-old", "f-new", "f-none", "w-old", "w-new", "w-none"], "tiers")
    }
    runner.test("one press goes to the next on the list, wraps, and starts at the top from a tab that is not on it") {
        let tabs = [c("a", .needsYou(1)), c("b", .failed), c("c", .waiting, wait: -100), c("z", .idle)]
        runner.expect(SessionAttentionOrder.next(after: "a", in: tabs), equals: "b", "next")
        runner.expect(SessionAttentionOrder.next(after: "b", in: tabs), equals: "c", "next again")
        runner.expect(SessionAttentionOrder.next(after: "c", in: tabs), equals: "a", "wraps")
        runner.expect(SessionAttentionOrder.next(after: "z", in: tabs), equals: "a", "from an idle tab: the most urgent")
        runner.expect(SessionAttentionOrder.next(after: nil, in: tabs), equals: "a", "nothing selected")
        runner.expect(SessionAttentionOrder.next(after: "gone", in: tabs), equals: "a", "an id that is not a tab")
    }
    runner.test("nothing to visit: no list, and the only tab on it being the current one, answer nil") {
        runner.expect(SessionAttentionOrder.next(after: "a", in: []), equals: nil, "no tabs")
        runner.expect(SessionAttentionOrder.next(after: nil, in: [c("a", .idle), c("b", .working), c("d", .done)]), equals: nil, "nobody needs anything")
        runner.expect(SessionAttentionOrder.next(after: "a", in: [c("a", .needsYou(1)), c("b", .idle)]), equals: nil, "already there")
        runner.expect(SessionAttentionOrder.next(after: "b", in: [c("a", .needsYou(1)), c("b", .idle)]), equals: "a", "from elsewhere")
    }
}

runner.suite("session-restart-trace") {
    runner.test("the banner lists the interrupted sessions nobody has dismissed, in order") {
        runner.expect(SessionRestartTrace.pending(interrupted: ["a", "b", "c"], acknowledged: []), equals: ["a", "b", "c"], "all of them")
        runner.expect(SessionRestartTrace.pending(interrupted: ["a", "b", "c"], acknowledged: ["b"]), equals: ["a", "c"], "one dismissed")
        runner.expect(SessionRestartTrace.pending(interrupted: [], acknowledged: ["b"]), equals: [], "nothing interrupted, nothing to say")
        runner.expect(SessionRestartTrace.pending(interrupted: ["a", "a"], acknowledged: []), equals: ["a"], "a session is named once")
    }
    runner.test("a dismissal lasts only while the session stays interrupted") {
        runner.expect(SessionRestartTrace.stillAcknowledged(["a", "b"], interrupted: ["b", "c"]), equals: ["b"], "a has run again, so a new cut-off of a shows")
        runner.expect(SessionRestartTrace.stillAcknowledged([], interrupted: ["a"]), equals: [], "nothing to keep")
    }
    runner.test("the sentence counts, names and shortens") {
        runner.expect(SessionRestartTrace.message(titles: ["Gate lane width"]), equals: "A restart cut off 1 turn: Gate lane width.", "one")
        runner.expect(SessionRestartTrace.message(titles: ["A", "B", "C"]), equals: "A restart cut off 3 turns: A, B, C.", "several")
        runner.expect(SessionRestartTrace.message(titles: ["A", "B", "C", "D", "E", "F"]), equals: "A restart cut off 6 turns: A, B, C, D and 2 more.", "past the limit")
        runner.expect(SessionRestartTrace.message(titles: ["A", "B", "C", "D"]), equals: "A restart cut off 4 turns: A, B, C, D.", "exactly the limit")
        runner.expect(SessionRestartTrace.message(titles: []), equals: "", "nothing to say")
    }
}

// MARK: - Chat column, group C (UX review round 2: R2-05..09, R2-18, R2-19, S-02, S-05)

runner.suite("chat-status-strip") {
    func item(_ k: ChatStatusKind, _ line: String = "x", attention: Bool = false) -> ChatStatusItem {
        ChatStatusItem(kind: k, line: line, attention: attention)
    }
    runner.test("the kinds that ask something of the person are never folded") {
        for k in [ChatStatusKind.confirm, .interrupted, .approvePlan, .decision, .pausedPlan, .scopeMet] {
            runner.expect(k.needsUser, "\(k) needs the user")
        }
        for k in [ChatStatusKind.plan, .job, .files, .backlog, .resetArmed] {
            runner.expect(!k.needsUser, "\(k) can fold")
        }
    }
    runner.test("split keeps needs-you items open in the order given, folds the rest in summary order") {
        let s = ChatStatusStrip.split([item(.backlog), item(.scopeMet), item(.files), item(.confirm), item(.job), item(.plan)])
        runner.expect(s.open.map(\.kind), equals: [.scopeMet, .confirm], "open, as given")
        runner.expect(s.folded.map(\.kind), equals: [.plan, .job, .files, .backlog], "folded: plan, job, files, backlog")
    }
    runner.test("a long wait leads the folded items so it is the first thing the summary says") {
        let s = ChatStatusStrip.split([item(.plan), item(.job, attention: true), item(.backlog)])
        runner.expect(s.folded.map(\.kind), equals: [.job, .plan, .backlog], "attention first")
    }
    runner.test("the summary is one line of the folded items' own words") {
        let folded = [item(.plan, "4/5 steps"), item(.job, "waiting on gate 3 min"), item(.files, "2 files"), item(.backlog, "325 parked")]
        runner.expect(ChatStatusStrip.summary(folded), equals: "4/5 steps \u{B7} waiting on gate 3 min \u{B7} 2 files \u{B7} 325 parked", "joined")
        runner.expect(ChatStatusStrip.summary([]), equals: "", "nothing folded")
    }
    runner.test("line wording: plan, job, files, backlog") {
        runner.expect(ChatStatusStrip.planLine(done: 4, total: 5), equals: "4/5 steps", "plan")
        runner.expect(ChatStatusStrip.planLine(done: 5, total: 5), equals: "plan complete", "complete")
        runner.expect(ChatStatusStrip.filesLine(1), equals: "1 file", "one file")
        runner.expect(ChatStatusStrip.filesLine(2), equals: "2 files", "files")
        runner.expect(ChatStatusStrip.backlogLine(325), equals: "325 parked", "backlog")
        let now = Date(timeIntervalSince1970: 3_000_000)
        runner.expect(ChatStatusStrip.jobLine(label: "gated commit", since: now.addingTimeInterval(-3 * 60), now: now), equals: "waiting on gated commit \u{B7} 3 min", "with a start")
        runner.expect(ChatStatusStrip.jobLine(label: "gated commit", since: nil, now: now), equals: "waiting on gated commit", "no start")
        runner.expect(ChatStatusStrip.jobLine(label: "Waiting on a job", since: now.addingTimeInterval(-3 * 60), now: now), equals: "waiting on a job \u{B7} 3 min", "the feed fallback label")
        let long = String(repeating: "word ", count: 20)
        let line = ChatStatusStrip.jobLine(label: long, since: nil, now: now)
        runner.expect(line.count <= 48, "a long label is cut: \(line.count)")
        runner.expect(line.hasSuffix("\u{2026}"), "and says so")
    }
    runner.test("collapsed by default once the stack would take a real share of the column; the person's choice wins") {
        runner.expect(ChatStatusStrip.startsCollapsed(columnHeight: 1030, foldedCount: 4), "four cards in a 1030 pt column")
        runner.expect(ChatStatusStrip.startsCollapsed(columnHeight: 1030, foldedCount: 3), "three cards")
        runner.expect(!ChatStatusStrip.startsCollapsed(columnHeight: 1030, foldedCount: 1), "one card fits")
        runner.expect(ChatStatusStrip.startsCollapsed(columnHeight: 500, foldedCount: 2), "short column")
        runner.expect(ChatStatusStrip.startsCollapsed(columnHeight: 0, foldedCount: 1), "unmeasured: collapsed")
        runner.expect(ChatStatusStrip.isExpanded(userChoice: true, columnHeight: 1030, foldedCount: 5), "opened by the person")
        runner.expect(!ChatStatusStrip.isExpanded(userChoice: false, columnHeight: 1600, foldedCount: 1), "closed by the person")
        runner.expect(!ChatStatusStrip.isExpanded(userChoice: nil, columnHeight: 1030, foldedCount: 5), "no choice: the default")
        runner.expect(!ChatStatusStrip.isExpanded(userChoice: nil, columnHeight: 1030, foldedCount: 0), "nothing to expand")
    }
}

// MARK: - the backlog count, live (ADR-0044 addendum, 2026-11-25)
//
// The chat's "N backlog items parked" strip read its number once and never
// again. One store now holds the project's counts; the sidecar says when they
// move (`backlog.changed`), and every surface reads the store.

private func backlogWire(_ rev: Int, _ reason: String, _ p: Int, _ o: Int, _ d: Int, _ done: Int, _ x: Int, _ b: Int) -> Data {
    Data(#"{"projectId":"p1","revision":\#(rev),"reason":"\#(reason)","counts":{"provisional":\#(p),"open":\#(o),"doing":\#(d),"done":\#(done),"dismissed":\#(x),"blocked":\#(b),"active":\#(p + o + d)}}"#.utf8)
}

runner.suite("backlog live count") {
    runner.test("the event decodes with every status and the blocked flag") {
        let e = BacklogFeedEvent.decode(name: "backlog.changed", data: backlogWire(7, "change", 2, 5, 1, 10, 3, 4))
        runner.expect(e, equals: .changed(projectId: "p1", revision: 7, isSnapshot: false,
                                          counts: BacklogStatusCounts(provisional: 2, open: 5, doing: 1, done: 10, dismissed: 3, blocked: 4)), "change")
        let s = BacklogFeedEvent.decode(name: "backlog.changed", data: backlogWire(0, "snapshot", 0, 1, 0, 0, 0, 0))
        runner.expect(s, equals: .changed(projectId: "p1", revision: 0, isSnapshot: true,
                                          counts: BacklogStatusCounts(open: 1)), "snapshot")
        runner.expect(BacklogFeedEvent.decode(name: "turn.ended", data: Data("{}".utf8)) == nil, "not ours")
        runner.expect(BacklogFeedEvent.decode(name: "backlog.changed", data: Data("{".utf8)) == nil, "malformed")
        runner.expect(BacklogFeedEvent.decode(name: "backlog.changed", data: Data(#"{"projectId":"p","revision":1,"reason":"change","counts":{"open":2}}"#.utf8)),
                      equals: .changed(projectId: "p", revision: 1, isSnapshot: false, counts: BacklogStatusCounts(open: 2)), "a sidecar that sends fewer fields reads the rest as zero")
    }

    runner.test("a frame exactly as the sidecar sent it (captured from the real announce route, 2026-11-25) lands in the state") {
        let frame = #"{"projectId":"private-var-tmp-proj","revision":3,"reason":"change","counts":{"provisional":1,"open":3,"doing":0,"done":1,"dismissed":0,"blocked":0,"active":4}}"#
        var st = BacklogLiveState()
        guard let e = BacklogFeedEvent.decode(name: "backlog.changed", data: Data(frame.utf8)) else {
            runner.expect(false, "the captured frame decodes")
            return
        }
        runner.expect(st.apply(e, project: "private-var-tmp-proj"), "applies")
        runner.expect(st.counts.active, equals: 4, "the strip's number")
        runner.expect(st.counts.scopeCounts, equals: BacklogCounts(open: 3, review: 1, resolved: 1), "the window's scopes")
    }

    runner.test("active is what the strip shows: provisional + open + doing, never the resolved") {
        let c = BacklogStatusCounts(provisional: 2, open: 5, doing: 1, done: 200, dismissed: 50, blocked: 9)
        runner.expect(c.active, equals: 8, "active")
        runner.expect(BacklogStatusCounts.zero.active, equals: 0, "zero")
    }

    runner.test("the window's scope counts come from the same numbers") {
        let c = BacklogStatusCounts(provisional: 2, open: 5, doing: 1, done: 10, dismissed: 3, blocked: 4)
        runner.expect(c.scopeCounts, equals: BacklogCounts(open: 6, review: 2, resolved: 13), "open = open + doing; review = provisional; resolved = done + dismissed")
        runner.expect(c.scopeCounts.open + c.scopeCounts.review, equals: c.active, "the two live scopes add up to the strip's number")
    }

    runner.test("a change replaces the counts and ticks the generation; an older one is dropped") {
        var st = BacklogLiveState()
        runner.expect(!st.hasData, "nothing yet")
        let a = st.apply(.changed(projectId: "p1", revision: 3, isSnapshot: true, counts: BacklogStatusCounts(open: 4)), project: "p1")
        runner.expect(a && st.counts.active == 4 && st.hasData, "snapshot applies")
        let g1 = st.generation
        runner.expect(st.apply(.changed(projectId: "p1", revision: 4, isSnapshot: false, counts: BacklogStatusCounts(open: 9)), project: "p1"), "newer change applies")
        runner.expect(st.counts.active, equals: 9, "nine")
        runner.expect(st.generation, equals: g1 + 1, "views watching the generation reload")
        runner.expect(!st.apply(.changed(projectId: "p1", revision: 4, isSnapshot: false, counts: BacklogStatusCounts(open: 1)), project: "p1"), "the same revision is not a new change")
        runner.expect(!st.apply(.changed(projectId: "p1", revision: 2, isSnapshot: false, counts: BacklogStatusCounts(open: 1)), project: "p1"), "an older one is dropped")
        runner.expect(st.counts.active, equals: 9, "still nine")
        runner.expect(st.generation, equals: g1 + 1, "no tick for a dropped event")
    }

    runner.test("a snapshot always applies and re-bases the revision: a restarted sidecar counts from zero again") {
        var st = BacklogLiveState()
        _ = st.apply(.changed(projectId: "p1", revision: 41, isSnapshot: false, counts: BacklogStatusCounts(open: 7)), project: "p1")
        runner.expect(st.apply(.changed(projectId: "p1", revision: 0, isSnapshot: true, counts: BacklogStatusCounts(open: 3)), project: "p1"), "snapshot after a restart")
        runner.expect(st.counts.active, equals: 3, "three")
        runner.expect(st.revision, equals: 0, "re-based")
        runner.expect(st.apply(.changed(projectId: "p1", revision: 1, isSnapshot: false, counts: BacklogStatusCounts(open: 4)), project: "p1"), "the first change of the new sidecar is not mistaken for an old one")
        runner.expect(st.counts.active, equals: 4, "four")
    }

    runner.test("another project's event is ignored") {
        var st = BacklogLiveState()
        runner.expect(!st.apply(.changed(projectId: "other", revision: 1, isSnapshot: false, counts: BacklogStatusCounts(open: 99)), project: "p1"), "wrong project")
        runner.expect(st.counts.active, equals: 0, "untouched")
        runner.expect(!st.apply(.changed(projectId: "p1", revision: 1, isSnapshot: false, counts: BacklogStatusCounts(open: 5)), project: nil), "no project loaded")
    }

    runner.test("a plain re-read (window back to the front) replaces the numbers whatever their revision") {
        var st = BacklogLiveState()
        _ = st.apply(.changed(projectId: "p1", revision: 41, isSnapshot: false, counts: BacklogStatusCounts(open: 7)), project: "p1")
        let g = st.generation
        runner.expect(st.adoptRead(BacklogStatusCounts(open: 2)), "differs")
        runner.expect(st.counts.active, equals: 2, "two")
        runner.expect(st.generation, equals: g + 1, "ticks")
        runner.expect(!st.adoptRead(BacklogStatusCounts(open: 2)), "the same numbers are not a change")
        runner.expect(st.generation, equals: g + 1, "no tick")
    }

    runner.test("reset forgets everything when the project changes") {
        var st = BacklogLiveState()
        _ = st.apply(.changed(projectId: "p1", revision: 3, isSnapshot: true, counts: BacklogStatusCounts(open: 4)), project: "p1")
        st.reset()
        runner.expect(!st.hasData && st.counts == .zero && st.revision == -1, "empty")
    }

    runner.test("what each surface says for a state") {
        runner.expect(BacklogSurface.chipText(active: 261), equals: "261 backlog items parked", "the strip's wording is unchanged")
        runner.expect(BacklogSurface.chipText(active: 1), equals: "1 backlog item parked", "singular")
        runner.expect(!BacklogSurface.showsChip(active: 0), "zero: no strip row, as before")
        runner.expect(BacklogSurface.showsChip(active: 1), "one")
        runner.expect(BacklogSurface.windowSubtitle(BacklogCounts(open: 6, review: 2, resolved: 13)), equals: "6 open \u{B7} 2 to review", "window header")
        runner.expect(BacklogSurface.windowSubtitle(BacklogCounts(open: 6, review: 0, resolved: 13)), equals: "6 open", "nothing to review")
    }

    runner.test("a burst of events reduces to the last one's numbers") {
        var st = BacklogLiveState()
        for (i, n) in [3, 4, 5, 4, 6].enumerated() {
            _ = st.apply(.changed(projectId: "p1", revision: i + 1, isSnapshot: false, counts: BacklogStatusCounts(open: n)), project: "p1")
        }
        runner.expect(st.counts.active, equals: 6, "six")
        runner.expect(st.revision, equals: 5, "revision")
    }
}

runner.suite("backlog count source guard") {
    let macosDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path
    runner.test("no view or model keeps its own copy of the backlog count") {
        let hits = BacklogCountSourceScan.violations(in: BacklogCountSourceScan.loadSources(macosDir: macosDir))
        runner.expect(hits.isEmpty, "a copy of the count outside BacklogLiveStore: \(hits.joined(separator: "; "))")
    }
    runner.test("the guard catches the shapes that caused the staleness") {
        func hits(_ text: String, file: String = "Fake.swift") -> [String] { BacklogCountSourceScan.violations(in: [file: text]) }
        runner.expect(!hits("    private(set) var backlogOpenCount: Int = 0").isEmpty, "a stored count")
        runner.expect(!hits("    backlogOpenCount = await BacklogService.shared.openCount(workDir: wd)").isEmpty, "an assignment from a one-time read")
        runner.expect(!hits("    let n = await BacklogService.shared.openCount(workDir: wd)").isEmpty, "a count read through the service")
        runner.expect(!hits("    @State private var parkedBacklogCount = 0").isEmpty, "a @State copy named for the backlog")
        runner.expect(!hits("    let items = try await BacklogService.shared.fetch(workDir: wd)\n    Text(\"\\(items.count) backlog items parked\")").isEmpty, "a count derived from a fetched list in a view")
        runner.expect(hits("    var backlogOpenCount: Int { BacklogLiveStore.shared.counts.active }").isEmpty, "a computed read of the store is the right shape")
        runner.expect(hits("    private(set) var counts = BacklogStatusCounts.zero", file: "BacklogLiveStore.swift").isEmpty, "the store itself holds it")
        runner.expect(hits("    if model.backlogOpenCount > 0 { }").isEmpty, "comparing is reading")
        runner.expect(hits("    let n = BacklogLiveStore.shared.counts.active").isEmpty, "reading the store")
        runner.expect(hits("    keywords: [\"todo\", \"parked\", \"backlog\"]").isEmpty, "the word alone is not a count")
        runner.expect(hits("    headline: \"Nothing parked\" // backlog").isEmpty, "a headline without a number")
        runner.expect(hits("    // backlogOpenCount = 0 used to live here").isEmpty, "a comment")
    }
}

runner.suite("scope-met-bar") {
    runner.test("Mark reviewed is the primary action; Review changes sits beside it only when there is a diff") {
        let withDiff = ScopeMetBar.layout(hasChanges: true)
        runner.expect(withDiff.primary, equals: [.markReviewed, .reviewChanges], "with a diff")
        let without = ScopeMetBar.layout(hasChanges: false)
        runner.expect(without.primary, equals: [.markReviewed], "no diff")
    }
    runner.test("the housekeeping chips move to the menu in both layouts") {
        runner.expect(ScopeMetBar.layout(hasChanges: true).menu, equals: [.saveNote, .startFresh, .auditSession], "menu")
        runner.expect(ScopeMetBar.layout(hasChanges: false).menu, equals: [.saveNote, .startFresh, .auditSession], "menu, no diff")
    }
    runner.test("Scope met is the state word; reviewed says so") {
        runner.expect(ScopeMetBar.title(reviewed: false), equals: "Scope met", "open")
        runner.expect(ScopeMetBar.title(reviewed: true), equals: "Scope met \u{B7} reviewed", "reviewed")
    }
}

runner.suite("plan-step-title") {
    runner.test("a bold lead is the title") {
        runner.expect(PlanStepTitle.lead("**Make the lane's width a setting.** Default 1, read where the waiting is reaped."), equals: "Make the lane's width a setting.", "bold lead")
    }
    runner.test("otherwise the first sentence, not the paragraph") {
        runner.expect(PlanStepTitle.lead("Keep every protection the single lane gave. Two suites must not share a build directory."), equals: "Keep every protection the single lane gave.", "first sentence")
        runner.expect(PlanStepTitle.lead("Tests first\nseen failing"), equals: "Tests first", "first line")
    }
    runner.test("a sentence is not cut at a dot inside a name or a number") {
        runner.expect(PlanStepTitle.lead("Edit session-watch.ts and add 3.5 s to the budget. Then run it."), equals: "Edit session-watch.ts and add 3.5 s to the budget.", "dots in names")
    }
    runner.test("a long title is cut at a word with an ellipsis") {
        let t = PlanStepTitle.lead(String(repeating: "alpha ", count: 40), maxLength: 40)
        runner.expect(t.count <= 40, "length \(t.count)")
        runner.expect(t.hasSuffix("\u{2026}"), "ellipsis")
        runner.expect(!t.dropLast().hasSuffix("alph"), "not mid-word")
    }
    runner.test("short text is unchanged") {
        runner.expect(PlanStepTitle.lead("Wire the gate"), equals: "Wire the gate", "short")
    }
}

runner.suite("machine-message") {
    let wakeup = "[scheduled wakeup \u{2014} background job done: gated docs commit]\n\nA background job you started earlier has finished.\n\nCommand: `git commit -m x`\nResult: exit code 0\n\nLast output:\n```\nrc=0\n```\n\nIt succeeded \u{2014} continue the work that depended on it, or report completion to the user."
    runner.test("a finished background job is labelled system, not you, with its exit code") {
        let m = MachineMessage.classify(wakeup)
        runner.expect(m?.label, equals: "system \u{B7} job finished", "label")
        runner.expect(m?.headline, equals: "gated docs commit \u{B7} exit code 0", "headline")
        runner.expect(m?.detail.contains("Last output") == true, "the full text stays available")
    }
    runner.test("a failed job says failed") {
        let failed = "[scheduled wakeup \u{2014} background job done: tests]\n\nA background job you started earlier has finished.\n\nCommand: `mvn test`\nResult: exit code 1\n\nIt did NOT succeed \u{2014} read the output."
        let m = MachineMessage.classify(failed)
        runner.expect(m?.label, equals: "system \u{B7} job failed", "label")
        runner.expect(m?.headline, equals: "tests \u{B7} exit code 1", "headline")
        let killed = "[scheduled wakeup \u{2014} background job done: build]\n\nA background job you started earlier has finished.\n\nCommand: `x`\nResult: killed by signal SIGKILL\n\nIt did NOT succeed"
        runner.expect(MachineMessage.classify(killed)?.headline, equals: "build \u{B7} killed by signal SIGKILL", "signal")
    }
    runner.test("stopped and cut-off jobs, and a plain wakeup") {
        runner.expect(MachineMessage.classify("[scheduled wakeup \u{2014} background job stopped: build]\n\nA background job you started earlier was stopped before it finished.")?.label, equals: "system \u{B7} job stopped", "stopped")
        runner.expect(MachineMessage.classify("[scheduled wakeup \u{2014} background job interrupted: build]\n\nA background job you started earlier was cut off when MARVIN restarted.")?.label, equals: "system \u{B7} job cut off", "cut off")
        let plain = MachineMessage.classify("[scheduled wakeup \u{2014} check the CI run]\n\nCheck whether the pipeline is green.")
        runner.expect(plain?.label, equals: "system \u{B7} wakeup", "wakeup")
        runner.expect(plain?.headline, equals: "check the CI run", "reason")
    }
    runner.test("a job report without the wakeup prefix is still a machine line") {
        runner.expect(MachineMessage.classify("A background job you started earlier has finished.\n\nCommand: `x`\nResult: exit code 0")?.label, equals: "system \u{B7} job finished", "bare")
    }
    runner.test("what the person typed is never classified") {
        runner.expect(MachineMessage.classify("please run the tests") == nil, "plain")
        runner.expect(MachineMessage.classify("[queued while you were working] fix the typo") == nil, "queued user text is theirs")
        runner.expect(MachineMessage.classify("\u{25B6} Continuing") == nil, "a control action")
        runner.expect(MachineMessage.classify("Can you explain what [scheduled wakeup \u{2014} x] means?") == nil, "mid-sentence")
    }
}

runner.suite("friendly-date") {
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(identifier: "UTC")!
    let now = ISO8601DateFormatter().date(from: "2026-11-24T20:30:00Z")!
    runner.test("the sidecar's fractional seconds parse (R2-19: this returned the raw string)") {
        runner.expect(FriendlyDate.parse("2026-11-24T16:30:45.057Z") != nil, "with .057Z")
        runner.expect(FriendlyDate.parse("2026-11-24T16:30:45Z") != nil, "without")
        runner.expect(FriendlyDate.parse("2026-11-24T16:30:45.057+02:00") != nil, "offset")
        runner.expect(FriendlyDate.parse("not a date") == nil, "garbage")
    }
    runner.test("short: time today, month/day before, raw only when it cannot parse") {
        runner.expect(FriendlyDate.short("2026-11-24T16:30:45.057Z", now: now, calendar: utc), equals: "16:30", "today")
        runner.expect(FriendlyDate.short("2026-11-23T16:30:45.057Z", now: now, calendar: utc), equals: "11/23", "yesterday")
        runner.expect(FriendlyDate.short("garbage", now: now, calendar: utc), equals: "garbage", "raw")
    }
    runner.test("last active reads as a time and an age, never an ISO string") {
        runner.expect(FriendlyDate.lastActive("2026-11-24T16:30:45.057Z", now: now, calendar: utc), equals: "16:30 (3 h 59 min ago)", "today")
        runner.expect(FriendlyDate.lastActive("2026-11-24T20:29:50.000Z", now: now, calendar: utc), equals: "20:29 (<1 min ago)", "just now")
        runner.expect(FriendlyDate.lastActive("2026-11-22T10:00:00.000Z", now: now, calendar: utc), equals: "11/22 (2 d 10 h ago)", "days")
        runner.expect(!FriendlyDate.lastActive("2026-11-24T16:30:45.057Z", now: now, calendar: utc).contains("T16"), "no raw")
    }
}

runner.suite("tab-strip-scroll") {
    // 8 tabs of 128 pt, 4 pt apart, 8 pt inset; a viewport of 520 pt.
    func reveal(_ i: Int, offset: CGFloat, viewport: CGFloat = 520) -> TabStripScroll.Reveal {
        TabStripScroll.reveal(index: i, tabWidth: 128, spacing: 4, leadingInset: 8, contentOffset: offset, viewportWidth: viewport)
    }
    runner.test("a tab that is fully visible does not move the strip (R2-18: the strip slid under the pointer)") {
        runner.expect(reveal(0, offset: 0), equals: .none, "first")
        runner.expect(reveal(2, offset: 0), equals: .none, "third, fully inside")
    }
    runner.test("a tab cut off on the right is brought in from the right edge, by the least needed") {
        runner.expect(reveal(3, offset: 0), equals: .trailing, "cut on the right")
        runner.expect(reveal(6, offset: 0), equals: .trailing, "far right")
    }
    runner.test("a tab cut off on the left is brought in from the left edge") {
        runner.expect(reveal(0, offset: 100), equals: .leading, "first, scrolled past")
        runner.expect(reveal(1, offset: 141), equals: .leading, "one point of the second hidden")
    }
    runner.test("a tab exactly in view stays; a hair of tolerance is not a scroll") {
        runner.expect(reveal(3, offset: 12), equals: .none, "right edge exactly at 532 = 12 + 520")
        runner.expect(reveal(1, offset: 140), equals: .none, "left edge exactly at 140")
    }
    runner.test("no measured viewport, no scroll") {
        runner.expect(reveal(5, offset: 0, viewport: 0), equals: .none, "unmeasured")
    }
}

runner.suite("tab-strip-glyph") {
    let now = Date(timeIntervalSince1970: 4_000_000)
    runner.test("a waiting tab turns amber at the pane's threshold, not before") {
        let justUnder = now.addingTimeInterval(-(SessionWait.longAfter - 1))
        let atIt = now.addingTimeInterval(-SessionWait.longAfter)
        runner.expect(TabStripGlyph.tone(.waiting, waitingSince: justUnder, now: now), equals: .neutral, "14 min 59 s")
        runner.expect(TabStripGlyph.tone(.waiting, waitingSince: atIt, now: now), equals: .amber, "15 min")
        runner.expect(TabStripGlyph.tone(.waiting, waitingSince: nil, now: now), equals: .neutral, "no start known")
    }
    runner.test("finished-not-reviewed is blue; done is quiet; the rest keep their hue") {
        runner.expect(TabStripGlyph.tone(.finished, waitingSince: nil, now: now), equals: .blue, "finished")
        runner.expect(TabStripGlyph.tone(.done, waitingSince: nil, now: now), equals: .muted, "done")
        runner.expect(TabStripGlyph.tone(.needsYou(1), waitingSince: nil, now: now), equals: .amber, "needs you")
        runner.expect(TabStripGlyph.tone(.failed, waitingSince: nil, now: now), equals: .failed, "failed")
        runner.expect(TabStripGlyph.tone(.working, waitingSince: nil, now: now), equals: .working, "working")
        runner.expect(TabStripGlyph.tone(.draft, waitingSince: nil, now: now), equals: .draft, "draft")
    }
}

runner.suite("chip-text") {
    runner.test("a chip label is cut at a word with an ellipsis, never mid-word (S-05)") {
        let label = "own branch \u{B7} docs security b54 read of the unopened c"
        let fit = ChipText.fit(label, maxLength: 32)
        runner.expect(fit.count <= 32, "length \(fit.count)")
        runner.expect(fit.hasSuffix("\u{2026}"), "ellipsis")
        runner.expect(!fit.contains("unopened c\u{2026}"), "not mid-word")
        runner.expect(ChipText.fit("shared", maxLength: 32), equals: "shared", "short is unchanged")
        runner.expect(ChipText.fit(String(repeating: "x", count: 60), maxLength: 20).count <= 20, "one long word is still cut")
    }
}

runner.suite("chat-header-state") {
    let now = Date(timeIntervalSince1970: 5_000_000)
    runner.test("a tab waiting on a job reads as waiting, with the label and the age (R2-06: the orb said idle)") {
        let i = ChatHeaderState.indicator(row: .waiting, waitLabel: "gated commit", waitingSince: now.addingTimeInterval(-12 * 60), now: now)
        runner.expect(i.kind, equals: .waiting, "kind")
        runner.expect(i.label, equals: "Waiting on gated commit \u{B7} 12 min", "label")
        runner.expect(!i.animates, "waiting is still")
    }
    runner.test("every row state has its own word") {
        func k(_ s: SessionRowState) -> ChatHeaderState.Indicator { ChatHeaderState.indicator(row: s, waitLabel: nil, waitingSince: nil, now: now) }
        runner.expect(k(.working).kind, equals: .working, "working")
        runner.expect(k(.working).animates, "working may animate")
        runner.expect(k(.needsYou(2)).label, equals: "Needs you (2)", "needs you")
        runner.expect(k(.finished).label, equals: "Finished, not reviewed", "finished")
        runner.expect(k(.failed).kind, equals: .failed, "failed")
        runner.expect(k(.interrupted).label, equals: "Cut off, can resume", "interrupted")
        runner.expect(k(.idle).label, equals: "Idle", "idle")
        runner.expect(k(.done).kind, equals: .idle, "done is quiet")
        runner.expect(k(.waiting).label, equals: "Waiting", "waiting with nothing known")
    }
    runner.test("the optional large orb's caption agrees with the row: waiting says waiting, a working tab says the brain's word") {
        let wait = ChatHeaderState.orbCaption(row: .waiting, brainName: "idle", waitLabel: "gated commit", waitingSince: nil, now: now)
        runner.expect(wait, equals: "waiting on gated commit", "waiting wins over the brain's idle")
        runner.expect(ChatHeaderState.orbCaption(row: .working, brainName: "thinking", waitLabel: nil, waitingSince: nil, now: now), equals: "thinking", "working: the brain's word")
        runner.expect(ChatHeaderState.orbCaption(row: .idle, brainName: "idle", waitLabel: nil, waitingSince: nil, now: now), equals: "idle", "idle")
        runner.expect(ChatHeaderState.orbCaption(row: .finished, brainName: "idle", waitLabel: nil, waitingSince: nil, now: now), equals: "finished, not reviewed", "finished")
    }
    runner.test("the large orb is off by default, once: an old saved layout is switched off a single time, then respected") {
        let first = BrainOrbDefault.migrate(brainOn: true, alreadyMigrated: false)
        runner.expect(first.brainOn, equals: false, "switched off")
        runner.expect(first.migrated, equals: true, "recorded")
        let later = BrainOrbDefault.migrate(brainOn: true, alreadyMigrated: true)
        runner.expect(later.brainOn, equals: true, "a person who turned it back on keeps it")
        runner.expect(BrainOrbDefault.migrate(brainOn: false, alreadyMigrated: false).brainOn, equals: false, "already off")
    }
}

runner.suite("session-fleet") {
    let now = Date(timeIntervalSince1970: 2_000_000)
    func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }

    runner.test("counts are per derived state, and the total is every row") {
        let c = SessionFleet.counts([.working, .waiting, .waiting, .needsYou(2), .idle, .done, .failed, .draft])
        runner.expect(c, equals: FleetCounts(total: 8, working: 1, waiting: 2, needsYou: 1, attention: 1), "a session with two confirms is one session that needs you")
        runner.expect(SessionFleet.counts([]), equals: FleetCounts(total: 0, working: 0, waiting: 0, needsYou: 0), "empty")
    }
    runner.test("the summary reads in full, drops zero parts, and degrades without cutting a word") {
        let c = FleetCounts(total: 11, working: 2, waiting: 5, needsYou: 1)
        runner.expect(SessionFleet.summary(c, detail: .full), equals: "11 tabs \u{B7} 2 working \u{B7} 5 waiting \u{B7} 1 needs you", "full")
        runner.expect(SessionFleet.summary(c, detail: .compact), equals: "2 working \u{B7} 5 waiting \u{B7} 1 needs you", "compact drops the total")
        runner.expect(SessionFleet.summary(c, detail: .minimal), equals: "1 needs you", "minimal is the one thing that needs a person")
        let quiet = FleetCounts(total: 1, working: 0, waiting: 3, needsYou: 0)
        runner.expect(SessionFleet.summary(quiet, detail: .full), equals: "1 tab \u{B7} 3 waiting", "zero parts vanish, one tab is singular")
        runner.expect(SessionFleet.summary(quiet, detail: .minimal), equals: "3 waiting", "minimal falls back to waiting")
        let idle = FleetCounts(total: 4, working: 0, waiting: 0, needsYou: 0)
        runner.expect(SessionFleet.summary(idle, detail: .full), equals: "4 tabs", "all idle")
        runner.expect(SessionFleet.summary(idle, detail: .compact), equals: "4 tabs", "compact never reads empty while tabs exist")
        runner.expect(SessionFleet.summary(idle, detail: .minimal), equals: "", "minimal is silent when nothing needs anyone")
        runner.expect(SessionFleet.summary(FleetCounts(total: 0, working: 0, waiting: 0, needsYou: 0), detail: .full), equals: "", "no tabs, no segment")
    }
    runner.test("a wait's duration is whole minutes, then hours, and never rounds up into a longer one") {
        runner.expect(SessionWait.duration(since: ago(0.2), now: now), equals: "<1 min", "seconds")
        runner.expect(SessionWait.duration(since: ago(46), now: now), equals: "46 min", "minutes")
        runner.expect(SessionWait.duration(since: ago(59.9), now: now), equals: "59 min", "truncates, not rounds")
        runner.expect(SessionWait.duration(since: ago(72), now: now), equals: "1 h 12 min", "hours and minutes")
        runner.expect(SessionWait.duration(since: ago(120), now: now), equals: "2 h", "exact hours")
        runner.expect(SessionWait.duration(since: ago(60 * 27), now: now), equals: "1 d 3 h", "days")
        runner.expect(SessionWait.duration(since: now.addingTimeInterval(30), now: now), equals: "<1 min", "a clock that ran ahead is not negative")
    }
    runner.test("the label is the feed's own words, one line, with a plain fallback by kind") {
        runner.expect(SessionWait.label(kind: "job", label: "  gated commit: lane width\n(step 1) "), equals: "gated commit: lane width (step 1)", "trimmed, one line")
        runner.expect(SessionWait.label(kind: "job", label: nil), equals: "Waiting on a job", "no label, job")
        runner.expect(SessionWait.label(kind: "wakeup", label: "   "), equals: "Waiting on a wakeup", "blank label, wakeup")
        runner.expect(SessionWait.label(kind: "mystery", label: nil), equals: "Waiting", "an unknown kind says only what is known")
    }
    runner.test("a wait is long past the threshold, and one with no start time is never called long") {
        runner.expect(!SessionWait.isLong(since: ago(14), now: now), "14 min is ordinary")
        runner.expect(SessionWait.isLong(since: ago(15), now: now), "15 min is the line")
        runner.expect(!SessionWait.isLong(since: nil, now: now), "unknown start")
    }
    runner.test("an entry is on a long wait only while it waits, from the feed's own start time") {
        var e = SessionEntry(id: "s")
        runner.expect(!e.isLongWait(now: now), "not waiting")
        e.waitingOn = .init(kind: "job", label: "x", since: "1970-01-24T03:33:20.000Z")
        runner.expect(e.waitSince, equals: SessionLedger.parseISO("1970-01-24T03:33:20.000Z"), "parsed start")
        runner.expect(e.isLongWait(now: (e.waitSince ?? now).addingTimeInterval(16 * 60)), "16 minutes in")
        runner.expect(!e.isLongWait(now: (e.waitSince ?? now).addingTimeInterval(60)), "1 minute in")
    }
    runner.test("oldest wait first; an unknown start goes last; ties keep their order") {
        let items: [(id: String, since: Date?)] = [("a", ago(3)), ("b", nil), ("c", ago(46)), ("d", ago(3)), ("e", ago(20))]
        runner.expect(SessionWait.oldestFirst(items, since: { $0.since }).map(\.id), equals: ["c", "e", "a", "d", "b"], "order")
    }
    // S-01 — the wait lives only in the snapshot; nothing in the feed restates it
    // once a turn has come and gone, so a turn ending must trigger a re-read.
    runner.test("a turn ending asks for a fresh snapshot; the other events do not") {
        runner.expect(SessionLedger.restatesWait(after: .ended(sessionId: "s", turnId: "t", outcome: .completed, costUsd: nil)), "ended")
        runner.expect(!SessionLedger.restatesWait(after: .registered(sessionId: "s", turnId: "t", kind: nil, startedAt: 0)), "registered clears the wait itself")
        runner.expect(!SessionLedger.restatesWait(after: .activity(sessionId: "s", turnId: "t", state: .writing, tool: nil)), "activity")
        runner.expect(!SessionLedger.restatesWait(after: .attached), "attached")
    }
    runner.test("S-01 as measured: a wait that a snapshot set is gone after one turn, until the next snapshot says it again") {
        var l = SessionLedger()
        let rows = SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"w","state":"waiting","waitingOn":{"kind":"job","label":"gated commit","since":"2026-11-24T18:22:30.489Z"}}]}"#.utf8))!
        l.apply(snapshot: rows, now: Date())
        runner.expect(SessionRowStateDeriver.derive(l["w"]!), equals: SessionRowState.waiting, "waiting after the snapshot")
        l.apply(.registered(sessionId: "w", turnId: "t", kind: "wakeup", startedAt: 0), now: Date())
        l.apply(.ended(sessionId: "w", turnId: "t", outcome: .completed, costUsd: nil), now: Date())
        runner.expect(SessionRowStateDeriver.derive(l["w"]!), equals: SessionRowState.idle, "the feed alone leaves it idle (the bug)")
        l.apply(snapshot: rows, now: Date())
        runner.expect(SessionRowStateDeriver.derive(l["w"]!), equals: SessionRowState.waiting, "the re-read restores it")
    }
}

// ─── UX review round 2, group A+B: the fleet, one name, rows a person can scan ───

runner.suite("fleet-members-r2-01") {
    // The rows the sidecar returned on 2026-11-24 at 20:46 UTC, reduced to what the fleet reads:
    // 11 persisted open tabs, and sessions the feed reports that are NOT tabs.
    let feed = """
    {"rows":[
     {"marvinSessionId":"java","state":"working","turn":{"turnId":"t1","kind":"machine","startedAt":"2026-11-24T20:45:20.866Z"}},
     {"marvinSessionId":"select","state":"waiting","waitingOn":{"kind":"job","label":"gated commit","since":"2026-11-24T20:30:00.000Z"}},
     {"marvinSessionId":"stripe","state":"waiting","waitingOn":{"kind":"job","label":"gated commit","since":"2026-11-24T20:31:00.000Z"}},
     {"marvinSessionId":"r1","state":"waiting","waitingOn":{"kind":"job","label":"gated commit 3","since":"2026-11-24T20:37:19.000Z"}},
     {"marvinSessionId":"lane","state":"waiting","waitingOn":{"kind":"job","label":"gated commit","since":"2026-11-24T20:37:07.000Z"}},
     {"marvinSessionId":"b53a","state":"waiting","waitingOn":{"kind":"job","label":"gated commit rerun","since":"2026-11-24T20:36:00.000Z"}},
     {"marvinSessionId":"b80","state":"done","lastTurn":{"turnId":"x","endedAt":"2026-11-24T10:00:00.000Z","outcome":"completed","marker":"scope-met"}},
     {"marvinSessionId":"idle1","state":"idle"},
     {"marvinSessionId":"gone","state":"waiting","worktree":{"slug":"g","branch":"marvin/tab/g","state":"merged","commits":1,"dirty":false,"closed":true},"waitingOn":{"kind":"job","label":"x","since":"2026-11-24T20:00:00.000Z"}}
    ]}
    """
    let now = SessionLedger.parseISO("2026-11-24T20:46:44.000Z")!
    var ledger = SessionLedger()
    ledger.apply(snapshot: SessionWatchRowWire.decodeSnapshot(Data(feed.utf8))!, now: now)
    let openTabs = ["r1", "lane", "b53a", "idle1"]
    func state(_ e: SessionEntry) -> SessionRowState { SessionRowStateDeriver.derive(e) }

    runner.test("the old rule (open tabs plus a running turn) lost two of the five waiting sessions") {
        var old = openTabs
        for (id, e) in ledger.entries where e.isLive && !old.contains(id) { old.append(id) }
        let waiting = old.filter { state(ledger[$0]!) == .waiting }.count
        runner.expect(waiting, equals: 3, "the pane showed 3 waiting while the feed said 5 (the measured failure)")
    }
    runner.test("every session that waits, works, needs the person or finished is in the fleet, tab or not") {
        let ids = SessionFleet.memberIds(openTabs: openTabs, entries: Array(ledger.entries.values), state: state)
        runner.expect(Array(ids.prefix(4)), equals: openTabs, "open tabs keep their strip order, first")
        runner.expect(Set(ids), equals: ["r1", "lane", "b53a", "idle1", "java", "select", "stripe"], "the working one and both waiting ones with no tab join; a done one and a closed one do not")
        runner.expect(ids.filter { !openTabs.contains($0) }, equals: ["java", "select", "stripe"], "sessions with no tab follow in a stable order")
        let c = SessionFleet.counts(ids.map { state(ledger[$0]!) })
        runner.expect(c.waiting, equals: 5, "all five waiting sessions are counted")
        runner.expect(c.working, equals: 1, "and the working one")
    }
    runner.test("a session with no tab stays after its turn ends: that is the moment it used to vanish") {
        var l = ledger
        l.apply(.ended(sessionId: "java", turnId: "t1", outcome: .completed, costUsd: nil), now: now)
        l.apply(snapshot: SessionWatchRowWire.decodeSnapshot(Data(#"{"rows":[{"marvinSessionId":"java","state":"waiting","waitingOn":{"kind":"job","label":"gated commit","since":"2026-11-24T20:46:00.000Z"}}]}"#.utf8))!, now: now)
        let ids = SessionFleet.memberIds(openTabs: openTabs, entries: Array(l.entries.values), state: state)
        runner.expect(ids.contains("java"), "working to waiting does not drop it")
    }
    runner.test("failed, cut off and finished-unreviewed sessions with no tab are kept; idle, done, draft and closed are not") {
        for (s, keep) in [(SessionRowState.failed, true), (.interrupted, true), (.finished, true), (.needsYou(1), true),
                          (.idle, false), (.done, false), (.draft, false)] {
            runner.expect(s.staysInFleetWithoutTab, equals: keep, "\(s)")
        }
        var closed = SessionEntry(id: "c")
        closed.closedAt = now
        closed.waitingOn = .init(kind: "job")
        runner.expect(SessionFleet.memberIds(openTabs: [], entries: [closed], state: state), equals: [], "a tab the person closed is history, whatever it waits on")
    }
    runner.test("a session the sidecar no longer lists (closed from another client) leaves the fleet instead of waiting forever") {
        var waiting = SessionEntry(id: "w"); waiting.waitingOn = .init(kind: "job")
        var live = SessionEntry(id: "l"); live.liveTurnId = "t"
        var closed = SessionEntry(id: "c"); closed.closedAt = now
        let tab = SessionEntry(id: "tab")
        let draft = SessionEntry(id: "d")
        let gone = SessionFleet.vanished(entries: [waiting, live, closed, tab, draft], openTabs: ["tab"], inSnapshot: [])
        runner.expect(Set(gone), equals: ["w", "d"], "an unlisted waiting session and a never-listed one; a live turn, a closed one and an open tab stay")
        runner.expect(SessionFleet.vanished(entries: [waiting], openTabs: [], inSnapshot: ["w"]), equals: [], "listed means present")
    }
    runner.test("a session in the fleet that is also a tab is listed once") {
        let ids = SessionFleet.memberIds(openTabs: ["r1", "r1"], entries: Array(ledger.entries.values), state: state)
        runner.expect(ids.filter { $0 == "r1" }.count, equals: 1, "once")
    }
}

runner.suite("fleet-signals-r2-03") {
    let t0 = SessionLedger.parseISO("2026-11-24T20:00:00.000Z")!
    func after(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }

    runner.test("counts know how many waits are long and how many results nobody has looked at") {
        let items = [
            FleetItem(state: .waiting, waitingSince: t0),
            FleetItem(state: .waiting, waitingSince: after(10)),
            FleetItem(state: .waiting, waitingSince: nil),
            FleetItem(state: .finished), FleetItem(state: .finished), FleetItem(state: .done),
            FleetItem(state: .needsYou(1)), FleetItem(state: .working), FleetItem(state: .idle),
        ]
        let c = SessionFleet.counts(items, now: after(20))
        runner.expect(c.waiting, equals: 3, "waiting")
        runner.expect(c.longWaiting, equals: 1, "only the wait that began 20 min ago is long; 10 min and unknown are not")
        runner.expect(c.finishedUnreviewed, equals: 2, "two finished, not looked at")
        runner.expect(c.finished, equals: 2, "the older name still reads the same number")
        runner.expect(c.total, equals: 9, "total")
        runner.expect(SessionFleet.counts(items, now: after(14)).longWaiting, equals: 0, "14 minutes is ordinary")
    }
    runner.test("the summary says how many waits are long; zero says nothing extra") {
        let c = FleetCounts(total: 6, working: 0, waiting: 5, needsYou: 0, finished: 1, longWaiting: 2)
        runner.expect(SessionFleet.summary(c, detail: .full), equals: "6 tabs \u{B7} 5 waiting (2 long) \u{B7} 1 finished", "full")
        runner.expect(SessionFleet.summary(c, detail: .minimal), equals: "5 waiting (2 long)", "minimal")
        let none = FleetCounts(total: 6, working: 0, waiting: 5, needsYou: 0, finished: 1)
        runner.expect(SessionFleet.summary(none, detail: .full), equals: "6 tabs \u{B7} 5 waiting \u{B7} 1 finished", "no long ones")
        runner.expect(SessionFleet.summary(FleetCounts(total: 3, working: 0, waiting: 0, needsYou: 0, finished: 3), detail: .compact), equals: "3 finished", "results reach the compact bar (the minimal one stays about people, as tested before)")
    }
    runner.test("the chip is quiet, then amber for a long wait, then orange for a person wanted") {
        runner.expect(SessionFleet.tone(FleetCounts(total: 4, working: 1, waiting: 2, needsYou: 0, finished: 1)), equals: .quiet, "ordinary waits and results are not alarms")
        runner.expect(SessionFleet.tone(FleetCounts(total: 4, working: 0, waiting: 2, needsYou: 0, longWaiting: 1)), equals: .longWait, "a long wait")
        runner.expect(SessionFleet.tone(FleetCounts(total: 4, working: 0, waiting: 2, needsYou: 1, longWaiting: 1)), equals: .needsYou, "needs-you wins")
    }
    runner.test("the rail badge counts needs-you, finished-unreviewed and long waits, and needs-you's colour wins") {
        runner.expect(SessionFleet.badge(FleetCounts(total: 5, working: 1, waiting: 3, needsYou: 0)), equals: nil, "nothing to look at, no badge")
        let onlyFinished = SessionFleet.badge(FleetCounts(total: 5, working: 0, waiting: 0, needsYou: 0, finished: 3))
        runner.expect(onlyFinished?.count, equals: 3, "three results")
        runner.expect(onlyFinished?.tone, equals: .review, "blue family when only results")
        let mixed = SessionFleet.badge(FleetCounts(total: 9, working: 0, waiting: 4, needsYou: 1, finished: 2, longWaiting: 3))
        runner.expect(mixed?.count, equals: 6, "1 + 2 + 3")
        runner.expect(mixed?.tone, equals: .urgent, "needs-you wins")
        let longOnly = SessionFleet.badge(FleetCounts(total: 9, working: 0, waiting: 4, needsYou: 0, finished: 0, longWaiting: 2))
        runner.expect(longOnly?.tone, equals: .urgent, "a long wait is urgent, not a result")
        runner.expect(mixed?.help, equals: "1 needs you \u{B7} 2 finished, not reviewed \u{B7} 3 long waits", "the tooltip names every part")
        runner.expect(longOnly?.help, equals: "2 long waits", "and only the parts that are there")
    }
    runner.test("the chip's tooltip says what the colours and counts mean") {
        let c = FleetCounts(total: 6, working: 0, waiting: 5, needsYou: 0, finished: 1, longWaiting: 2)
        let help = SessionFleet.help(c)
        runner.expect(help.contains("6 tabs"), "starts with the summary")
        runner.expect(help.contains("15 minutes"), "names the line for a long wait")
        runner.expect(help.contains("not been opened"), "says what finished means")
        runner.expect(help.contains("Click to open Sessions"), "and what a click does")
    }
}

runner.suite("session-display-name-r2-02") {
    runner.test("a name repeated in a heading is said once") {
        runner.expect(SessionTabTitle.display("# B53a B53a: v3.1 batch from the backlog status of 22.11", maxLength: 40), equals: "B53a: v3.1 batch from the backlog\u{2026}", "the measured case")
        runner.expect(SessionTabTitle.display("GATE-LANE GATE-LANE width", maxLength: 40), equals: "GATE-LANE width", "an identifier-like repeat")
        runner.expect(SessionTabTitle.display("b53a B53A done", maxLength: 40), equals: "B53A done", "case does not hide a repeat")
        runner.expect(SessionTabTitle.display("it had had a fix", maxLength: 40), equals: "it had had a fix", "ordinary words that repeat are left alone")
        runner.expect(SessionTabTitle.display("V2 then V2", maxLength: 40), equals: "V2 then V2", "only neighbours collapse")
    }
    runner.test("one name from what the tab was opened with, then its title, then its branch, then its id") {
        let msg = "# B53a B53a: v3.1 batch from the backlog status of 22.11\n\nOwner, verbatim"
        runner.expect(SessionDisplayName.make(id: "2f7d3e37-456b", isDraft: false, firstMessage: msg, title: "briefs/v31/b53a-security-hardening-left.md", branch: "marvin/tab/x"),
                      equals: "B53a: v3.1 batch from the backlog\u{2026}", "the first message wins, as on the tab strip")
        runner.expect(SessionDisplayName.make(id: "2f7d3e37-456b", isDraft: false, firstMessage: nil, title: "briefs/v31/b53a-security-hardening-left.md", branch: nil),
                      equals: "b53a security hardening left", "a file path is never a name")
        runner.expect(SessionDisplayName.make(id: "2f7d3e37-456b", isDraft: false, firstMessage: "  ", title: nil, branch: "marvin/tab/fix-the-thing"),
                      equals: "fix the thing", "the branch, humanised")
        runner.expect(SessionDisplayName.make(id: "2f7d3e37-456b", isDraft: false, firstMessage: nil, title: nil, branch: nil), equals: "2f7d3e37", "the id prefix is the last resort")
        runner.expect(SessionDisplayName.make(id: "x", isDraft: true, firstMessage: "# hi", title: nil, branch: nil), equals: "New chat", "a draft")
        runner.expect(SessionDisplayName.make(id: "x", isDraft: false, firstMessage: "@/Users/a/b.png @/Users/a/c.png Fix the login bug", title: nil, branch: nil), equals: "Fix the login bug", "attachment mentions are dropped")
    }
    runner.test("the notification title is the same name") {
        runner.expect(TabNotificationTitle.make(entryTitle: "briefs/v31/b53a-security-hardening-left.md", isDraft: false, id: "2f7d3e37-456b"), equals: "b53a security hardening left", "a path title")
        runner.expect(TabNotificationTitle.make(entryTitle: "briefs/v31/b53a-security-hardening-left.md", isDraft: false, id: "2f7d3e37-456b",
                                                firstMessage: "# B53a B53a: v3.1 batch from the backlog status of 22.11"), equals: "B53a: v3.1 batch from the backlog\u{2026}", "with the first message, the tab strip's name")
    }
    runner.test("the restart banner names the tabs with the same short names") {
        runner.expect(SessionRestartTrace.message(titles: ["B53a: v3.1 batch\u{2026}", "R1 RELEASE-V31"]), equals: "A restart cut off 2 turns: B53a: v3.1 batch\u{2026}, R1 RELEASE-V31.", "unchanged shape")
    }
}

runner.suite("session-row-text-r2-11") {
    let t0 = SessionLedger.parseISO("2026-11-24T20:00:00.000Z")!
    func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }
    func entry(_ build: (inout SessionEntry) -> Void) -> SessionEntry {
        var e = SessionEntry(id: "2f7d3e37-456b")
        e.tree = SessionTreeWire(mode: .worktree, path: "/p/.marvin/worktrees/tab-x", branch: "marvin/tab/fix-the-thing")
        e.diff = SessionDiffSummary(added: 3411, removed: 76, files: 53)
        e.plan = SessionPlanProgress(done: 4, total: 5)
        e.graphUsage = SessionGraphUsage(graphCalls: 9, fileReads: 0, bashReads: 14, ratio: 1.6)
        e.skills = SessionSkills(required: ["ponytail", "pr-review"], used: ["pr-review"], missing: ["ponytail"])
        e.costUsd = 4.21
        build(&e)
        return e
    }

    runner.test("the state sentence is short, starts with the state, and carries its own time") {
        runner.expect(SessionRowText.stateSentence(.needsYou(1), entry { _ in }, now: at(5)), equals: "Needs you", "needs you")
        runner.expect(SessionRowText.stateSentence(.needsYou(3), entry { _ in }, now: at(5)), equals: "Needs you (3)", "several")
        let w = entry { $0.waitingOn = .init(kind: "job", label: "gated commit", since: "2026-11-24T20:00:00.000Z") }
        runner.expect(SessionRowText.stateSentence(.waiting, w, now: at(12)), equals: "Waiting 12 min", "waiting, from the feed's own start")
        runner.expect(SessionRowText.stateSentence(.waiting, entry { _ in }, now: at(12)), equals: "Waiting", "no start, no invented time")
        let run = entry { $0.liveSince = t0 }
        runner.expect(SessionRowText.stateSentence(.working, run, now: at(4)), equals: "Working 4m", "working")
        let ended = entry { $0.lastTurnAt = t0 }
        runner.expect(SessionRowText.stateSentence(.finished, ended, now: at(6)), equals: "Finished 6m ago", "finished")
        runner.expect(SessionRowText.stateSentence(.done, ended, now: at(130)), equals: "Done 2h ago", "done")
        runner.expect(SessionRowText.stateSentence(.idle, ended, now: at(6)), equals: "Idle 6m", "idle")
        runner.expect(SessionRowText.stateSentence(.idle, entry { _ in }, now: at(6)), equals: "Idle", "idle with no turn")
        runner.expect(SessionRowText.stateSentence(.failed, ended, now: at(6)), equals: "Failed 6m ago", "failed")
        runner.expect(SessionRowText.stateSentence(.interrupted, ended, now: at(6)), equals: "Cut off", "cut off")
        runner.expect(SessionRowText.stateSentence(.draft, entry { _ in }, now: at(6)), equals: "New", "draft")
    }
    runner.test("ages read the way the rest of the pane reads them") {
        runner.expect(SessionRowText.ago(t0, now: at(0.5)), equals: "30s", "seconds")
        runner.expect(SessionRowText.ago(t0, now: at(59)), equals: "59m", "minutes")
        runner.expect(SessionRowText.ago(t0, now: at(60 * 25)), equals: "1d", "days")
        runner.expect(SessionRowText.ago(t0, now: at(-3)), equals: "0s", "a clock that ran ahead is not negative")
    }
    runner.test("line two is the one fact for the state, and never a metric") {
        let w = entry { $0.waitingOn = .init(kind: "job", label: " gated commit rerun after restart: baseline\n", since: "2026-11-24T20:00:00.000Z") }
        runner.expect(SessionRowText.keyFact(.waiting, w, now: at(12)), equals: "gated commit rerun after restart: baseline", "what it waits on, in the feed's words")
        runner.expect(SessionRowText.keyFact(.waiting, entry { $0.waitingOn = .init(kind: "job") }, now: at(1)), equals: "Waiting on a job", "no label, plain fallback")
        let c = entry { $0.pendingConfirms["u"] = PendingConfirmInfo(turnId: "t", toolUseId: "u", toolName: "Bash", excerpt: "git push origin main") }
        runner.expect(SessionRowText.keyFact(.needsYou(1), c, now: at(1)), equals: "Shell command: git push origin main", "what it asks to run")
        let q = entry { $0.attention = .init(kind: "prose-question", excerpt: "Shall I merge?") }
        runner.expect(SessionRowText.keyFact(.needsYou(1), q, now: at(1)), equals: "asked you a question", "a closing question")
        let cap = entry { $0.attention = .init(kind: "chain-cap", excerpt: "x") }
        runner.expect(SessionRowText.keyFact(.needsYou(1), cap, now: at(1)), equals: "stopped at the chain cap", "chain cap")
        let live = entry { $0.liveTurnId = "t"; $0.activity = .tool; $0.activityTool = "Bash" }
        runner.expect(SessionRowText.keyFact(.working, live, now: at(1)), equals: "using Bash", "what a working tab is doing")
        runner.expect(SessionRowText.keyFact(.working, entry { $0.liveTurnId = "t" }, now: at(1)), equals: "running", "no activity yet")
        runner.expect(SessionRowText.keyFact(.finished, entry { _ in }, now: at(1)), equals: "53 files \u{B7} +3411 \u{2212}76", "what to review")
        let merged = entry { $0.worktree = .init(slug: "s", branch: "marvin/tab/x", state: "session", commits: 3, dirty: false, mergedInto: "main") }
        runner.expect(SessionRowText.keyFact(.done, merged, now: at(1)), equals: "merged into main; close the tab to reclaim the branch", "nothing to review once merged")
        runner.expect(SessionRowText.keyFact(.interrupted, entry { _ in }, now: at(1)), equals: "a restart cut off its last turn", "interrupted")
        runner.expect(SessionRowText.keyFact(.failed, entry { _ in }, now: at(1)), equals: "its last turn ended with an error", "failed")
        runner.expect(SessionRowText.keyFact(.idle, entry { _ in }, now: at(1)), equals: "4/5 steps", "idle shows its plan")
        runner.expect(SessionRowText.keyFact(.idle, entry { $0.plan = nil }, now: at(1)), equals: "53 files \u{B7} +3411 \u{2212}76", "or its changes")
        runner.expect(SessionRowText.keyFact(.idle, entry { $0.plan = nil; $0.diff = nil }, now: at(1)), equals: "own branch fix-the-thing", "or where it works")
        runner.expect(SessionRowText.keyFact(.idle, SessionEntry(id: "z"), now: at(1)), equals: "shared checkout", "no tree facts, still a fact")
        runner.expect(SessionRowText.keyFact(.draft, entry { _ in }, now: at(1)), equals: "no message sent yet", "draft")
        for s in [SessionRowState.waiting, .working, .finished, .done, .idle, .failed, .interrupted, .needsYou(1)] {
            let text = SessionRowText.keyFact(s, entry { $0.waitingOn = .init(kind: "job"); $0.liveTurnId = "t" }, now: at(1)) ?? ""
            runner.expect(!text.contains("graph") && !text.contains("skills") && !text.contains("$") && !text.contains("reads"), "no metric on the row for \(s)")
        }
    }
    runner.test("the hover card holds what left the row, and says own branch, not isolated") {
        let e = entry {
            $0.worktree = .init(slug: "s", branch: "marvin/tab/fix-the-thing", state: "session", commits: 21, dirty: true, behind: 2)
            $0.plan = SessionPlanProgress(done: 4, total: 5, lastTodoAt: "2026-11-24T19:00:00.000Z", seeded: true)
        }
        let lines = SessionRowText.details(.waiting, e, now: at(5), name: "Fix the thing", claim: "Finish the gate", supervisorEnabled: false)
        let text = lines.joined(separator: "\n")
        runner.expect(lines.first, equals: "Fix the thing", "the full name first")
        runner.expect(text.contains("graph 9 \u{B7} reads 14 (1.6\u{D7})"), "graph and reads")
        runner.expect(text.contains("skills 1/2 used"), "skills")
        runner.expect(text.contains("not run: ponytail"), "which skill did not run")
        runner.expect(text.contains("$4.21"), "cost")
        runner.expect(text.contains("21 commits") && text.contains("behind by 2"), "commits and behind")
        runner.expect(text.contains("4/5 steps"), "plan")
        runner.expect(text.contains("53 files"), "diff")
        runner.expect(text.contains("Finish the gate"), "the backlog item it holds")
        runner.expect(text.contains("own branch marvin/tab/fix-the-thing"), "own branch")
        runner.expect(!text.contains("isolated"), "one word per concept")
        runner.expect(text.contains("2f7d3e37-456b"), "the id stays reachable")
        let notOpen = SessionRowText.details(.waiting, SessionEntry(id: "abc"), now: at(1), name: "abc", claim: nil, supervisorEnabled: false, isOpenTab: false)
        runner.expect(notOpen.contains("Not open as a tab. Open it to read the conversation."), "a session with no tab says so on its card")
        let bare = SessionRowText.details(.idle, SessionEntry(id: "abc"), now: at(1), name: "abc", claim: nil, supervisorEnabled: false)
        runner.expect(bare, equals: ["abc", "abc", "shared checkout"], "a session with nothing known prints only what is known")
    }
}

// MARK: - Backlog window and plans panel (pane standard, 25.11.2026)

// The Resolved tab is paged (ADR-0044 addendum, 27.11.2026): the open items and
// the counts come when the window opens, the archive a page at a time.
runner.suite("backlog-resolved-paging") {
    func row(_ id: String, _ status: String) -> BacklogItem {
        BacklogItem(id: id, title: id, body: "", status: status, severity: "med", created: "2026-11-01")
    }

    runner.test("a fresh read of the open items keeps the resolved rows already in hand, and drops one the server now lists as open") {
        let current = [row("a", "open"), row("r1", "done"), row("r2", "dismissed"), row("back", "done")]
        let merged = BacklogPaging.mergeOpen([row("a", "open"), row("b", "provisional"), row("back", "open")], into: current)
        runner.expect(merged.map(\.id), equals: ["a", "b", "back", "r1", "r2"], "open rows first, resolved rows kept, a reopened row is the open one")
        runner.expect(merged.first { $0.id == "back" }?.status, equals: "open", "the server's row wins")
    }

    runner.test("a page of the archive is appended, replaces a row it repeats, and a reset starts the resolved list over") {
        let current = [row("a", "open"), row("r1", "done"), row("r2", "done")]
        let next = BacklogPaging.mergePage([row("r2", "done"), row("r3", "dismissed")], into: current, reset: false)
        runner.expect(next.map(\.id), equals: ["a", "r1", "r2", "r3"], "no duplicate, page order kept")
        let again = BacklogPaging.mergePage([row("r9", "done")], into: current, reset: true)
        runner.expect(again.map(\.id), equals: ["a", "r9"], "reset drops the old resolved rows, keeps the open ones")
    }

    runner.test("the footer says how much is loaded, and disappears when everything is") {
        runner.expect((BacklogPaging.footer(loaded: 100, total: 2544) ?? "").contains("Showing 100 of 2544"), "partial load")
        runner.expect(BacklogPaging.footer(loaded: 2544, total: 2544) == nil, "complete load")
        runner.expect(BacklogPaging.pageSize, equals: 100, "a hundred at a time")
    }
}

runner.suite("backlog-browse-pane-standard") {
    let now = ISO8601DateFormatter().date(from: "2026-11-25T12:00:00Z")!
    func item(_ id: String, _ title: String, status: String = "open", severity: String = "med",
              created: String = "2026-11-20", kind: String? = nil, blocked: Bool? = nil, blockedOn: String? = nil,
              body: String = "", claimedBy: String? = nil, claimedBranch: String? = nil) -> BacklogItem {
        BacklogItem(id: id, title: title, body: body, status: status, severity: severity, created: created,
                    kind: kind, blocked: blocked, blockedOn: blockedOn, claimedBy: claimedBy, claimedBranch: claimedBranch)
    }
    let items = [
        item("a", "Fix retry jitter", severity: "high", created: "2026-11-24", kind: "bug"),
        item("b", "Document the groom review", severity: "low", created: "2026-10-01", kind: "docs"),
        item("c", "Rotate the signing key", severity: "high", created: "2026-09-01", blocked: true, blockedOn: "accountant sign-off"),
        item("d", "Auto-captured: flaky cache test", status: "provisional", severity: "med", created: "2026-11-25"),
        item("e", "Auto-captured: dead config key", status: "provisional", severity: "low", created: "2026-11-25"),
        item("f", "Shipped thing", status: "done", severity: "med", created: "2026-08-01"),
        item("g", "In flight", status: "doing", severity: "med", created: "2026-11-10", claimedBy: "8cb24ed6aaaa", claimedBranch: "marvin/tab/fix-the-thing"),
    ]

    runner.test("scopes split the list by status and count it") {
        let c = BacklogBrowse.counts(items)
        runner.expect(c.open, equals: 4, "open + doing")
        runner.expect(c.review, equals: 2, "provisional")
        runner.expect(c.resolved, equals: 1, "done + dismissed")
        let open = BacklogBrowse.filter(items, BacklogFilter(scope: .open))
        runner.expect(open.map(\.id), equals: ["a", "b", "c", "g"], "open scope keeps open and doing, in input order")
        runner.expect(BacklogBrowse.filter(items, BacklogFilter(scope: .review)).map(\.id), equals: ["d", "e"], "review scope is the provisional items")
    }

    runner.test("search needs every word, ignores case, and looks in body, kind and id") {
        let with = items + [item("h", "Unrelated", body: "mentions the Signing Key rotation")]
        runner.expect(BacklogBrowse.filter(with, BacklogFilter(query: "signing")).map(\.id), equals: ["c", "h"], "title and body")
        runner.expect(BacklogBrowse.filter(with, BacklogFilter(query: "SIGNING key rotate")).map(\.id), equals: ["c"], "every word, any case")
        runner.expect(BacklogBrowse.filter(with, BacklogFilter(query: "bug")).map(\.id), equals: ["a"], "kind is searchable")
        runner.expect(BacklogBrowse.filter(with, BacklogFilter(query: "   ")).count, equals: 5, "blank query matches all")
        runner.expect(BacklogBrowse.filter(with, BacklogFilter(query: "nothing like this")).isEmpty, "no match is empty")
    }

    runner.test("severity, kind and blocked filters narrow, and are counted") {
        var f = BacklogFilter()
        runner.expect(f.activeFilterCount, equals: 0, "default filter narrows nothing")
        f.severities = ["high"]
        runner.expect(BacklogBrowse.filter(items, f).map(\.id), equals: ["a", "c"], "high only")
        runner.expect(f.activeFilterCount, equals: 1, "counted")
        f.blocked = .hide
        runner.expect(BacklogBrowse.filter(items, f).map(\.id), equals: ["a"], "hide blocked")
        f.blocked = .only
        f.severities = ["high", "med", "low"]
        runner.expect(BacklogBrowse.filter(items, f).map(\.id), equals: ["c"], "only blocked")
        f.blocked = .all
        f.hiddenKinds = ["bug", "docs"]
        runner.expect(BacklogBrowse.filter(items, f).map(\.id), equals: ["c", "g"], "hidden kinds drop out, unclassified stays")
        f.onlyIds = ["g"]
        runner.expect(BacklogBrowse.filter(items, f).map(\.id), equals: ["g"], "flagged-only narrows")
        runner.expect(f.activeFilterCount, equals: 2, "kinds and flagged both counted")
        runner.expect(f.isNarrowed, "a filter narrows")
        runner.expect(!BacklogFilter(scope: .resolved).isNarrowed, "a scope alone is not a narrowing")
        runner.expect(BacklogFilter(query: "x").isNarrowed, "a search narrows")
    }

    runner.test("sorting is by severity then newest, or by age, or by title, and is stable") {
        let open = BacklogBrowse.filter(items, BacklogFilter(scope: .open))
        runner.expect(BacklogBrowse.sort(open, by: .severity).map(\.id), equals: ["a", "c", "g", "b"], "severity, newest first within a band")
        runner.expect(BacklogBrowse.sort(open, by: .newest).map(\.id), equals: ["a", "g", "b", "c"], "newest")
        runner.expect(BacklogBrowse.sort(open, by: .oldest).map(\.id), equals: ["c", "b", "g", "a"], "oldest")
        runner.expect(BacklogBrowse.sort(open, by: .title).map(\.id), equals: ["b", "a", "g", "c"], "title")
        let ties = [item("z", "Same", created: "2026-11-01"), item("y", "Same", created: "2026-11-01")]
        runner.expect(BacklogBrowse.sort(ties, by: .oldest).map(\.id), equals: ["y", "z"], "equal keys fall back to the id")
    }

    runner.test("groups carry a title and a count, empty bands vanish, order is fixed") {
        let open = BacklogBrowse.sort(BacklogBrowse.filter(items, BacklogFilter(scope: .open)), by: .severity)
        let bySeverity = BacklogBrowse.sections(open, group: .severity, now: now)
        runner.expect(bySeverity.map(\.title), equals: ["High", "Medium", "Low"], "severity bands in rank order")
        runner.expect(bySeverity.map { $0.items.count }, equals: [2, 1, 1], "counts")
        let byKind = BacklogBrowse.sections(open, group: .kind, now: now)
        runner.expect(byKind.map(\.title), equals: ["Bug", "Docs", "Unclassified"], "kind order, unclassified last")
        let byStatus = BacklogBrowse.sections(open, group: .status, now: now)
        runner.expect(byStatus.map(\.title), equals: ["In progress", "Open"], "status bands")
        let byAge = BacklogBrowse.sections(open, group: .age, now: now)
        runner.expect(byAge.map(\.title), equals: ["Added this week", "Added this month", "Older"], "age bands")
        runner.expect(byAge.map { $0.items.map(\.id) }, equals: [["a"], ["g"], ["c", "b"]], "age membership")
        let none = BacklogBrowse.sections(open, group: .none, now: now)
        runner.expect(none.count, equals: 1, "one untitled band")
        runner.expect(none[0].title, equals: "", "untitled")
        runner.expect(BacklogBrowse.sections([], group: .severity, now: now).isEmpty, "nothing to band")
        runner.expect(BacklogBrowse.sections([], group: .none, now: now).isEmpty, "nothing, no empty band")
    }

    runner.test("a row's second line leads with where the item stands, then severity, kind and age") {
        runner.expect(BacklogRowText.secondary(items[0], now: now), equals: "High · bug · 1d", "a plain open item says nothing about status")
        runner.expect(BacklogRowText.secondary(items[2], now: now), equals: "Blocked · waits on accountant sign-off · High · 2mo", "blocked leads, with its reason; no kind, nothing invented")
        runner.expect(BacklogRowText.secondary(item("x", "x", blocked: true), now: now), equals: "Blocked · Medium · 5d", "blocked without a reason says so")
        runner.expect(BacklogRowText.secondary(items[6], now: now), equals: "In progress · tab: fix-the-thing · Medium · 2w", "who holds it")
        runner.expect(BacklogRowText.secondary(item("y", "y", status: "doing", blocked: true, blockedOn: "a review", claimedBy: "8cb24ed6aaaa"), now: now),
                      equals: "In progress · session 8cb24ed6 · Blocked · waits on a review · Medium · 5d", "doing and blocked say both")
        runner.expect(BacklogRowText.secondary(items[3], now: now), equals: "Auto-captured · Medium · today", "provisional")
        runner.expect(BacklogRowText.secondary(items[5], now: now), equals: "Done · Medium · 3mo", "resolved")
        runner.expect(BacklogRowText.secondary(item("w", "w", created: "garbage"), now: now), equals: "Medium", "an unreadable date is left out")
    }

    runner.test("age is as short as a line allows") {
        func age(_ d: String) -> String? { BacklogAge.label(created: d, now: now) }
        runner.expect(age("2026-11-25"), equals: "today", "same day")
        runner.expect(age("2026-11-24"), equals: "1d", "a day")
        runner.expect(age("2026-11-11"), equals: "2w", "two weeks")
        runner.expect(age("2026-09-25"), equals: "2mo", "two months")
        runner.expect(age("2024-01-01"), equals: "2y", "two years")
        runner.expect(age("2026-11-25T10:00:00.000Z"), equals: "today", "a full timestamp reads too")
        runner.expect(age("2027-01-01"), equals: "today", "a future date is not negative")
        runner.expect(age("") == nil, "empty is unknown")
    }

    runner.test("each status offers exactly one visible action and the rest in the menu") {
        let prov = BacklogRowActions.forStatus("provisional")
        runner.expect(prov.primary, equals: .keep, "a capture is kept or not")
        runner.expect(prov.menu, equals: [.dismiss], "dismiss is away from keep")
        let open = BacklogRowActions.forStatus("open")
        runner.expect(open.primary, equals: .plan, "open work is planned")
        runner.expect(open.menu, equals: [.done, .export, .dismiss], "the rest")
        runner.expect(BacklogRowActions.forStatus("doing").primary, equals: .done, "work in flight is finished")
        runner.expect(BacklogRowActions.forStatus("done").primary, equals: .reopen, "a resolved item reopens")
        runner.expect(BacklogRowActions.forStatus("dismissed").menu.isEmpty, "nothing else on a resolved row")
        runner.expect(BacklogAction.dismiss.isDestructive, "dismiss is the destructive one")
        runner.expect(!BacklogAction.done.isDestructive, "done is not")
        runner.expect(BacklogAction.keep.targetStatus, equals: "open", "keep opens it")
        runner.expect(BacklogAction.dismiss.targetStatus, equals: "dismissed", "dismiss dismisses")
        runner.expect(BacklogAction.plan.targetStatus == nil, "planning is not a status change here")
    }

    runner.test("a bulk review names its count, and only ever touches captures") {
        let shown = BacklogBrowse.filter(items, BacklogFilter(scope: .review))
        let all = BacklogBulk.targets(selected: [], shown: shown)
        runner.expect(all.items.map(\.id), equals: ["d", "e"], "nothing selected: every capture shown")
        runner.expect(!all.fromSelection, "not from a selection")
        runner.expect(BacklogBulk.buttonTitle(.keep, all), equals: "Keep all 2…", "the count is on the button")
        runner.expect(BacklogBulk.confirmTitle(.dismiss, all), equals: "Dismiss all 2 auto-captured items?", "and in the question")
        let one = BacklogBulk.targets(selected: ["d"], shown: shown)
        runner.expect(one.items.count, equals: 2, "a single selected item is not a bulk subject")
        let sel = BacklogBulk.targets(selected: ["d", "e", "a"], shown: shown + [items[0]])
        runner.expect(sel.items.map(\.id), equals: ["d", "e"], "a non-capture in the selection is ignored")
        runner.expect(sel.fromSelection, "two captures selected: the selection is the subject")
        runner.expect(BacklogBulk.buttonTitle(.dismiss, sel), equals: "Dismiss 2 selected…", "selected wording")
        runner.expect(BacklogBulk.confirmTitle(.keep, sel), equals: "Keep the 2 selected auto-captured items?", "selected question")
        runner.expect(BacklogBulk.targets(selected: ["a", "b"], shown: [items[0], items[1]]).items.isEmpty, "open items are never a bulk target")
        runner.expect(BacklogBulk.Kind.keep.status, equals: "open", "keep opens")
        runner.expect(BacklogBulk.Kind.dismiss.status, equals: "dismissed", "dismiss dismisses")
    }

    runner.test("a body splits into description, dated notes and links") {
        let body = """
        The capped delay synchronises clients. See https://example.com/issue/12.

        > note 2026-11-10 — waiting on the retry design
        > dismissed — superseded by the new client
        > a free line

        <!-- marvin:links -->
        **Related:** [ADR-0044](docs/decisions/0044.md) · [[backlog-groom]]
        """
        let p = BacklogBody.parse(body)
        runner.expect(p.text, equals: "The capped delay synchronises clients. See https://example.com/issue/12.", "description without notes or trailer")
        runner.expect(p.notes.count, equals: 3, "three notes")
        runner.expect(p.notes[0], equals: BacklogNote(date: "2026-11-10", label: "note", text: "waiting on the retry design"), "dated note")
        runner.expect(p.notes[1], equals: BacklogNote(date: nil, label: "dismissed", text: "superseded by the new client"), "resolution note")
        runner.expect(p.notes[2], equals: BacklogNote(date: nil, label: "note", text: "a free line"), "free note")
        runner.expect(p.links.map(\.target), equals: ["docs/decisions/0044.md", "backlog-groom", "https://example.com/issue/12"], "related links first, then bare urls, trailing dot dropped")
        runner.expect(p.links[0].label, equals: "ADR-0044", "link label")
        runner.expect(BacklogBody.parse("").text, equals: "", "empty body")
        runner.expect(BacklogBody.parse("One.\n\n\n\n> note x\n\n\nTwo.").text, equals: "One.\n\nTwo.", "the gaps notes leave behind are closed")
    }

    runner.test("folded groups are remembered, and the default can be folded too") {
        var d = BrowseDisclosure(raw: "")
        runner.expect(!d.isCollapsed("high"), "open by default")
        d.toggle("high")
        runner.expect(d.isCollapsed("high"), "folded")
        runner.expect(BrowseDisclosure(raw: d.raw).isCollapsed("high"), "survives a string round trip")
        d.toggle("high")
        runner.expect(d.raw, equals: "", "back to default stores nothing")
        runner.expect(d.isCollapsed("older", defaultCollapsed: true), "folded by default")
        d.toggle("older", defaultCollapsed: true)
        runner.expect(!d.isCollapsed("older", defaultCollapsed: true), "opened")
        runner.expect(!BrowseDisclosure(raw: d.raw).isCollapsed("older", defaultCollapsed: true), "an opened default-folded group stays open")
        d.prune(keeping: ["high"])
        runner.expect(d.raw, equals: "", "choices about vanished groups are dropped")
    }

    runner.test("the remembered window size survives, clamped to what the window allows") {
        runner.expect(WindowSizeMemory.encode(width: 940.4, height: 700), equals: "940,700", "encode")
        let ok = WindowSizeMemory.decode("940,700", minWidth: 720, minHeight: 520)
        runner.expect(ok?.width == 940 && ok?.height == 700, "decode")
        let small = WindowSizeMemory.decode("300,200", minWidth: 720, minHeight: 520)
        runner.expect(small?.width == 720 && small?.height == 520, "never below the minimum")
        runner.expect(WindowSizeMemory.decode("garbage", minWidth: 1, minHeight: 1) == nil, "garbage is ignored")
        runner.expect(WindowSizeMemory.decode("", minWidth: 1, minHeight: 1) == nil, "empty is ignored")
    }
}

runner.suite("plans-pane-standard") {
    let now = ISO8601DateFormatter().date(from: "2026-11-25T12:00:00Z")!
    func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
    func plan(_ id: String, _ title: String, done: Int, of total: Int) -> Plan {
        let steps = (1...max(total, 1)).map { PlanStep(content: "Step \($0) of \(title)", status: $0 <= done ? "completed" : "pending") }
        return Plan(id: id, title: title, text: "", path: nil, steps: total == 0 ? [] : steps)
    }

    runner.test("a step state has its own glyph and its own word, so colour is never the only cue") {
        let states = ["pending", "in_progress", "completed", TodoItem.superseded].map(PlanStepState.init(status:))
        runner.expect(states, equals: [.pending, .inProgress, .completed, .superseded], "mapping")
        runner.expect(Set(states.map(\.glyph)).count, equals: 4, "four different glyphs")
        runner.expect(Set(states.map(\.word)).count, equals: 4, "four different words")
        runner.expect(PlanStepState.superseded.word, equals: "Superseded", "superseded reads as superseded")
        runner.expect(PlanStepState.superseded.glyph != PlanStepState.completed.glyph, "never the tick of a done step")
        runner.expect(PlanStepState(status: "something else"), equals: .pending, "unknown reads as pending")
        runner.expect(PlanStepState.superseded.isClosed && PlanStepState.completed.isClosed, "both are out of the way")
        runner.expect(!PlanStepState.superseded.countsAsDone, "superseded is not done")
    }

    runner.test("progress is done over total, and a sub-step count leaves out superseded ones") {
        runner.expect(PlanProgressText.text(done: 3, total: 12), equals: "3 / 12", "done / total")
        runner.expect(PlanProgressText.fraction(done: 3, total: 12), equals: 0.25, "bar fill")
        runner.expect(PlanProgressText.fraction(done: 0, total: 0), equals: 0, "no steps, no divide")
        let step = PlanStep(content: "x", status: "in_progress", subtasks: [
            TodoItem(content: "a", status: "completed", activeForm: nil),
            TodoItem(content: "b", status: "pending", activeForm: nil),
            TodoItem(content: "c", status: TodoItem.superseded, activeForm: nil),
        ])
        let sub = PlanProgressText.sub(step)
        runner.expect(sub.done == 1 && sub.total == 2 && sub.superseded == 1, "1 of 2, one superseded set aside")
    }

    runner.test("a long step shows its lead and keeps the whole text one click away") {
        let long = "**Wire the gate.** The gate reads the diff the commit seals and refuses a boundary path without both reviews, then logs the refusal for the practice loop."
        runner.expect(PlanStepDisplay.lead(long), equals: "Wire the gate.", "the bold lead")
        runner.expect(PlanStepDisplay.hasMore(long), "the rest can be expanded")
        runner.expect(!PlanStepDisplay.hasMore("Add the retry test"), "a short step has nothing to expand")
        runner.expect(!PlanStepDisplay.hasMore("**Add the retry test**"), "emphasis alone is not 'more'")
        runner.expect(PlanStepDisplay.full(long), equals: "Wire the gate. The gate reads the diff the commit seals and refuses a boundary path without both reviews, then logs the refusal for the practice loop.", "emphasis markers are dropped from the full text")
    }

    runner.test("a plan says how fresh it is, and flags one that has gone quiet") {
        runner.expect(PlanFreshness.label(updated: ago(0.2), now: now), equals: "updated just now", "seconds")
        runner.expect(PlanFreshness.label(updated: ago(12), now: now), equals: "updated 12m ago", "minutes")
        runner.expect(PlanFreshness.label(updated: ago(180), now: now), equals: "updated 3h ago", "hours")
        runner.expect(PlanFreshness.label(updated: ago(60 * 50), now: now), equals: "updated 2d ago", "days")
        runner.expect(PlanFreshness.label(updated: nil, now: now) == nil, "no date, no claim")
        runner.expect(PlanFreshness.isStale(updated: ago(45), complete: false, now: now), "an unfinished plan quiet for 45 minutes is stale")
        runner.expect(!PlanFreshness.isStale(updated: ago(12), complete: false, now: now), "12 minutes is not")
        runner.expect(!PlanFreshness.isStale(updated: ago(60 * 40), complete: true, now: now), "a finished plan is never stale")
        runner.expect(!PlanFreshness.isStale(updated: nil, complete: false, now: now), "unknown is not flagged")
    }

    runner.test("past plans are grouped active, recent, older, newest first") {
        let plans = [
            plan("old1", "Old finished", done: 4, of: 4),
            plan("act", "Retry backoff", done: 3, of: 12),
            plan("rec1", "Recent finished", done: 2, of: 2),
            plan("rec2", "Recent unfinished", done: 1, of: 5),
            plan("nodate-open", "No date, unfinished", done: 0, of: 3),
            plan("nodate-done", "No date, finished", done: 3, of: 3),
        ]
        let dates: [String: Date] = ["old1": ago(60 * 24 * 20), "act": ago(3), "rec1": ago(60 * 24 * 2), "rec2": ago(60 * 5)]
        let s = PlanBrowse.sections(plans, activeId: "act", updated: { dates[$0.id] }, now: now, query: "")
        runner.expect(s.map(\.kind), equals: [.active, .recent, .older], "three groups")
        runner.expect(s[0].plans.map(\.id), equals: ["act"], "the active plan is alone in its group")
        runner.expect(s[1].plans.map(\.id), equals: ["rec2", "rec1", "nodate-open"], "recent, newest first, undated unfinished last")
        runner.expect(s[2].plans.map(\.id), equals: ["old1", "nodate-done"], "older, undated finished last")
        runner.expect(PlanGroupKind.older.title, equals: "Older", "title")
        runner.expect(PlanGroupKind.older.startsCollapsed && !PlanGroupKind.active.startsCollapsed && !PlanGroupKind.recent.startsCollapsed, "only older starts folded")
    }

    runner.test("a search narrows by title or step text, and an empty group vanishes") {
        let plans = [plan("a", "Retry backoff", done: 1, of: 3), plan("b", "Cache layer", done: 0, of: 2)]
        let s = PlanBrowse.sections(plans, activeId: nil, updated: { _ in nil }, now: now, query: "cache")
        runner.expect(s.flatMap { $0.plans.map(\.id) }, equals: ["b"], "title match")
        runner.expect(PlanBrowse.sections(plans, activeId: nil, updated: { _ in nil }, now: now, query: "step 2 of retry").flatMap { $0.plans.map(\.id) }, equals: ["a"], "a step's text matches")
        runner.expect(PlanBrowse.sections(plans, activeId: nil, updated: { _ in nil }, now: now, query: "zzz").isEmpty, "nothing matches, nothing shows")
        runner.expect(PlanBrowse.sections([], activeId: nil, updated: { _ in nil }, now: now, query: "").isEmpty, "no plans")
    }

    runner.test("a finished plan is one line; an unfinished one shows its steps; the active one always does") {
        runner.expect(PlanBrowse.startsExpanded(plan("a", "A", done: 2, of: 2), isActive: false) == false, "finished and not active: folded")
        runner.expect(PlanBrowse.startsExpanded(plan("a", "A", done: 2, of: 2), isActive: true) == false, "finished is folded even when active")
        runner.expect(PlanBrowse.startsExpanded(plan("a", "A", done: 1, of: 2), isActive: true), "active and unfinished: open")
        runner.expect(PlanBrowse.startsExpanded(plan("a", "A", done: 1, of: 2), isActive: false) == false, "unfinished but not active: folded")
    }

    runner.test("sub-steps of a finished step fold away; those of a step still in play stay open") {
        let sub = [TodoItem(content: "a", status: "completed", activeForm: nil)]
        runner.expect(PlanBrowse.subStepsStartOpen(PlanStep(content: "x", status: "in_progress", subtasks: sub)), "in progress: open")
        runner.expect(PlanBrowse.subStepsStartOpen(PlanStep(content: "x", status: "pending", subtasks: sub)), "pending: open")
        runner.expect(!PlanBrowse.subStepsStartOpen(PlanStep(content: "x", status: "completed", subtasks: sub)), "done: folded")
    }
}

runner.suite("status-bar-text-r2-14") {
    runner.test("the context figure states its limit") {
        runner.expect(StatusBarText.windowLabel(1_000_000), equals: "1M", "a million")
        runner.expect(StatusBarText.windowLabel(200_000), equals: "200K", "two hundred thousand")
        runner.expect(StatusBarText.windowLabel(1_500_000), equals: "1.5M", "a fraction of a million")
        runner.expect(StatusBarText.windowLabel(1_048_576), equals: "1M", "binary million reads as a million")
        runner.expect(StatusBarText.context(residentTokens: 196_400, window: 1_000_000, full: true), equals: "ctx 196K / 1M", "full")
        runner.expect(StatusBarText.context(residentTokens: 196_400, window: 1_000_000, full: false), equals: "196K/1M", "compact")
        runner.expect(StatusBarText.context(residentTokens: 4_000, window: 0, full: true), equals: "ctx 4K", "no known window, no invented limit")
    }
    runner.test("the cost figure says what period it is") {
        runner.expect(StatusBarText.costChip("\u{2248}$431.27", full: true), equals: "today \u{2248}$431.27", "full")
        runner.expect(StatusBarText.costChip("\u{2248}$431.27", full: false), equals: "\u{2248}$431.27", "compact keeps the figure alone")
    }
    runner.test("the sync figure says what it counts, in plain numbers") {
        let help = StatusBarText.syncHelp(ahead: 2171, behind: 0, upstream: "origin/feature/x")
        runner.expect(help.contains("2171 commits not pushed"), "ahead, without a thousands separator that reads as a decimal")
        runner.expect(help.contains("origin/feature/x"), "names the upstream")
        runner.expect(help.contains("Click to pull, then push"), "and what a click does")
        runner.expect(StatusBarText.syncHelp(ahead: 1, behind: 3, upstream: "origin/main").contains("1 commit not pushed"), "singular")
        runner.expect(StatusBarText.syncHelp(ahead: 1, behind: 3, upstream: "origin/main").contains("3 commits to pull"), "behind")
        runner.expect(StatusBarText.syncHelp(ahead: 0, behind: 0, upstream: "origin/main").contains("Up to date"), "nothing to move")
    }
    runner.test("the graph and reads counter is explained as how MARVIN worked, not as an error") {
        let text = StatusBarText.graphReadsHelp(graph: 164, reads: 273, hint: "Reads outpace graph lookups")
        runner.expect(text.contains("164 graph lookups") && text.contains("273 file reads"), "both numbers in words")
        runner.expect(text.contains("not an error"), "and the word that stops it reading as one")
        runner.expect(text.contains("Reads outpace graph lookups"), "the existing hint stays")
    }
}

// ─── Sessions pane, round 3 (25.11.2026): every group collapses, Finished is quiet, the badge counts what needs a person ───

runner.suite("sessions-groups-r3") {
    let now = Date(timeIntervalSince1970: 3_000_000)
    func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }

    runner.test("groups appear in the order attention asks for them") {
        runner.expect(SessionGroupId.displayOrder.map(\.rawValue),
                      equals: ["needsYou", "working", "waiting", "finished", "integrate", "idle", "history"],
                      "Needs you, Working, Waiting, Finished, then the quiet ones")
    }
    runner.test("collapse state toggles, and survives a round trip through storage, per project") {
        var c = SessionGroupCollapse()
        runner.expect(!c.isCollapsed(.finished), "everything starts open")
        c.toggle(.finished)
        runner.expect(c.isCollapsed(.finished), "toggled shut")
        runner.expect(!c.isCollapsed(.idle), "only that group")
        let back = SessionGroupCollapse(stored: c.stored)
        runner.expect(back, equals: c, "restored from what was stored")
        runner.expect(SessionGroupCollapse(stored: ["finished", "nonsense"]).isCollapsed(.finished), "an unknown name is ignored, the known one kept")
        runner.expect(SessionGroupCollapse(stored: nil), equals: SessionGroupCollapse(), "nothing stored, nothing collapsed")
        c.toggle(.finished)
        runner.expect(!c.isCollapsed(.finished), "toggled open again")
        runner.expect(SessionGroupCollapse.storageKey(projectId: "p1") != SessionGroupCollapse.storageKey(projectId: "p2"), "one key per project")
    }
    runner.test("a finished session nobody can select leaves after an hour, and a merged one after minutes") {
        runner.expect(!FinishedPolicy.isSettled(hasTab: false, merged: false, endedAt: ago(59), now: now), "59 minutes: still worth a glance")
        runner.expect(FinishedPolicy.isSettled(hasTab: false, merged: false, endedAt: ago(61), now: now), "an hour: nobody is going to look")
        runner.expect(!FinishedPolicy.isSettled(hasTab: false, merged: true, endedAt: ago(2), now: now), "merged two minutes ago: the person may still want to see it land")
        runner.expect(FinishedPolicy.isSettled(hasTab: false, merged: true, endedAt: ago(6), now: now), "merged and six minutes old: gone")
        runner.expect(!FinishedPolicy.isSettled(hasTab: true, merged: true, endedAt: ago(5_000), now: now), "a tab is still a reminder, however old and however merged")
        runner.expect(!FinishedPolicy.isSettled(hasTab: false, merged: false, endedAt: nil, now: now), "no end time makes no claim")
    }
    runner.test("Finished shows the five most recent, merged ones last, and says how many it holds back") {
        var rows: [FinishedPolicy.Row] = (0..<8).map { FinishedPolicy.Row(id: "r\($0)", endedAt: ago(Double($0) + 1), hasTab: true, merged: false) }
        rows.append(.init(id: "merged-new", endedAt: ago(0.5), hasTab: true, merged: true))
        let quiet = FinishedPolicy.plan(rows, showAll: false)
        runner.expect(quiet.shown, equals: ["r0", "r1", "r2", "r3", "r4"], "newest first, the merged one does not take a place")
        runner.expect(quiet.hiddenCount, equals: 4, "three more plus the merged one")
        runner.expect(FinishedPolicy.plan(rows, showAll: true).shown.count, equals: 9, "Show all shows all")
        runner.expect(FinishedPolicy.plan(rows, showAll: true).shown.last, equals: "merged-new", "the merged one is still last")
        runner.expect(FinishedPolicy.plan(Array(rows.prefix(5)), showAll: false).hiddenCount, equals: 0, "five or fewer: nothing to reveal")
        runner.expect(FinishedPolicy.plan([], showAll: false).shown, equals: [], "empty")
    }
    runner.test("marking everything reviewed writes marks only, and Undo puts back exactly what was there") {
        let reviewed: [String: Date] = ["b": ago(500)]
        let ended: [String: Date] = ["a": ago(30), "b": ago(20), "c": ago(10)]
        let out = ReviewMarks.markAll(ids: ["a", "b", "c"], reviewed: reviewed, lastTurnAt: { ended[$0] }, now: now)
        runner.expect(out.reviewed["a"], equals: now, "a is marked at now")
        runner.expect(out.reviewed["b"], equals: now, "b's older mark moves forward")
        runner.expect(out.reviewed.count, equals: 3, "nothing else gained a mark")
        let undone = ReviewMarks.undo(out.undo, reviewed: out.reviewed)
        runner.expect(undone, equals: reviewed, "back to one old mark, the other two have none again")
        var touched = out.reviewed
        touched["a"] = now.addingTimeInterval(60)
        runner.expect(ReviewMarks.undo(out.undo, reviewed: touched)["a"], equals: now.addingTimeInterval(60), "a mark made since is not taken back")
        let again = ReviewMarks.markAll(ids: ["a"], reviewed: out.reviewed, lastTurnAt: { ended[$0] }, now: now)
        runner.expect(again.undo.isEmpty, "nothing changed, nothing to undo")
    }
    runner.test("merged and removed worktrees say so, in a word, on the row") {
        func entry(_ mutate: (inout SessionEntry) -> Void) -> SessionEntry {
            var e = SessionEntry(id: "x"); e.lastTurnAt = ago(30); e.diff = SessionDiffSummary(added: 3, removed: 1, files: 2); mutate(&e); return e
        }
        let merged = entry { $0.worktree = .init(slug: "s", branch: "marvin/tab/x", state: "merged", commits: 2, dirty: false, mergedInto: "main") }
        runner.expect(merged.isMergedOrGone, "merged")
        runner.expect(SessionRowText.keyFact(.finished, merged, now: now), equals: "merged", "named on line 2")
        let gone = entry { $0.tree = SessionTreeWire(mode: .worktree, slug: "s", branch: "marvin/tab/x", present: false) }
        runner.expect(gone.isMergedOrGone, "the checkout is gone")
        runner.expect(SessionRowText.keyFact(.finished, gone, now: now), equals: "worktree gone", "named on line 2")
        let live = entry { $0.tree = SessionTreeWire(mode: .worktree, slug: "s", branch: "marvin/tab/x", present: true) }
        runner.expect(!live.isMergedOrGone, "a present checkout is not gone")
        runner.expect(!entry { _ in }.isMergedOrGone, "a shared checkout has nothing to lose")
        runner.expect(SessionRowText.keyFact(.finished, live, now: now), equals: "2 files \u{B7} +3 \u{2212}1", "an ordinary finished row keeps its changes line")
    }
    runner.test("a narrow Finished row drops the word its group header already says") {
        var e = SessionEntry(id: "x"); e.lastTurnAt = ago(14 * 60)
        runner.expect(SessionRowText.narrowSentence(.finished, e, now: now), equals: "14h ago", "just the age")
        runner.expect(SessionRowText.stateSentence(.finished, e, now: now), equals: "Finished 14h ago", "the full sentence is unchanged")
        runner.expect(SessionRowText.narrowSentence(.waiting, e, now: now), equals: SessionRowText.stateSentence(.waiting, e, now: now), "other states keep theirs")
        runner.expect(SessionRowText.narrowSentence(.finished, SessionEntry(id: "y"), now: now), equals: "Finished", "no end time, no invented age")
    }
    runner.test("the rail badge counts what needs a person, not history") {
        let items: [FleetItem] =
            [FleetItem(state: .needsYou(1))]
            + [FleetItem(state: .failed, hasTab: true, endedAt: ago(600))]
            + [FleetItem(state: .interrupted, hasTab: false, endedAt: ago(10))]
            + [FleetItem(state: .failed, hasTab: false, endedAt: ago(600))]
            + (0..<3).map { _ in FleetItem(state: .finished, hasTab: true) }
            + (0..<45).map { _ in FleetItem(state: .finished, hasTab: false) }
            + [FleetItem(state: .waiting, waitingSince: ago(20))]
        let c = SessionFleet.counts(items, now: now)
        runner.expect(c.finished, equals: 3, "finished counts the ones with a tab; the 45 without are history")
        runner.expect(c.attention, equals: 2, "a failure with a tab, and a fresh cut-off without one; a stale tabless failure is history")
        let badge = SessionFleet.badge(c)
        runner.expect(badge?.count, equals: 1 + 2 + 3 + 1, "needs you, failed/cut off, finished with a tab, long wait")
        runner.expect(badge?.tone, equals: .urgent, "a person is wanted")
        runner.expect(badge?.help.contains("2 failed or cut off") == true, "and the tooltip says what the number is")
        runner.expect(SessionFleet.summary(c, detail: .full).contains("3 finished"), "the status bar reads the same finished count as the badge")
        runner.expect(SessionFleet.summary(c, detail: .full).contains("2 failed"), "and the failures, which the badge also counts")
        runner.expect(SessionFleet.badge(SessionFleet.counts([FleetItem(state: .finished, hasTab: false)], now: now)) == nil, "a tabless finished session alone lights nothing")
    }
}

// MARK: - editor area regressions (owner, 25.11.2026: tab bar, Markdown preview toggle, header gone)
//
// The W-11 work-area change put `.clipped()` on the editor column. Clipping an
// AppKit-backed view (the `VSplitView` inside it) drops the safe area SwiftUI hands
// its content, so the tab bar and the file header - 61 pt of chrome - were laid
// out UNDER the 52 pt title bar and the editor looked chromeless. Nothing in the
// code had been deleted, which is why a read of the source found nothing. These
// tests pin the decisions as values and the source shape that lost them.

private let editorMacosDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path

runner.suite("editor area: Markdown preview toggle") {
    runner.test("only Markdown files have a preview") {
        runner.expect(MarkdownPreviewToggle.isPreviewable("/p/docs/0616-adr.md"), ".md")
        runner.expect(MarkdownPreviewToggle.isPreviewable("/p/README.MARKDOWN"), "case does not matter")
        runner.expect(MarkdownPreviewToggle.isPreviewable("/p/page.mdx"), ".mdx")
        runner.expect(!MarkdownPreviewToggle.isPreviewable("/p/Sources/App.swift"), "source has none")
        runner.expect(!MarkdownPreviewToggle.isPreviewable("/p/notes"), "no extension")
    }
    runner.test("a Markdown file opens as source, and a toggle flips only that file") {
        var previewing: Set<String> = []
        runner.expect(MarkdownPreviewToggle.mode(for: "/p/a.md", previewing: previewing), equals: .source, "the default is the source")
        MarkdownPreviewToggle.toggle("/p/a.md", in: &previewing)
        runner.expect(MarkdownPreviewToggle.mode(for: "/p/a.md", previewing: previewing), equals: .preview, "after one toggle")
        runner.expect(MarkdownPreviewToggle.mode(for: "/p/b.md", previewing: previewing), equals: .source, "another file is untouched")
        MarkdownPreviewToggle.toggle("/p/a.md", in: &previewing)
        runner.expect(MarkdownPreviewToggle.mode(for: "/p/a.md", previewing: previewing), equals: .source, "and back")
    }
    runner.test("a file with no preview is never previewed, whatever the set holds") {
        runner.expect(MarkdownPreviewToggle.mode(for: "/p/a.swift", previewing: ["/p/a.swift"]), equals: .source, "no preview for source")
        var previewing: Set<String> = []
        MarkdownPreviewToggle.toggle("/p/a.swift", in: &previewing)
        runner.expect(previewing.isEmpty, "toggling a non-Markdown file changes nothing")
    }
    runner.test("the control names the action it will perform, not the state it is in") {
        let toSource = MarkdownPreviewToggle.control(for: .preview)
        runner.expect(toSource.title, equals: "Show Source", "showing the preview, the button goes to the source")
        runner.expect(toSource.accessibilityLabel, equals: "Show Markdown source", "spoken the same way")
        runner.expect(toSource.help.contains("⇧⌘V"), "and the key is in the tooltip")
        let toPreview = MarkdownPreviewToggle.control(for: .source)
        runner.expect(toPreview.title, equals: "Preview", "showing the source, the button goes to the preview")
        runner.expect(toPreview.accessibilityLabel, equals: "Preview rendered Markdown", "spoken the same way")
        runner.expect(toPreview.systemImage != toSource.systemImage, "the icon changes with the action")
    }
}

runner.suite("editor area: tabs") {
    let tabs = ["/p/a.swift", "/p/b.md", "/p/c.go"]
    runner.test("closing the selected tab selects the one that took its place, else the one before") {
        runner.expect(EditorTabs.selectionAfterClosing("/p/b.md", in: tabs, selected: "/p/b.md"), equals: "/p/c.go", "the next tab")
        runner.expect(EditorTabs.selectionAfterClosing("/p/c.go", in: tabs, selected: "/p/c.go"), equals: "/p/b.md", "the last one falls back to the previous")
        runner.expect(EditorTabs.selectionAfterClosing("/p/a.swift", in: ["/p/a.swift"], selected: "/p/a.swift"), equals: nil, "the only tab leaves none")
    }
    runner.test("closing a tab that is not selected keeps the selection") {
        runner.expect(EditorTabs.selectionAfterClosing("/p/a.swift", in: tabs, selected: "/p/c.go"), equals: "/p/c.go", "selection stays")
        runner.expect(EditorTabs.selectionAfterClosing("/p/zzz", in: tabs, selected: "/p/c.go"), equals: "/p/c.go", "an unknown path changes nothing")
    }
}

runner.suite("editor area: tab width, truncation and equal names") {
    let slug = "0659-a-delegated-session-reads-the-farm-years-uploaded-documents-through-a-document-namedinterface-that-applies-the-callers-own-read-gate-the-ledger-and-receipt-proofs-stay-with-the-administrator-b87.md"
    let root = "/w/proj"
    let long = "\(root)/docs/adr/\(slug)"
    let short = "\(root)/docs/adr/14ebe4.md"
    let ellipsis = "\u{2026}"

    runner.test("a name that fits is left alone") {
        runner.expect(EditorTabTitle.shorten("main.swift", maxChars: 12), equals: "main.swift", "fits")
        runner.expect(EditorTabTitle.shorten("main.swift", maxChars: 10), equals: "main.swift", "fits exactly")
    }
    runner.test("a long name is cut in the middle: the start and the extension survive") {
        let s = EditorTabTitle.shorten(slug, maxChars: 19)
        runner.expect(s.count, equals: 19, "exactly the budget")
        runner.expect(s.hasPrefix("0659-a-deleg"), "the distinguishing start is kept: \(s)")
        runner.expect(s.hasSuffix("87.md"), "the extension and the last two characters are kept: \(s)")
        runner.expect(s.filter { String($0) == ellipsis }.count, equals: 1, "one ellipsis")
        runner.expect(!s.hasPrefix(ellipsis), "never cut from the front")
    }
    runner.test("a name without an extension and a hidden file are cut the same way") {
        let a = EditorTabTitle.shorten("Dockerfile.production-build-image", maxChars: 14)
        runner.expect(a.count, equals: 14, "budget kept: \(a)")
        runner.expect(a.hasPrefix("Dockerf") || a.hasPrefix("Dockerfi"), "start kept: \(a)")
        runner.expect(a.hasSuffix("image"), "an extension-less name keeps its last characters: \(a)")
        let b = EditorTabTitle.shorten(".gitignore-template-extra", maxChars: 12)
        runner.expect(b.count, equals: 12, "a dotfile keeps the budget: \(b)")
        runner.expect(b.hasPrefix(".gitig"), "and its start: \(b)")
        let c = EditorTabTitle.shorten("foo.test.integration.ts", maxChars: 14)
        runner.expect(c.hasSuffix(".ts"), "the last extension is kept: \(c)")
    }
    runner.test("a very small budget still shows the start and says it was cut") {
        let s = EditorTabTitle.shorten(slug, maxChars: 5)
        runner.expect(s.count, equals: 5, "budget kept")
        runner.expect(s.contains(ellipsis), "marked as cut: \(s)")
        runner.expect(s.hasPrefix("0659"), "start kept: \(s)")
        runner.expect(EditorTabTitle.shorten(slug, maxChars: 0), equals: ellipsis, "nothing to spend")
    }
    runner.test("a name is never longer than its budget, whatever the budget") {
        for n in 1...60 {
            let s = EditorTabTitle.shorten(slug, maxChars: n)
            runner.expect(s.count <= n, "budget \(n) got \(s.count)")
        }
    }

    runner.test("equal base names are told apart by their nearest folder, deeper only when needed") {
        let q = EditorTabQualifiers.qualifiers(for: ["/w/proj/a/index.ts", "/w/proj/b/index.ts", "/w/proj/c/other.ts"], root: root)
        runner.expect(q["/w/proj/a/index.ts"], equals: "a", "parent folder")
        runner.expect(q["/w/proj/b/index.ts"], equals: "b", "parent folder")
        runner.expect(q["/w/proj/c/other.ts"] == nil, "a unique name needs no qualifier")
        let deep = EditorTabQualifiers.qualifiers(for: ["/w/proj/x/api/index.ts", "/w/proj/y/api/index.ts"], root: root)
        runner.expect(deep["/w/proj/x/api/index.ts"], equals: "x/api", "the same parent name goes one level up")
        runner.expect(deep["/w/proj/y/api/index.ts"], equals: "y/api", "both sides")
        let top = EditorTabQualifiers.qualifiers(for: ["/w/proj/index.ts", "/w/proj/src/index.ts"], root: root)
        runner.expect(top["/w/proj/index.ts"], equals: "/", "a file at the project root says so")
        runner.expect(top["/w/proj/src/index.ts"], equals: "src", "the other by its folder")
        let outside = EditorTabQualifiers.qualifiers(for: ["/etc/hosts", "/w/proj/hosts"], root: root)
        runner.expect(outside["/etc/hosts"], equals: "etc", "outside the project, the folder it is in")
    }

    runner.test("the label keeps the name and spends what is left on the folder, or shows it short") {
        let roomy = EditorTabTitle.fit(name: "index.ts", qualifier: "api", budget: 19)
        runner.expect(roomy, equals: EditorTabTitle.Fit(name: "index.ts", qualifier: "api"), "room for both")
        let tight = EditorTabTitle.fit(name: "index.ts", qualifier: "api/v2/handlers", budget: 16)
        runner.expect(tight.name, equals: "index.ts", "the name is whole")
        runner.expect((tight.qualifier ?? "").count <= 7, "the folder takes what is left: \(tight.qualifier ?? "nil")")
        let none = EditorTabTitle.fit(name: "a-longer-file-name.ts", qualifier: "api", budget: 11)
        runner.expect(none.qualifier != nil && (none.name.count + 1 + (none.qualifier ?? "").count) <= 11, "both fit the budget: \(none)")
        let noQ = EditorTabTitle.fit(name: slug, qualifier: nil, budget: 19)
        runner.expect(noQ.name.count, equals: 19, "no folder: the name gets everything")
        runner.expect(noQ.qualifier == nil, "and no folder is invented")
    }

    runner.test("one long name never takes the bar: its tab stops at the maximum") {
        let plan = EditorTabPlan.make(paths: [long, short], root: root, dirty: [], available: 1250)
        runner.expect(plan.tabs.count, equals: 2, "two tabs")
        runner.expect(plan.tabs[0].width <= EditorTabWidths.maxWidth, "the long tab is at most the maximum: \(plan.tabs[0].width)")
        runner.expect(plan.tabs[0].width, equals: EditorTabWidths.maxWidth, "and uses all of it")
        runner.expect(plan.tabs[1].width >= EditorTabWidths.minWidth, "the short tab is not squeezed below the minimum")
        runner.expect(plan.tabs[1].shownName, equals: "14ebe4.md", "its name is whole, not cut from the front")
        runner.expect(plan.tabs[0].shownName.hasPrefix("0659-a-deleg") && plan.tabs[0].shownName.hasSuffix(".md"), "the long name keeps start and extension")
        runner.expect(!plan.overflows, "two tabs fit in 1250")
    }
    runner.test("the tooltip and the spoken label carry the whole name and the project path") {
        let plan = EditorTabPlan.make(paths: [long], root: root, dirty: [], available: 900)
        runner.expect(plan.tabs[0].help, equals: "docs/adr/\(slug)", "tooltip: the path from the project root")
        runner.expect(plan.tabs[0].accessibilityLabel.contains(slug), "spoken: the whole name")
        runner.expect(plan.tabs[0].accessibilityLabel.contains("docs/adr"), "and where it is")
        runner.expect(plan.tabs[0].fileName, equals: slug, "the file name stays whole in the plan")
    }

    runner.test("tabs that fit keep their natural width; short names are not stretched to the maximum") {
        let w = EditorTabWidths.distribute(ideals: [150, 160, 170], available: 1000)
        runner.expect(w.widths, equals: [150, 160, 170], "unchanged")
        runner.expect(!w.overflows, "fits")
        let tiny = EditorTabWidths.distribute(ideals: [10, 400], available: 1000)
        runner.expect(tiny.widths, equals: [EditorTabWidths.minWidth, EditorTabWidths.maxWidth], "clamped to the minimum and the maximum")
    }
    runner.test("when they do not fit, the widest give way first and the short ones keep what they have") {
        let lo = EditorTabWidths.minWidth, hi = EditorTabWidths.maxWidth, gap = EditorTabWidths.spacing
        let avail = 2 * hi + lo + 2 * gap - 40
        let w = EditorTabWidths.distribute(ideals: [hi, hi, lo], available: avail)
        runner.expect(w.widths[2], equals: lo, "the short one is untouched")
        runner.expect(w.widths[0], equals: w.widths[1], "the two long ones share the loss evenly")
        runner.expect(w.widths[0] < hi && w.widths[0] >= lo, "and both shrank: \(w.widths[0])")
        let used = w.widths.reduce(0, +) + 2 * gap
        runner.expect(used <= avail && used > avail - 3, "the bar is filled, not under-used: \(used) of \(avail)")
        runner.expect(!w.overflows, "no scrolling yet")
    }
    runner.test("only below the minimum does the bar overflow") {
        let lo = EditorTabWidths.minWidth, gap = EditorTabWidths.spacing
        let ideals = [CGFloat](repeating: EditorTabWidths.maxWidth, count: 8)
        let exact = EditorTabWidths.distribute(ideals: ideals, available: 8 * lo + 7 * gap)
        runner.expect(!exact.overflows, "eight tabs at exactly the minimum fit")
        runner.expect(exact.widths.allSatisfy { $0 == lo }, "all at the minimum")
        let over = EditorTabWidths.distribute(ideals: ideals, available: 8 * lo + 7 * gap - 1)
        runner.expect(over.overflows, "one point short: scroll")
        runner.expect(over.widths.allSatisfy { $0 == lo }, "never below the minimum")
        runner.expect(EditorTabWidths.distribute(ideals: [], available: 500).widths.isEmpty, "no tabs, no widths")
        runner.expect(!EditorTabWidths.distribute(ideals: [], available: 500).overflows, "and nothing overflows")
    }
    runner.test("widths always honour the bounds, the total and the order (400 random bars)") {
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func next() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 33) / Double(1 << 31)
        }
        var bad = 0
        for _ in 0..<400 {
            let n = 1 + Int(next() * 12)
            let ideals = (0..<n).map { _ in CGFloat(40 + next() * 400) }
            let avail = CGFloat(200 + next() * 1400)
            let r = EditorTabWidths.distribute(ideals: ideals, available: avail)
            let total = r.widths.reduce(0, +) + CGFloat(n - 1) * EditorTabWidths.spacing
            let bounded = r.widths.allSatisfy { $0 >= EditorTabWidths.minWidth && $0 <= EditorTabWidths.maxWidth }
            let fitsOrOverflows = r.overflows ? total > avail : total <= avail + 0.001
            var ordered = true
            for i in 0..<n { for j in 0..<n where ideals[i] > ideals[j] && r.widths[i] + 0.001 < r.widths[j] { ordered = false } }
            if !(bounded && fitsOrOverflows && ordered && r.widths.count == n) { bad += 1 }
        }
        runner.expect(bad, equals: 0, "every random bar obeyed the rules")
    }

    runner.test("six tabs of mixed length in a narrow bar all stay readable; a dirty tab keeps room for its dot") {
        let paths = ["\(root)/a.go", "\(root)/docs/adr/\(slug)", "\(root)/src/Main.swift", "\(root)/README.md",
                     "\(root)/internal/service/handler_test.go", "\(root)/docs/0616-ledger-retention.md"]
        let narrow = EditorTabPlan.make(paths: paths, root: root, dirty: [paths[2]], available: 980 - 330)
        runner.expect(narrow.tabs.count, equals: 6, "six tabs")
        runner.expect(narrow.tabs.allSatisfy { $0.width >= EditorTabWidths.minWidth && $0.width <= EditorTabWidths.maxWidth }, "all within the bounds")
        runner.expect(narrow.tabs[0].shownName, equals: "a.go", "the short name is whole")
        runner.expect(narrow.tabs[3].shownName, equals: "README.md", "so is README.md")
        let wide = EditorTabPlan.make(paths: paths, root: root, dirty: [], available: 1500 - 330)
        runner.expect(wide.tabs.map { $0.width }.reduce(0, +) <= 1500 - 330, "never wider than the bar")
        let dirty = EditorTabPlan.make(paths: [paths[4]], root: root, dirty: [paths[4]], available: 600)
        let clean = EditorTabPlan.make(paths: [paths[4]], root: root, dirty: [], available: 600)
        runner.expect(dirty.tabs[0].width >= clean.tabs[0].width, "a dirty tab asks for at least the width of a clean one (the dot has its own room)")
    }
    runner.test("two files with one base name are told apart in the tab") {
        let plan = EditorTabPlan.make(paths: ["\(root)/web/index.ts", "\(root)/api/index.ts", "\(root)/README.md"], root: root, dirty: [], available: 1000)
        runner.expect(plan.tabs[0].shownQualifier, equals: "web", "folder on the first")
        runner.expect(plan.tabs[1].shownQualifier, equals: "api", "folder on the second")
        runner.expect(plan.tabs[2].shownQualifier == nil, "none on the unique one")
        runner.expect(plan.tabs[0].help, equals: "web/index.ts", "and the tooltip says where")
    }

    runner.test("the header path: the folder is shortened from the front, the file name keeps its start and extension") {
        let fits = EditorHeaderPath.fit(relativePath: "docs/adr/0001-x.md", budget: 80)
        runner.expect(fits, equals: EditorHeaderPath.Fit(folder: "docs/adr/", name: "0001-x.md"), "whole, split at the last slash")
        let narrow = EditorHeaderPath.fit(relativePath: "docs/adr/\(slug)", budget: 60)
        runner.expect(narrow.folder.count + narrow.name.count <= 60, "within the budget: \(narrow)")
        runner.expect(narrow.name.hasPrefix("0659-a-delegated"), "the name keeps its start: \(narrow.name)")
        runner.expect(narrow.name.hasSuffix(".md"), "and its extension: \(narrow.name)")
        runner.expect(narrow.folder.hasSuffix("adr/"), "the folder keeps the part nearest the file: \(narrow.folder)")
        let deep = EditorHeaderPath.fit(relativePath: "a/very/deep/tree/of/folders/inside/main.swift", budget: 30)
        runner.expect(deep.folder.hasPrefix("\(ellipsis)/"), "dropped leading folders are marked: \(deep.folder)")
        runner.expect(deep.folder.hasSuffix("inside/") && deep.name == "main.swift", "nearest folder and whole name: \(deep)")
        runner.expect(deep.folder.count + deep.name.count <= 30, "within the budget")
        let bare = EditorHeaderPath.fit(relativePath: "Makefile", budget: 30)
        runner.expect(bare, equals: EditorHeaderPath.Fit(folder: "", name: "Makefile"), "a file at the root has no folder")
    }
}

// MARK: - sidecar launch: heap ceiling and a log that survives a restart (2026-12-03 OOM)
runner.suite("sidecar launch") {
    runner.test("node gets the 8 GB old-space ceiling before server.js") {
        let args = SidecarLaunch.nodeArguments(serverPath: "/x/server.js")
        runner.expect(args, equals: ["--max-old-space-size=8192", "/x/server.js"], "argv")
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("marvin-sidecar-log-\(UUID().uuidString)")
    let log = dir.appendingPathComponent("sidecar.log")
    runner.test("a restart keeps the previous process's log (no truncation)") {
        SidecarLaunch.prepareLog(at: log)
        runner.expect(FileManager.default.fileExists(atPath: log.path), "created when missing")
        try? "FATAL ERROR: Reached heap limit\n".write(to: log, atomically: true, encoding: .utf8)
        SidecarLaunch.prepareLog(at: log)
        let kept = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        runner.expect(kept.contains("Reached heap limit"), "crash record survives the next start")
    }
    runner.test("past the size limit it rotates to .1 and starts a fresh file") {
        SidecarLaunch.prepareLog(at: log, rotateAtBytes: 8)
        let rotated = (try? String(contentsOf: log.appendingPathExtension("1"), encoding: .utf8)) ?? ""
        runner.expect(rotated.contains("Reached heap limit"), "old content moved to sidecar.log.1")
        let size = ((try? FileManager.default.attributesOfItem(atPath: log.path))?[.size] as? NSNumber)?.intValue ?? -1
        runner.expect(size, equals: 0, "fresh log is empty")
    }
    try? FileManager.default.removeItem(at: dir)
}

runner.suite("editor area: the chrome must not be laid out under the title bar") {
    // The two files, as they ship.
    let fileViewer = (try? String(contentsOfFile: editorMacosDir + "/MARVIN/FileViewerView.swift", encoding: .utf8)) ?? ""
    let contentView = (try? String(contentsOfFile: editorMacosDir + "/MARVIN/ContentView.swift", encoding: .utf8)) ?? ""

    runner.test("the shipped editor builds the tab bar, the header, the Markdown preview and the toggle") {
        runner.expect(!fileViewer.isEmpty && !contentView.isEmpty, "both files were read")
        let hits = EditorSourceGuard.violations(fileViewer: fileViewer, contentView: contentView)
        runner.expect(hits.isEmpty, "the editor lost: \(hits.joined(separator: "; "))")
    }

    runner.test("the guard fails on each shape that lost the editor chrome") {
        let fv = EditorGuardFixtures.fileViewer
        let cv = EditorGuardFixtures.contentView
        func dropLines(_ text: String, containing needle: String) -> String {
            text.components(separatedBy: "\n").filter { !$0.contains(needle) }.joined(separator: "\n")
        }
        func swapped(_ text: String) -> String {
            text.components(separatedBy: "\n").map { line -> String in
                let t = line.trimmingCharacters(in: .whitespaces)
                if t == "tabBar" { return line.replacingOccurrences(of: "tabBar", with: "header") }
                if t == "header" { return line.replacingOccurrences(of: "header", with: "tabBar") }
                return line
            }.joined(separator: "\n")
        }
        let ok = EditorSourceGuard.violations(fileViewer: fv, contentView: cv)
        runner.expect(ok.isEmpty, "the fixtures are a passing editor: \(ok)")

        let noTabBar = fv.components(separatedBy: "\n").filter { $0.trimmingCharacters(in: .whitespaces) != "tabBar" }.joined(separator: "\n")
        runner.expect(noTabBar != fv && !EditorSourceGuard.violations(fileViewer: noTabBar, contentView: cv).isEmpty,
                      "a body without the tab bar")
        let noPreview = fv.replacingOccurrences(of: "MarkdownFilePreview(", with: "Text(")
        runner.expect(!EditorSourceGuard.violations(fileViewer: noPreview, contentView: cv).isEmpty,
                      "a content branch without the Markdown preview")
        let noToggle = fv.replacingOccurrences(of: "MarkdownPreviewToggle.control(", with: "other(")
        runner.expect(!EditorSourceGuard.violations(fileViewer: noToggle, contentView: cv).isEmpty,
                      "a header whose toggle is not built from the rule")
        let wrongOrder = swapped(fv)
        runner.expect(wrongOrder != fv && !EditorSourceGuard.violations(fileViewer: wrongOrder, contentView: cv).isEmpty,
                      "the header above the tab bar")
        let bareClip = cv.replacingOccurrences(of: ".opacity(fills ? 0 : 1)", with: ".clipped()")
        runner.expect(bareClip != cv && !EditorSourceGuard.violations(fileViewer: fv, contentView: bareClip).isEmpty,
                      "the W-11 shape: a clip on the editor column")
        let shapeClip = cv.replacingOccurrences(of: ".opacity(fills ? 0 : 1)", with: ".clipShape(Rectangle())")
        runner.expect(!EditorSourceGuard.violations(fileViewer: fv, contentView: shapeClip).isEmpty,
                      "a clipShape does the same damage as clipped")
        let maskIt = cv.replacingOccurrences(of: ".opacity(fills ? 0 : 1)", with: ".mask(Rectangle())")
        runner.expect(!EditorSourceGuard.violations(fileViewer: fv, contentView: maskIt).isEmpty,
                      "and so does a mask")
        let noWorkArea = cv.replacingOccurrences(of: "var workArea: some View", with: "var somethingElse: some View")
        runner.expect(!EditorSourceGuard.violations(fileViewer: fv, contentView: noWorkArea).isEmpty,
                      "a renamed workArea is noticed, not silently unchecked")
        let noViewer = cv.replacingOccurrences(of: "FileViewerView()", with: "EmptyView()")
        runner.expect(!EditorSourceGuard.violations(fileViewer: fv, contentView: noViewer).isEmpty,
                      "an editor area that never builds the file viewer")
    }
}

private enum EditorGuardFixtures {
    static let fileViewer = """
    @MainActor struct FileViewerView: View {
        var body: some View {
            VStack(spacing: 0) {
                tabBar
                    .zIndex(1)
                MarvinDivider()
                header
                    .zIndex(1)
                MarvinDivider()
                content
            }
        }
        private var tabBar: some View {
            ScrollView(.horizontal) { ForEach(bridge.openFiles, id: \\.self) { path in tabButton(path: path) } }
        }
        private var header: some View {
            let control = MarkdownPreviewToggle.control(for: mode)
            Button { togglePreview(path) } label: { Label(control.title, systemImage: control.systemImage) }
                .keyboardShortcut("v", modifiers: [.command, .shift])
        }
        @ViewBuilder private var content: some View {
            if isPreviewing {
                MarkdownFilePreview(text: buffer.content, workDir: bridge.projectWorkDir)
            } else {
                FileViewerNSView(path: path)
            }
        }
    }
    """

    static let contentView = """
    private var editorArea: some View {
        ZStack {
            FileViewerView().transition(.opacity)
        }
    }
    private var workArea: some View {
        HStack(spacing: 0) {
            webIsland
                .frame(minWidth: Self.editorMinWidth)
                .opacity(fills ? 0 : 1)
            chatDivider
        }
    }
    private var chatDivider: some View { MarvinDivider() }
    """
}

if runner.failures.isEmpty {
    print("MARVINTests · \(runner.passedAssertions) assertions passed across all suites")
    exit(0)
} else {
    for failure in runner.failures {
        print("FAIL [\(failure.suite)] \(failure.test) — \(failure.label): \(failure.detail)")
    }
    print("\nMARVINTests · \(runner.passedAssertions) assertions passed, \(runner.failures.count) failed")
    exit(1)
}
