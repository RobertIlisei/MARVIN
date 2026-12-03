# MARVIN

**M**oderately **A**dvanced **R**obotic **V**irtual **I**ntelligence **N**etwork.

A pair-programming AI assistant. You drive vision and business decisions. MARVIN
drives architecture, infrastructure, code, tests, docs, and security.

You say *"let's build the login page"* — MARVIN dives in: reads the codebase,
proposes the schema + wiring + tests, executes with explicit confirms, commits.

> "Here I am, brain the size of a planet, and they ask me to build a login page."
> — MARVIN, probably

<p align="center">
  <img src="./docs/assets/marvin-session.gif" alt="A MARVIN session: a question about the ship-review gate is answered with two knowledge-graph queries before any file read, then a file-and-line cited answer, in 19 seconds" width="800">
</p>

<p align="center"><sub>A real session on MARVIN's own repo, unedited: two graph queries before the first file read, an answer with file and line citations, 19 seconds.</sub></p>

---

## 📄 The white paper

> **[One assistant, enforced discipline — a design for AI pair-programming that survives real projects](./docs/whitepaper/WHITEPAPER.md)**
>
> Why AI coding assistance decays on real projects, and the four bets MARVIN
> makes against the current grain:
>
> 1. **One assistant with enforced phases** — not an agent team; subagents are structurally unable to write
> 2. **The knowledge graph before the file read** — structural answers at ~1/27th the token cost (measured on this repo), with `file:line` citations
> 3. **Deterministic contracts at the tool gate** — enforced, not politely requested in the prompt
> 4. **Local-first, no backend** — inference straight to Anthropic; credentials never leave your machine
>
> With measured results (first-message context: 566K → ~13.4K tokens), five
> architecture diagrams, and anonymized transcripts from real production
> sessions. The exhaustive companion — every subsystem down to the code — is
> the [Technical Reference](./docs/whitepaper/TECHNICAL-REFERENCE.md).
> Both are also available as PDFs:
> [white paper](./docs/whitepaper/WHITEPAPER.pdf) ·
> [technical reference](./docs/whitepaper/TECHNICAL-REFERENCE.pdf).

---

## Architecture overview

MARVIN has two components that work together:

| Component | Location | Role |
|---|---|---|
| **macOS app** | `macos/` | Native SwiftUI app — IDE shell, chat, file tree, source control, terminal, diff viewer |
| **Sidecar** | `sidecar/` | Next.js 16 server on `:3030` — Claude Agent SDK runner, tool policy, git API, file API, session storage |

The Swift app talks to the sidecar over `localhost:3030`. In a brew install the sidecar is bundled inside `MARVIN.app/Contents/Resources/` (alongside a pinned Node 22 runtime) and spawned by the SwiftUI process on launch; quitting MARVIN cleans it up. See [ADR-0023](./docs/decisions/0023-brew-distributable-bundled-sidecar.md).

---

## Install

> **Releases.** Homebrew installs the latest tagged release (currently
> **v1.1.5**). `main` and `development` are fast-forwarded together at each
> release; `development` is where in-progress changes land between them. To
> build from source on either branch, `git checkout <branch>` then
> `bin/marvin install-macos-app`.

### Recommended — Homebrew (no toolchain required)

```bash
brew tap RobertIlisei/marvin
brew install --cask marvin-ai
```

That's it. MARVIN.app appears in `~/Applications`, the bundled sidecar starts with the app, quitting MARVIN cleans it up. No Swift, Node, pnpm, Xcode, or Apple Developer account required on your machine.

> **First launch — one-time Gatekeeper step (macOS 26+).** MARVIN is ad-hoc signed (no paid Apple Developer Programme membership). On first double-click macOS shows "Apple could not verify…": click **Done**, then open **System Settings → Privacy & Security**, scroll to the **Security** section, find "MARVIN.app was blocked from use…", and click **Open Anyway**. This whitelist persists for the life of the install — you only do it once. ([ADR-0027](./docs/decisions/0027-macos-26-gatekeeper-user-applications.md) has the technical detail.)

**You'll need an API key** to use it: an Anthropic API key from the [Claude Console](https://platform.claude.com/), or an [OpenRouter](https://openrouter.ai) key. Paste it in MARVIN → Settings → Authentication; usage is billed to that key. A Claude.ai subscription login is **not** a supported credential for MARVIN — Anthropic's [authentication policy](https://code.claude.com/docs/en/legal-and-compliance) reserves OAuth sign-in for Claude Code and its own apps and requires API keys for products built on the Agent SDK.

**Updates:** `brew upgrade --cask marvin-ai`. **Uninstall:** `brew uninstall --cask marvin-ai` (add `--zap` to also wipe `~/.marvin`).

> Note: the cask token is `marvin-ai`, not `marvin` — the plain token is taken by the unrelated "Amazing Marvin" productivity app in the official homebrew-cask repo.

### From source (developer install)

If you've cloned the repo and want to build locally:

```bash
bin/marvin install-macos-app   # build → ~/Applications/MARVIN.app
bin/marvin uninstall-macos-app # remove app (both ~/Applications and legacy /Applications)
```

Default install mode is **bundled** (per ADR-0023) — same shape as the brew artefact. Pass `--launchd` for the legacy mode that runs the sidecar from the source repo via a user-agent plist.

Requires `xcodegen` + Xcode, **or** just the Swift Command Line Tools (`xcode-select --install`). If `xcodegen` is missing, `swift build` is used automatically as a fallback — no Developer account needed in either path.

### Building from a branch

`main` and `development` track together at each release; `development` carries any work in progress between releases ([ADR-0028](./docs/decisions/0028-multi-graph-architecture.md) multi-graph landed this way). Build either from source:

```bash
git clone https://github.com/RobertIlisei/MARVIN.git ~/marvin
cd ~/marvin
git checkout development   # or: main
bin/marvin install-macos-app
```

**Back to the signed release artefact** at any time:

```bash
brew install --cask marvin-ai
```

`graphify-out/knowledge/` is gitignored and harmless to leave behind when switching branches.

---

## Prerequisites

### macOS app (`macos/`)

| Requirement | How to get it |
|---|---|
| macOS 14+ | System update |
| Xcode ≥ 15 **or** Swift CLT | `xcode-select --install` |
| xcodegen *(optional, preferred)* | `brew install xcodegen` |

### Sidecar (`sidecar/`)

| Requirement | How to get it |
|---|---|
| Node.js **≥ 22** | [nodejs.org](https://nodejs.org) or `brew install node@22` |
| pnpm | `npm install -g pnpm` |
| Claude Code CLI | `npm install -g @anthropic-ai/claude-code` |
| API key | Anthropic Console key as `ANTHROPIC_API_KEY`, or paste an Anthropic / OpenRouter key in Settings → Authentication |

**Optional:**

- `npx playwright install chromium` — needed for browser automation (MARVIN shells out to `npx playwright` when a turn needs a browser)
- `pip install graphifyy` — needed for the knowledge graph (`/graphify`, graph-aware chat)

---

## Development setup

### Run the sidecar

```bash
pnpm install                    # once — installs deps across all packages
bash scripts/setup.sh           # once — prompts for optional deps (Playwright, graphify)
bash scripts/install-skills.sh  # once — installs skills to ~/.claude/skills/ (clones upstream on demand)

bin/marvin start                # production mode (builds if stale, then starts)
bin/marvin stop
bin/marvin restart
bin/marvin status               # auth + model + data dir
bin/marvin logs                 # tail .marvin/dev.log
bin/marvin doctor               # preflight checks only, no start
bin/marvin help
```

For raw Next.js (no pid tracking, skips preflight):

```bash
pnpm build && pnpm start
```

### Build the macOS app

```bash
cd macos
xcodegen generate               # regenerate MARVIN.xcodeproj from project.yml
open MARVIN.xcodeproj           # then build + run in Xcode
```

Or with swift build (Command Line Tools only, no Xcode IDE):

```bash
cd macos
swift build -c release
# The install script assembles the .app bundle from the SPM output automatically.
bin/marvin install-macos-app    # build + install + launchd
```

### Dev loop (sidecar + app together)

```bash
# Terminal 1 — sidecar in the foreground
bin/marvin start

# Terminal 2 — open the built app
open ~/Applications/MARVIN.app
# or for a faster edit-rebuild-run loop while working on the Swift side:
cd macos && xcodebuild -scheme MARVIN -configuration Debug build && open build/...
```

---

## What makes MARVIN different

- **Single assistant, not an agent team.** Published research on sequential
  coding tasks shows multi-agent autonomy degrades quality up to ~70 % and
  amplifies error rates 17× in flat-topology setups. MARVIN is one assistant
  moving through an 8-phase workflow in one conversation, with the user as
  continuous overwatch. An optional per-project **supervisor** (ADR-0127)
  can answer what your tabs' plans already decide. It writes nothing, starts
  in shadow, and brings every merge, push, discard, wider posture or new tab
  to your inbox as the raw act for you to approve; it never approves anything
  for you.
- **Plan-first, execute-second, verify-third.** Sketch the approach, ship,
  then verify. In-flight + shipped work tracked in [`docs/roadmap.md`](./docs/roadmap.md).
- **Per-project isolation.** MARVIN holds zero cross-session knowledge about
  other projects. Memory, ADRs, and knowledge graph live inside each user
  project, not in MARVIN's own data dir — and the running IDE only ever reads
  or builds the *active project's* graph, never its own source.
- **Built on a knowledge graph it maintains for you.** Queries
  [graphify](https://github.com/safishamsi/graphify) first on
  architecture/impact questions (**27.5× cheaper** than reading raw files —
  measured with `graphify benchmark`, 2026-08-15), and
  builds/refreshes the active project's code + knowledge graphs itself
  (AST-only, free) so they're always current (ADR-0041).
- **Memory is durable facts, not a log.** `.marvin/memory.md` is a curated,
  one-line-per-fact index written only through the `remember` tool — invariants
  and gotchas the next session can't re-derive from ADRs, git, or the changelog
  (ADR-0042).
- **It learns from its own sessions — and proposes, never rewrites.** Once a
  night a read-only pass over a project's transcripts finds the failures that
  repeat across sessions (and the same act done right, so each carries a
  rate), proposes a rule at three sessions, and — if you approve — enforces
  it at the tool gate and measures whether it held. No model reads a
  transcript; nothing changes without your click (ADR-0105). The measurement
  behind it is also why code review and security audit are now enforced at
  `git commit` instead of requested in the prompt (ADR-0104).
- **A small, stable context, and your instruction files read the way you
  wrote them.** One system prompt per session, recorded once; a ~4K-token base
  prompt with its procedures as on-demand `marvin:*` skills; indexes loaded as
  their newest slice plus the tool that fetches the rest; and real isolation
  from your Claude Code plugins and auto memory. A fresh tab on a real project
  went from 142,596 tokens on its first request to 72,284 (ADR-0118).
  `CLAUDE.md` and/or `AGENTS.md` load with `@imports` expanded, and a
  subdirectory's files reach the model when the work does (ADR-0119).
- **Cost you can read honestly.** Each turn records its own increase, not the
  session's running total (which overstated spend about 3.8× before 1.0), and
  every figure is labelled by what it is: a plan's API-equivalent is not a bill,
  an API key is billed, an OpenRouter figure is an estimate.
- **A break your own change caused is part of the change.** Before a
  reviewable commit, `graph_change_impact` lists the consumers the call graph
  cannot see — a spec enum, a route called by URL string, a config file a
  script mounts — and the ship-review gate holds the commit until they are
  dealt with, not parked (ADR-0121).

---

## A tour

**The whole loop, in 50 seconds.** A request goes to the knowledge graph before any file, becomes a plan you approve, passes every tool call through the gate (reads allow, edits confirm, destructive commands are refused), is verified against its Definition of Done, reviewed as a diff, and every night the Practice pass turns repeat failures into rules that feed back into the same gate.

<p align="center"><img src="./docs/assets/session-animated.gif" alt="Animated diagram of a MARVIN session: request, graph, plan and approval, the tool gate with allow, confirm and deny, execute and verify, review, and the nightly Practice loop feeding a rule back into the gate" width="900"></p>

Everything below is a real, unedited session on MARVIN's own repository.

**The IDE.** File tree, editor, the project's knowledge graph, and the chat. The question on the right was answered with two graph queries before the first file read, and cited to file and line.

<p align="center"><img src="./docs/assets/marvin-ide.png" alt="MARVIN: file tree, editor with design-hooks.ts open, knowledge-graph brain, and a chat answer citing file and line" width="900"></p>

**Plan mode.** Say what you want; get a plan card, a live checklist, and Open plan / Revise / Approve & execute. Nothing runs until you approve, and the plan is saved to `.marvin/plans/` and re-injected every turn so it survives a chat switch or a context compaction.

<p align="center"><img src="./docs/assets/plan-mode.gif" alt="Plan mode: a request becomes a five-step plan card and a checklist strip with approve and revise buttons; the plan file opens in the editor" width="600"></p>

**Agent mode, and the change review.** grep → Read → Edit → verification → the Scope-met handoff → a "1 file changed" strip. Review opens a side-by-side diff with accept/reject per hunk or per file; reject restores *your* uncommitted state, not git HEAD.

<p align="center"><img src="./docs/assets/agent-mode-edit.gif" alt="Agent mode: tool calls, a one-line edit, verification, the Scope-met chip and the 1 file changed strip" width="600"></p>
<p align="center"><img src="./docs/assets/change-review.png" alt="Review Changes window: original and modified side by side, with Reject and Accept per hunk, per file, and for all" width="900"></p>

**Decisions are buttons.** When the model hits a real fork it asks with native options; your choice returns to the model as the tool result.

<p align="center"><img src="./docs/assets/decision-dialog.gif" alt="MARVIN needs your decision: a dialog with two options and Other, then the answer flowing back into the chat" width="800"></p>

**Practice.** What MARVIN keeps getting right and wrong across this project's sessions, and the rules you accepted about it. The four built-in gates are rows you can re-tier or switch off. See the [Practice guide](./docs/guides/practice.md).

<p align="center"><img src="./docs/assets/practice-loop-animated.gif" alt="Animated ring: sessions, nightly read-only pass, findings with a rate, proposed at three sessions and approved, enforced at the gate, measured and confirmed" width="900"></p>

<p align="center">
  <img src="./docs/assets/practice-working.png" alt="Practice pane, Working tab: seven successes with their rates" width="420">
  <img src="./docs/assets/practice-rules.png" alt="Practice pane, Rules tab: the four built-in deny gates as editable rows" width="420">
</p>

---

## Features

**macOS app**
- 🍎 Native SwiftUI IDE shell — 3-pane layout (file tree · chat · brain/graph)
- 📁 File tree with icons, click-to-open, context menu (create / rename / delete / move)
- 🗒️ Syntax-highlighted file viewer (Swift, TS, JS, Go, Rust, JSON, YAML, Markdown, images)
- 🔎 Find in file — ⌘F / ⌘G / ⇧⌘G / ⌘E in the editor, plus a header button
- 🌿 Source control — stage/unstage, commit, push, pull, fetch, diff viewer, branch line
- 🔍 Project-wide search — ripgrep-backed, include glob filter, replace all
- 🔣 Symbol search and file history
- 🏗️ Build task panel — run build tasks, see diagnostics inline
- 🧩 Problems panel — diagnostics from a bounded, ignore-aware sweep of the whole tree (tsc · eslint flat + legacy · biome · ruff · go vet · cargo · swift build · maven), project-local wrappers preferred, fast checks automatic and minute-scale builds on demand. Grouped by file, severity chips that filter, rows jump to `file:line:col`, and three distinct empty states — never-run, no-toolchain-found, genuinely-clean
- 🔌 Language server client — diagnostics from the **buffer**, not from disk, so the list describes the file as it is now rather than as it was last saved (ADR-0099). Full-text sync, a three-strike crash budget, and a missing server surfaced *as a diagnostic* rather than as silence
- ⌨️ Command registry — the menu bar, the **⇧⌘P command palette** and the ⌘/ shortcut sheet are three renderings of one array, so a binding cannot drift between them. Save All · Revert · New Text File · Auto Save · Word Wrap · Toggle Line/Block Comment · Move/Copy/Duplicate Line · Expand/Shrink Selection · Go to Bracket · Go to Line · Next/Previous Problem · Next/Previous Change · Back/Forward · Run Active File
- 🧭 Outline · Timeline · Tasks — the sidebar sections VS Code has, built language-agnostically: the outline reads the **knowledge graph** rather than tree-sitter (which covers 12 languages and would silently do nothing in the rest), and Tasks is a generic runner rather than the reference's Java-only Maven panel
- 🛑 Stop Session & All Work (⇧⌘.) — Stop cancels the turn; this cancels the turn **plus** the background jobs and scheduled wakeups it leaves behind, which otherwise outlive it and can start a new turn on their own. Confirmation names the scope by count, and the whole thing is scoped to one session
- ⌨️ Embedded terminal (PTY-backed)
- 🕐 Session history — click any past session in the header to restore it
- 🎛️ One vocabulary across the seven left panes — Files · Search · Source Control · Sessions · Skills · Plugins · Practice share one control set: a chip that presses and hovers, one section header with its count, real empty states that say what a pane is for, and an outcome strip that distinguishes a success from a warning from a failure and keeps the failure on screen (ADR-0114)
- 🔭 Supervisor — an optional per-project session that watches your tabs and answers what is already decided; its workspace (opened from its rail item) holds the conversation, its Brain, its log, per-tab delegation and settings, and *Needs you* in the Sessions pane stays the one inbox (raw act first) — anything it may not do on its own comes back as the inbox card itself, settled by your click, and it can follow a tab it opened for you and report back. Off by default, then shadow, then autonomy per category by your switch; no text is ever consent (ADR-0127 · ADR-0128 · [guide](./docs/guides/supervisor.md#talking-to-the-supervisor))
- 🗂️ Several sessions at once — every new tab works on its **own branch** in its own worktree (or as a shared tab on your checkout); the tab strip is the only switcher, History keeps closed sessions, and the Sessions pane (groups fold; Finished is quiet; the badge counts what needs a person; waiting tabs show their wait) shows what needs you, what is working, and what is **ready to integrate** — Merge, Merge all, Sync, Prepare MR — answering a hidden tab's confirm inline. Nothing survives a closed tab unless it holds a commit, and the backlog is one live store every tab claims from (ADR-0107 · 0111 · 0112 · 0113 · [guide](./docs/guides/worktrees.md))
- 🧠 MARVIN brain — live animated state indicator (idle / thinking / tool / writing / error)
- 📎 Image paste in chat (⌘V, screenshots, dragged images)
- 🌓 Light / dark theme — respects system preference
- ✅ Agent change review — VS Code / Cursor-style: a live "N files changed" strip while MARVIN edits opens its own resizable window with a side-by-side (original │ modified) diff, line numbers, and a Split/Inline toggle. Per-hunk / per-file accept-reject against pre-agent baselines (rejecting restores *your* uncommitted state, not git HEAD); committing a change clears it from the review the way it leaves VS Code's Source Control list (ADR-0034)
- 🎚️ Per-role reasoning effort — independent Low→Max effort pickers for the executor and the advisor (ADR-0033)
- 🧭 Ask · Agent · Plan modes — read-only Ask (enforced at the gate), full-autonomy Agent, and plan-first Plan that drafts a plan + live to-do checklist and waits for your approval before executing (ADR-0036). Cursor-style controls live in the input box; chat tabs open/close and persist per project
- 🗂️ Two-tier to-do / plan — a neutral **Task list** for bare `TodoWrite` runs vs a purple **Plan — <title>** that persists, ticks off in place, and saves to `.marvin/plans/<slug>.md` opened in the editor ("Open plan"); a completed plan collapses instead of re-prompting to approve (ADR-0036 two-tier addendum). The executor tags each `TodoWrite` item `[N]` (plan step) / `[N.M]` (sub-task) so tasks link to the right step by a stable key, sub-tasks roll up to complete their parent (a step is done only when all of its are), and the **active plan + live status is re-injected into the model's context every turn** — so MARVIN never loses the plan across a chat switch or context compaction (ADR-0049 · ADR-0050 · ADR-0051)
- ❓ Clickable decisions — when the model hits a real fork it calls **AskUserQuestion** and you pick from native option buttons (single/multi-select + "Other"); your choice returns to the model as the tool result, in every mode (ADR-0040)
- 🧩 Per-project skill enablement — the fingerprint picks the installed skills relevant to *this* project and tells MARVIN to ignore the rest; per-skill toggles in the Skills pane (ADR-0037)
- ⬇️ Fetch skills from Git — "Add from GitHub" pulls a skill from any repo, a `…/tree/…` sub-path, or a plugin marketplace (ADR-0039); clone-and-copy only, never executes the repo
- 🛰️ Event-based background jobs — `run_background_job` runs a build/test/deploy past the turn and fires a real follow-up turn when it exits (no more orphaned "I'll be notified" promises); shell `&`/`nohup` denied at the gate (ADR-0038). The completion turn now renders in an **idle** session without a switch/relaunch — a per-project announce channel re-attaches the app to any server-initiated turn (ADR-0043), with a "background job running" chip so in-flight is distinct from done
- 📋 Project backlog — a durable parking lot for the "noticed in flight, not in scope" follow-ups that used to evaporate with the chat: `backlog_add` parks them (consent-gated at the scope-met handoff), they resurface in next session's context, and a macOS panel + tray chip lets you browse / Done / Dismiss / **Promote to plan**. A parking lot the user revisits — never a queue agents pull from (ADR-0044)
- 🧹 Backlog review (`/groom` · **Review** button · View ▸ Backlog ⌘⇧B) — a backlog that only grows stops being read, so MARVIN reviews it: near-duplicates the exact-title dedup can't see, auto-captures nobody ever triaged, items untouched for weeks, references to files that no longer exist, HIGH items left sitting. **Read-only by construction** — it reports, you decide; the report carries that instruction *with the data*, not just in the prompt. Findings render as badges on the rows they concern (ADR-0063)
- 🏷️ Backlog classification — `kind` (bug · feature · investigate · test · docs · chore) alongside severity, plus **`blocked`/`blockedOn` as its own axis** — a blocked bug and a blocked feature are both blocked, and an item waiting on an accountant shouldn't look pickable. Both change what the groomer nags about: a bug ages at a lower bar, while `investigate` and `blocked` items are never called stale. No backfill — existing items stay `unspecified` rather than take a guessed label (ADR-0064)
- 🌙 Practice pane — Findings · Working · Rules · Runs: what MARVIN keeps getting wrong (and right) across this project's sessions, scored, with approve / dismiss / **fixed in MARVIN** per finding, run-now, backtest and a nightly schedule. The four built-in gates are rows you can re-tier or switch off; score weights fit from real outcomes on a click; a read-only model can draft a rule's wording from aggregates. A project with fewer than three sessions shows a calibration counter and offers rules **proven in your other projects** to adopt (ADR-0105 · [guide](./docs/guides/practice.md))

**Web sidecar**
- 🔒 Structural confirm gate — every Edit/Write/Bash pre-flight, auto-mode audit log
- 🚢 Ship-review gate — `pr-review` / `security-audit` enforced at `git commit` from the diff the commit seals: boundary paths (auth · creds · CI · sudoers · `.env` · shell scripts · migrations) need both, >3 files or >50 lines needs `pr-review`, docs-only and lockfiles pass; two denies per skill per turn, then allow and log (ADR-0104)
- 📏 Practice rules — rules you accepted enforce at `prompt` / `nudge` / `deny` from a data table in the design hooks, a deny only where a machine-checkable discharge exists; two recurring sessions at half the old rate after acceptance is `regressed`, five sessions below that `confirmed`, and every built-in gate carries the same two-denies-then-log brake (ADR-0105)
- ⏰ Self-scheduled wakeups — MARVIN's "I'll check back in 10 minutes" is real: the `schedule_wakeup` tool arms a bounded server-side timer that starts an actual follow-up turn (ADR-0031); background-and-forget Bash is gate-denied so a build can't finish unreported (ADR-0032)
- ☕ Turns survive the Mac — a live turn holds one reference-counted `caffeinate -i -w <sidecar>` so idle sleep no longer stalls it every fifteen minutes; a search with no path that would read the SDK's stdin forever is refused; a background job's result is never dropped (ADR-0120), and a job killed from outside reports "stopped, not finished" instead of silence
- 💸 Cost tracker — daily/weekly/lifetime spend per project, recorded **per turn** (a resumed session's running total used to be counted as one turn, overstating spend about 3.8× before 1.0) with model, advisor model and auth mode per turn, input split into new / cache read / cache write, and a label per billing source: a Claude plan is "API-equivalent, not a bill", an API key is billed, OpenRouter is an estimate beside its own key-level usage. The plan name and its usage windows come from the SDK's `accountInfo()`; a window that has expired is not shown, so an Ultra account shows its weekly bar only
- 🔀 Monaco diff viewer — see exactly what MARVIN is about to do before allowing
- 🧰 Model picker — executor + advisor slots, live model list from Anthropic
- 🌐 Browser automation — by default MARVIN drives real browsers against `localhost` / LAN URLs by shelling out to `npx playwright` (one-shot captures + full `playwright test`). Opt-in, **off by default**: a gated Playwright **MCP** server (ADR-0045) for first-class, stateful `browser_*` tools (navigate → snapshot → click → assert) — observation auto-runs, interaction/navigation confirm, and `browser_run_code_unsafe` is denied
- 🔄 Resume across reloads — closing the window doesn't kill a running turn
- 📊 Graph-aware chat — in-process MCP exposes `graph_summary`, `graph_search`, `graph_neighbors`, `graph_path`; MARVIN builds + refreshes the active project's code and knowledge graphs itself (AST-only, free) so they stay current (ADR-0041). `graph_path` takes a `relations` filter and prints each hop's file, so the path from an entry symbol to the persistence it reaches is a **tracer-bullet touchpoint list** for the first milestone
- 🎯 Vertical-slice milestones — Phase 5 requires milestone 1 of any cross-layer change to be the thinnest path proving one flow through every layer it touches, verified end to end; layer-by-layer plans are refused unless the work is single-layer. The practice loop measures the shape as `plan.horizontal` / `plan.vertical`, and the **layers are discovered from your project's own graph** — its directories and file names — never a vocabulary MARVIN ships
- 🧠 Durable-facts memory — a `marvin-memory` MCP (`remember` / `recall`) is the enforced write path for `.marvin/memory.md`: one fact per file + a one-line index, with caps + content-class guards so it can't bloat into a redundant log; `/memory-compact` distills an existing one (ADR-0042)

---

## Repo layout

```
macos/                         # SwiftUI macOS app (Xcode / SPM)
  MARVIN/                      # Swift sources
  project.yml                  # xcodegen manifest
  Package.swift                # SPM manifest (swift build fallback)
sidecar/                       # Next.js 16 sidecar, port 3030
  src/
    app/api/                   # REST endpoints (chat, git, files, sessions, health)
  packages/
    runtime/                   # Agent SDK runner, auth, session, cost, models, confirm gate
    tools/                     # Tool policy — auto / confirm / deny
    project-context/           # Spec + ADR + memory + graph-header injection
    graphify-bridge/           # Knowledge-graph read + in-process MCP server
    git-watch/                 # Per-workDir commit stream watcher
    ui/                        # shadcn primitives
bin/
  marvin                     # Lifecycle CLI (start/stop/status/logs/doctor/install/uninstall)
scripts/
  install.sh                 # Remote one-liner installer (curl | bash)
  uninstall.sh               # Remote one-liner uninstaller
  setup.sh                   # Interactive optional-dep prompts
  install-skills.sh          # Install skills to ~/.claude/skills/ (clones upstream on demand)
docs/
  decisions/                 # ADRs
  roadmap.md                 # In-flight + shipped features
  history/CHANGELOG.md       # Chronological record
```

---

## Stack

**macOS app**
- Swift 5.10 · SwiftUI · Observation framework
- STTextView (code editor) · SwiftTreeSitter (syntax highlighting)
- URLSession (loopback HTTP to sidecar)

**Web sidecar**
- Next.js 16 · TypeScript · Tailwind 4 · shadcn/ui
- `@anthropic-ai/claude-agent-sdk` 0.3 — with `TodoWrite` opted back in and in-process MCP servers `alwaysLoad` ([ADR-0073](./docs/decisions/0073-agent-sdk-0-3-upgrade.md))
- pnpm workspaces · Turbo
- In-process MCP server: `marvin-graph` (browser automation is via `npx playwright` shell-out, not an MCP)

---

## Status

**v1.1.5 (v1.1.4 was tagged but never released)** — v1.1.4's release gate failed on a real Linux bug in the backlog watcher, so the sidecar fixes below ship as v1.1.5 with that bug fixed: Linux reuses a freed inode number at once, so a `.marvin/backlog` removed and recreated (a branch checkout) kept a dead watch and the live count stopped following it. The watcher now identifies the directory by inode and birth time and re-arms when inotify reports the directory's own removal.

**v1.1.4 — the sidecar stays up under a large project.** A real project with thousands of tabs-worth of history took the sidecar down on memory. Graph refreshes run under one machine-wide cap with a free-memory guard, and a huge `graph.json` is never `JSON.parse`d in the sidecar heap (a bounded in-process read, larger graphs go through the graphify CLI). The sidecar heap ceiling is 8 GB, the memory line carries heap and RSS peaks sampled every 15 s, the crash log survives restarts, and the event loop reports its lag. The session list and the cost file are cached (async, keyed on mtime and size) so a poll no longer re-reads them. The open-item backlog cap is 700. Also in this line since v1.1.3: the project backlog derives *done* from a `Fixes-Backlog:` trailer reachable from the base branch and pages closed items ([ADR-0044](./docs/decisions/0044-project-backlog.md) amendment), a per-project strict mode for the skills gates and a wakeup-turn close check ([ADR-0138](./docs/decisions/0138-skills-a-brief-names-are-recorded-and-checked-at-the-close.md) addenda), the supervisor's pull from the ready backlog is decided ([ADR-0139](./docs/decisions/0139-supervisor-pull-from-ready-backlog.md)), editor tabs keep a width range, a saved `mergedInto` no longer survives a reconcile, and the Superpowers skill ports are refreshed to v7.0.2.

**v1.1.3 — supervising fourteen tabs from inside the app.** A two-round UX review of MARVIN with fourteen tabs open drove 58 commits. The fleet view now tells the truth: the sidecar sends an honest wait clock and a restart mark, so a tab that waits on its own job reads as waiting (clock in the tab strip, amber from 15 minutes), the status bar says how many tabs are working, waiting or need you, the Sessions rail icon carries a badge for what needs a person, a finished tab keeps its own group until you have looked at it, and **Go > Next Tab That Needs Me** (⌥⌘]) walks the queue. Tab notifications are named, a confirm names its tab and branch, the chat has one collapsible status strip and takes the empty middle of the window. Panes follow one written standard ([`docs/design/pane-standard.md`](./docs/design/pane-standard.md)) with a kit and guard tests; Skills, Plugins, Practice, Sessions, the Project Backlog window (search, groups, status filter) and Plans are on it, and Source Control works in two scopes (this tab's tree, the project) with a change tree and a confirmation that names every destructive target. The skills a brief names are recorded and checked at the scope-met close ([ADR-0138](./docs/decisions/0138-skills-a-brief-names-are-recorded-and-checked-at-the-close.md)). The idle brain stays at 30 fps and the chat state dot no longer slides over its neighbours.

**v1.1.2 — a tab's commit is judged on the tab's own work, and graphify 0.9.118.** The review gate read the project's main folder instead of the tab's checkout, so a one-file docs commit was refused for 50 files a merge had staged elsewhere; it now reads the session's own checkout, and reviews are kept per checkout. MARVIN works with graphify 0.9.118 (an update after 20 changed files takes 51 s where it took 244 s, and 14 s when nothing changed) and limits the map builder to half the cores, at most six.

**v1.1.1 — the gates hold where the model had learned to wait them out.** A night of supervising a real project found four things: a merge refused because MARVIN's own `git status` held the checkout's lock; a review gate that 134 commits had simply waited out; a Practice pane that called every fix older than 45 days "regressed"; and claimed backlog items left `doing` after the work was done. Git reads no longer take the lock, the ship-review gate does not lift by repetition on a security-boundary path ([ADR-0135](./docs/decisions/0135-the-ship-review-gate-does-not-lift-on-a-boundary-path.md)), a fix keeps the rate it was measured against and Practice is opt-in ([ADR-0136](./docs/decisions/0136-practice-is-opt-in-and-a-fix-keeps-its-baseline.md)), and the backlog is checked when a tab closes its scope ([ADR-0137](./docs/decisions/0137-the-backlog-is-checked-when-a-tab-closes-its-scope.md)).

**v1.1.0 — a tab says what it is waiting on, a notice reaches every tab, and the supervisor can drain an approved queue and merge behind your gate.** Built from two days of supervising about 45 branches on a real project from outside MARVIN ([field notes](./docs/reviews/2026-11-11-supervising-marvin-field-notes.md)); five ADRs, six milestones ([plan](./docs/plans/supervision-improvements.md)). *Sessions* ([ADR-0130](./docs/decisions/0130-a-session-says-what-it-is-waiting-on.md)): `idle` no longer means three things. A row reads `waiting` (on its own background job or wakeup, with what and since when) or `done` (closed scope-met); a turn that ends on a question in prose, and a job refused by the chain cap, each raise an attention item instead of stopping silently. *Notices* ([ADR-0131](./docs/decisions/0131-a-project-notice-reaches-running-tabs.md)): a short, expiring project notice rides every turn's reminder, so "the test machine is back" is one write and not a message and a turn per tab; a tab cannot write one, and the block never vouches for its author. *Go-ahead* ([ADR-0132](./docs/decisions/0132-the-supervisor-may-say-go-ahead-inside-the-seeded-spine.md)): a new practice rule, `builtin:go-ahead`, catches a tab that asks "shall I go ahead?" on a plan its own brief already fixed. It ships at `nudge` (logged, nothing blocked); promote it in the Practice pane. *Queue* ([ADR-0133](./docs/decisions/0133-an-approved-queue-the-user-approves-a-list-once.md)): you approve a list of briefs once and the runtime opens them as slots free, under a cap only you can raise, an ordering, a guard command you approved, and a check against the project's own plan headings. *Standing merge* ([ADR-0134](./docs/decisions/0134-a-standing-merge-authorisation-behind-the-gate.md)): an expiring authorisation to merge finished tab branches into one named local branch behind a gate command you name. The merge and the gate run in a scratch worktree and the target is only fast-forwarded; a conflict is never resolved, nothing is pushed or tagged. Both are off until you approve a card in the Supervisor workspace. *Also*: Agent SDK 0.3.301 (needed for `claude-fable-5-2`), with every SDK built-in tool now classified by the gate instead of allowed by name; and a tab's worktree graph is seeded as an APFS clone, so nine tabs no longer hold nine copies of a 1.5 GB cache. Not yet exercised on a real project: the queue and the standing merge have their tests and no field run.

**v1.0.0 — MARVIN's first 1.0: you can talk to the supervisor, accounting you can trust, and a left column that stays under the title bar.** *Cost and plan* (`d586299`): before 1.0 the cost panel overstated spend about 3.8×, because the SDK's `total_cost_usd` is a running total for a resumed session and MARVIN recorded it as per-turn (one real session: $93 recorded against a true $32). Each turn now records its own increase; pre-fix entries are reported apart as `legacy` and never added in. Model, advisor model and auth mode are recorded per turn with a per-model breakdown; input is split into new, cache read and cache write; labels follow the billing source (plan = API-equivalent, API key = billed, OpenRouter = estimate plus its own key-level billing); the plan name comes from `accountInfo()`; and plan windows expire, so a verified Ultra account — whose 5-hour window Anthropic is removing in stages from 2026-10-30 — shows only the weekly bar, with no plan rules in code. *Interface*: Search, Files and Practice no longer push the left column under the title bar (measured: 1013 / 668 / 746 pt minimum heights at ~0 pt wide; latent since v0.1.112), and the Sessions feed reads as connected when the stream attaches instead of showing a false "Reconnecting". *Talk to the supervisor* ([ADR-0128](./docs/decisions/0128-the-user-talks-to-the-supervisor.md), milestone 7, [guide](./docs/guides/supervisor.md#talking-to-the-supervisor)): a Supervisor workspace per project, opened from its rail item. Your words there may ground a request but are never consent: anything the supervisor may not do on its own comes back as a card that *is* the *Needs you* item, settled once by your click on the raw act, never by text. It can follow a tab it opened for you (at most five at once), report back at the tab's scope-met handoff, and raise the merge card when the tab is ready. The conversation takes pasted images, files and `@` mentions and renders Markdown (ADR-0129), and the supervisor has one workspace, opened from its own rail item: the conversation in the centre, its Brain and a Tabs · Log · Settings inspector on the right, where you choose its model, effort and personality (Ultron, MARVIN or Neutral — voice only). *Also in 1.0*: a tab waiting on its own background job says so instead of offering *Continue*; closing a tab with *merge* could report success without merging when a concurrent reconcile had overwritten the tab's worktree record; the reconcile now re-reads before it writes, and close recovers the record from the tab's meta or refuses (`fcf389d`). The gate reads `git` / `gh` / `glab` as the binary does, so `git -C . push` or `glab -R o/r ci run` no longer hide the verb (`35e6e16`), and the subagent invariant decides before any user-facing confirm (`47f5ee9`). Tool badges are tinted by kind again, on teal / blue / indigo / purple only, so green, orange and red keep meaning outcome. The Ultron personality is now *VisionQuest*'s: patient, conversational, cold on the turn, with its rules unchanged. *What 1.0 means*: Robert chose to name this release 1.0 rather than 0.1.120. It is the culmination of the v0.1.x line, not a new feature set — stable are the single-assistant loop and its enforced gates, the graph-first rail, the plan spine, per-tab worktrees, the Practice loop, and the in-app Supervisor of v0.1.119 (ADR-0127, off by default); the supervisor conversation (ADR-0128) ships in it. macOS / Apple Silicon only, ad-hoc signed.

**v0.1.119 — a supervisor you switch on category by category, an interface audited and repaired, and a data-loss fix.** *Supervisor* ([ADR-0127](./docs/decisions/0127-a-supervisor-session-oversees-the-tabs.md), milestones 1–6, [guide](./docs/guides/supervisor.md)): one per project, off by default, then shadow (it proposes, you read), then autonomy per category by your switch. You set each tab's delegation (`off` / `observe` / `answer-questions` / `answer-confirms`); the runtime wakes it from the session feed; it has no write tools and acts only through policy-checked `marvin-supervise` verbs. The Sessions pane gained its surface: an escalation inbox that shows the raw act first and names the act on the consent button, a log, pause and kill; supervisor-authored messages are marked in the transcript; an answer given elsewhere closes the sheet; and a posture set through the API is shown in the app. Every act lands in an append-only ledger the session auditor reviews. Golden Rule 1 was amended to say what it now permits and what stays human-only (merge, push, merge requests, metered CI, discarding work, boundary paths, a wider posture, plan approval, scope). *Impeccable across the native UI*: `PRODUCT.md` and `DESIGN.md` ("The Quiet Instrument") now state who the interface is for and what it looks like; an audit of the macOS app from source (9/20, 104 findings) and a critique (25/40, 27 findings) were worked through — every P1 fixed, every P2 fixed or deferred with a reason, the tail triaged in `.impeccable/tail-triage.md`. The VoiceOver layer went from 5 `accessibilityLabel`s to a named, stateful one across the chat, Source Control, the tool cards and the activity rail; controls that were hover- or tap-only have keyboard paths; Reduce Motion is honoured in the Brain and the animations; git-status colours reach 4.5:1 in light mode; copy lost its jargon; the confirm sheet and Review Changes share one diff renderer; and **Allow is ⌘⏎** with Deny one step. An offscreen surface-snapshot harness renders the app's states without a window. *Worktrees*: a tab's branch was deleted while two commits on it were reachable from nothing else, because the app asked a second time about a tab the server had already closed and sent `discard`; the delete now archives unreachable commits under `refs/marvin/archive/` first and refuses if it cannot, a tab is never named after a sibling's commits, and a tree the server already closed closes without asking. The app icon sits on Apple's 824 px grid with its 100 px margin. The app also compiles against the macOS 14.4 SDK (explicit `@MainActor` on views, a `LegacySDKShims` stand-in compiled only under `-DMARVIN_LEGACY_SDK`), which is behaviour-neutral on the macOS 15 SDK CI uses.

**v0.1.118 — a model for every helper role, and Claude's server-side advisor.** Every model MARVIN runs besides the executor and the advisor — scout, graph-extractor, Claude Code's background model, commit messages, practice drafts, session auditor, skill discovery — used to pin a tier in code, which on OpenRouter addressed models that were not there. Each is now a picker in the Models dialog's Helpers section, resolved against the active provider's live list; a pick that goes stale when you switch provider falls back to the default instead of breaking a turn (ADR-0126). Claude's server-side advisor can run alongside the advisor subagent — off by default, and disabled outright when off so a Claude Code `/advisor` setting never leaks into a MARVIN turn (ADR-0125).

**v0.1.117 — a large file opens, tabs get their own tree or none, and shell reads go through the graph.** Opening a big file froze the app for 16 s: syntax highlighting made one editor transaction per span, and each re-synced layout; now it is one transaction for the whole file. A tab whose worktree cannot be made — a full disk, a failed checkout — is refused with the reason instead of quietly editing the shared checkout ([ADR-0122](./docs/decisions/0122-a-tab-gets-its-worktree-or-is-refused.md)); creation is atomic, a 10 GB free-space floor comes first, and `sparseExclude` leaves big directories out of a tab's checkout. Parallel tabs no longer pick the same ADR or migration number, kill each other's processes by name, or show "needs your decision" when they are done ([ADR-0123](./docs/decisions/0123-parallel-tabs-share-a-machine-and-a-numbering.md)). `cat`, `sed -n`, `head` and `grep` in the shell now count as source reads for graphify-first, a `graph-pointer` gate refuses whole-file and repo-wide reads once the graph has answered, every worktree tab queries a graph of its own tree, the Sessions pane shows each tab's graph-to-reads ratio, and the sidecar seeds the plan spine from a brief's checklist and keeps it honest ([ADR-0124](./docs/decisions/0124-shell-reads-worktree-graphs-and-a-seeded-plan-spine.md)). Agent SDK 0.3.286 shows the CLI's warnings and plugin load failures in the chat; graphify 0.9.73, and a background graph rebuild never rewrites your skills.

**v0.1.116 — three faults found from one crash report.** Pressing *Show full log* and then *Show 200 earlier lines* crashed the app: the first sets the render window to `Int.max`, the second added 200 to it. Widening now saturates, a page asked for during a live turn loads when the turn ends instead of being thrown away, and a failed fetch says so. The crash then exposed the second fault: the orphaned sidecar's stdout pipe was dead, every log write raised `EPIPE`, and Next logged each one to the same pipe — ~98 % CPU and no answers, so the relaunched app would have adopted a dead server; write errors on stdout/stderr are now absorbed. And after that relaunch, the status bar's `ctx` and `graph N · reads M` were gone: a rebuilt tab counted only its last 200 lines (3 of 14 graph calls, under the chip's threshold) and `ctx` came only from live events. The sidecar now counts the whole transcript and the replay restores `ctx`.

**v0.1.115 — a context that fits, sessions that don't stall, and a sidecar that never waits on git.** The roll-up of two weeks on a real multi-tab project. *Context* ([ADR-0118](./docs/decisions/0118-one-prompt-per-session-and-settings-isolation.md)): a fresh tab sent 142,596 tokens on its first request and died on "Autocompact is thrashing"; measured every turn now, it sends 72,284 — one recorded system prompt per session (from turn 2 the model had been losing the project context entirely), settings isolation that is real (`settingSources: ["user"]`, the user's Claude Code plugins and auto memory off), indexes as a recent slice (Golden Rule 5 amended), three MCP servers deferred, and a base prompt cut from 29.4K to ~4.4K tokens with its procedures as `marvin:*` skills. *Instruction files* ([ADR-0119](./docs/decisions/0119-instruction-files-claude-md-agents-md-imports-nested.md)): `CLAUDE.md` and/or `AGENTS.md`, `@imports` expanded inside the project, near-copies skipped and reported, nested files surfaced when work reaches them. *Stalls* ([ADR-0120](./docs/decisions/0120-stalls-are-the-machine-asleep-and-a-turn-held-by-a-hung-search.md)): 51 of 51 fifteen-minute gaps were the Mac asleep — a live turn now holds `caffeinate`; a pathless `rg` reading stdin forever is refused; job completions go to an on-disk ledger boot reconciles. *Own-change consequences* ([ADR-0121](./docs/decisions/0121-own-change-consequences-are-not-parked.md)): `graph_change_impact` reports cross-layer references the call graph misses, and the ship-review gate holds the commit on them. *Trust by provenance* ([ADR-0117](./docs/decisions/0117-mcp-trust-by-provenance.md)): a MARVIN-named MCP tool from a non-`sdk` source confirms. *Performance*: every worktree git read left the request thread (one generator-based derivation, a sync and an async runner; the session watch serves git facts stale-while-revalidate — a CPU profile had put 4.9 s of every 25 s there), squash-merged and orphaned tab trees are finally reclaimed (2.7 GB on one project), and MARVIN's own `.marvin` bookkeeping merges with git's union driver instead of blocking a tab merge. *Graphs*: `graph_affected` reads `graph.json`'s directed `calls` edges (it had been answering from a cache frozen on 2026-08-13); one resolver finds the newest graphify, `~/.local/bin` included; knowledge graphs build under graphify's own Python, niced, and the installed app finally ships the builder. *Agent SDK 0.3.280*, forced: CLI 2.1.278 was rejected for the session's model, compaction included ([ADR-0073](./docs/decisions/0073-agent-sdk-0-3-upgrade.md) addendum). *macOS*: the transcript freeze was `RichText` answering zero-width size probes with a made-up 400 pt; a tab switch no longer sits on "(no messages yet)" (68 leaked chat models had filled URLSession's per-host pool — streams have their own now); the backlog renders lazily, changes a row's status in place instead of refetching 1.6 MB, and every slow pane shows a skeleton rather than an empty state; the left pane no longer latches collapsed from a stale launch width. *Backlog*: `backlog_update`, and an over-cap body or note is refused instead of silently cut.

**v0.1.114 — a layout loop the breaker cannot see gets a probe.** A ten-minute main-thread spin with no constraint pass and no MARVIN frame in the sample; `LayoutOscillationProbe` labels the transcript rows and the Sessions list with `onGeometryChange` so the next occurrence names its row ([ADR-0062](./docs/decisions/0062-update-constraints-loop-identified-mitigated.md) Addendum 8).

**v0.1.113 — tab branches stay local, and the plain chat is one click again.** Two tabs each opened their own merge request after the metered-CI confirm was allowed twice; MARVIN now **denies** pushing or requesting a tab branch in every mode, naming Merge all / Prepare MR ([ADR-0109](./docs/decisions/0109-batch-integration-and-metered-ci.md) second amendment). **Full auto** is a third posture that waives the three containment confirms and nothing else ([ADR-0115](./docs/decisions/0115-full-auto-is-the-third-posture.md)). The `+` and **New** controls are split buttons offering a shared-checkout chat or an isolated tab, with ⌥⌘N / ^⌘N in the File menu ([ADR-0107](./docs/decisions/0107-one-worktree-per-tab-and-a-multi-session-watch.md) Addendum 7). A dirty tree can switch branches again — the deny was tripping on MARVIN's own `.marvin/*` files — and the Source Control panel no longer sticks on "(not a git repository)" when the sidecar's event loop is busy ([ADR-0012](./docs/decisions/0012-source-control-mutation-channel.md) amended; `runGit` no longer calls a late timer a hang).

**v0.1.112 — the multi-session release: nothing strands, one place for each thing, the backlog is shared.** Three decisions from three days of running four tabs at once on a real project. *Nothing survives a tab unless it holds a commit* ([ADR-0111](./docs/decisions/0111-nothing-survives-a-tab-without-a-commit.md)): measured first — 17 session worktrees on one project, 16 for closed tabs, 12 already merged, 3 empty, 0 ever swept. Empty and merged trees now go silently on close and at boot; *Keep* commits work in progress; *Merge* names the branch it merges into; a `git merge-tree` dry run reports `clean` / `behind by 2` / `conflicts in a.ts` before anything moves; **Sync** asks the tab that owns a branch to merge yours in and resolve, because it knows what its changes were for; the Sessions pane gained **Ready to integrate** with Merge / Merge all / Prepare MR; branches take their name from their first commit and an integrated tab reopens on a fresh tree. *One place for each thing* ([ADR-0112](./docs/decisions/0112-one-place-for-each-thing.md)): the chrome was counted — four ways to switch a session, two New buttons, three names for the same choice, four stacked bars — and reduced. The tab strip is the only switcher (tabs compress to fit, ‹ › step, an overflow list, ordinals for twins); History holds closed sessions and ⇧⌘[ ⇧⌘]; the header reads project then `own branch · name`; a tool confirm is a card in the tray, answerable inline from the Sessions pane; posture is one pill; ↑↓⏎ walk the pane. *The backlog is the shared task list* ([ADR-0113](./docs/decisions/0113-the-backlog-is-the-shared-task-list.md)): two tabs fixed the same bug byte-for-byte because the store lives in the project root and each worktree carries a snapshot the second tab grepped. Items are **claimed** by the tab working them (`backlog_claim`; the holder appears in every listing, in the panel badge, in the Sessions row, and in the refusal a near-duplicate gets — *"already being worked in tab fix-the-thing"*); the worktree's copy is refused at the gate in every mode; resolving an item notifies the other live tabs whose branch touches its files. Also: the app crashed with four tabs open on ADR-0062's loop through AppKit's *layout-pass* counter, which the breaker had never hooked — it does now ([ADR-0062 addendum 7](./docs/decisions/0062-update-constraints-loop-identified-mitigated.md)), and left-pane notices lost the `.textSelection` that oscillated; the close dialog offered a tab's own branch as its merge target; and **Prepare MR** squashes the day's finished tab branches into one commit on an `mr/` branch, pushes it and opens one merge request ([ADR-0109](./docs/decisions/0109-batch-integration-and-metered-ci.md) amended). The first live run of all of it found three more: Merge refused a branch because two unrelated files were unsaved on main, so it now refuses only the files the merge would actually overwrite and names them; Prepare MR reported *"the request timed out"* while it was still running, so a run is a **job** the panel watches — *"Squashing 3 of 6 · marvin/tab/fix-flags · 1m 12s"*, *"Committing — running the project's commit hooks · 2m 03s"* — whose outcome survives a timeout, a project switch and a relaunch; and a run that stopped at a conflict pushed a commit titled *"integrate 6 branches"* holding one, so a generated message now counts what applied and a stopped run does not push at all. And the panes themselves got the affordance pass the user asked for after seeing them: *"nobody knows the Prepare MR, Merge All, Reclaim are buttons, they look like normal text"* — one chip vocabulary across Source Control and Sessions, with a press cue on pointer-down, hover, a real hierarchy per section, outcomes that carry their kind instead of one grey line, a conflicted merge that names the clashing files rather than the command, and the whole-pane focus ring moved onto the row it belongs to. A review of a week's real use then closed six more: a tab closed with *Merge* was dead forever, because the chat route refused a missing checkout before reaching the recut that close-with-merge always makes necessary; pressing **Stop** was recorded as a failure, so the tab sat under a red cross and replayed "aborted by user" on every switch back, and there is a third outcome now, `stopped`, deliberately not resumable; answering a confirm from the pane wrote its clear under an empty session key and never cleared the row; a slow snapshot put answered confirms back; **Reclaim** and **Merge** skipped the busy guard, so a closed tab running a Sync turn could lose its branch mid-turn; and boot recovery minted an *open* session record on every restart, eleven of which had piled up unreachable. Last, the branch chip's popover was rendering `Switch to ow…` and `Open in Ses…` — four controls of four kinds in one row with no width, rebuilt around a fixed width and one full-width action.

**And then all seven left panes** ([ADR-0114](./docs/decisions/0114-one-vocabulary-for-the-left-pane.md)). Measured before touching anything: **five** button styles, **five** section headers, **four** corner radii, **three** registers of empty state, and a typed-notice type exactly one pane used — Apple's *Familiarity* principle failing across the whole sidebar. A shared vocabulary now lives in two halves, decisions in `MARVINLogic` where they can be asserted and drawing in `MARVIN` where they cannot, admitted by one rule: three or more panes need it, and the signature carries no pane-specific parameter. Then all seven adopted it, one per commit. The pass turned up what a survey could not: **Search opened a result's file but not its line**, though the line sat two lines from the call; **Replace All** had no confirm, no preview and no undo while writing file by file; Skills and Plugins both shipped an enable control that was a plain glyph, one of which loads MCP servers; a refused plugin toggle did nothing at all; and dismissing a Practice finding was a one-way door, so **undo** was built. Then the user dragged the sidebar narrow and found three more: rows that wrapped character by character into columns of letters, a pane that pushed the activity rail off the window, and *Generate* set as accent text on an accent fill. Sidecar 1382 tests green; 894 Swift assertions.

**v0.1.111 — close-with-merge repaired.** Six finished tabs could not close with *Merge into my branch*: the `node_modules` symlink MARVIN places in each tab's worktree is not matched by a `node_modules/` ignore rule (the slash means directories only), so every worktree read as dirty, the close took the commit-first path, and the project's pre-commit hook outran a 30 s synchronous call. Symlinks are now excluded by name in the clone's `info/exclude`, and the work-in-progress commit runs asynchronously with the hooks honoured and their output in the message. A refused close stays on screen and names its tab.

**v0.1.110 — several sessions at once, and what that actually costs.** Autonomy mode, both models, both effort rungs, the voice and the permission gate are **per session** now: a tab switched to Plan no longer switches every other tab, and a tab restored after a relaunch comes back in the posture it was left in. Switching tabs got fast — a tab click fetched the whole transcript (122 MB on a real session), the server parsed all 36,356 lines to return 200, and the message reducer copied the entire list once per event, which is 6.3 s of array copying against 6 ms in place. Integration is batched: **Merge all** folds every finished branch into your branch locally, and opening a merge request now asks first, in auto mode too, because on a metered runner five tabs with five requests is ~240 compute-minutes against ~48. The tab strip gained an open-sessions menu and ⇧⌘[ / ⇧⌘]. The layout-loop breaker was armed 8 times, fired 0, and crashed 5 — it only recognised one of AppKit's two constraint-pass entries, and now recognises both. Documented what a worktree does *not* isolate, with an `env` map for making per-session runs independent.

**v0.1.109 — the practice loop gets a window and a reset.** Findings are counted over a window (45 days by default, a header stepper): a session older than that leaves every count, rate and verification clock at the end of the next run, without being re-read. *Reset findings…* clears a project's findings, watermarks and runs and keeps its rules; on the next run a fingerprint that already has a rule attaches to that rule instead of being proposed again.

**v0.1.108 — the terminal's shell owns its tty, and terminal tabs.** Ctrl-C in the terminal echoed `^C` and stopped nothing. Measured: the app's zsh had fds on a pty and **no controlling terminal** (`ps` tty `??`, foreground group 0), because the `posix_spawn` file-action open runs before `setsid` and attaches nothing; the Ctrl-C test had passed only because bash-as-`sh` re-attaches itself, and zsh does not. `PTYProcess` is now `forkpty` + `login_tty`, pinned with `zsh -f`. The terminal pane has tabs: "+" opens another shell, the numbered buttons switch without touching any shell, × hangs one up. 688 Swift assertions green.

**v0.1.107 — the practice loop stops measuring itself.** An audit of a real project's Practice pane found five of six `regressed` rows resting on **one** recurring session in seven, and the transcripts behind them showed three extractor misreadings (a background handoff read as a missing scope-met, a finished plan read as stale, a refused grep counted as a source read) and one gate artefact (two ship-review refusals then an allowed identical commit, scored as a retried command). Three of the four hand-written gates were one-shot — refuse once, then let everything through. Extractor v7 stops counting refused calls, sees the commit the ship gate waited out, skips wakeup turns, scopes `plan.stale` to an open plan, treats a skill invoked earlier in the session as followed, and rates each skill's bypasses against its own invocations; `regressed` is now a rate (two sessions at half the old rate), proposals need an evidence share on top of the score, every gate has ADR-0104's two-denies-then-log brake, and the backtest yields to the event loop instead of stalling the sidecar for 11 s. Also lands ADR-0106: a closed plan step no longer waits on sub-task rows the model stopped tracking. 1219 sidecar tests, 686 Swift assertions green.

**v0.1.106 — plan spine: DoD bullets are criteria, not steps, and `[x]` reads back.** A finished session's plan card read **0/13** on a plan with 8 numbered steps. Two stacked parser defects: the Definition of Done's column-0 `- [ ]` bullets were promoted to steps, so the spine held 13 steps, `[N]` tags never aligned, the rebase guard rightly distrusted every batch and 47 restatement sub-tasks piled up; and a checked step's id kept its `[x]` prefix, so every plan re-seeded from its file lost all progress. A criteria block (`Definition of Done` / `Scope of Done` / `Acceptance criteria`) is now excluded from step parsing and rendered verbatim, step ids are identical whether the text came from the chat or the file, `[x]` seeds `completed`, and an already-absorbed spine heals on the next reconcile. 7 new tests, 641 assertions green.

**v0.1.105 — vertical-slice milestones, and the layers come from the project.** A clip of Matt Pocock at AI Engineer Europe named a failure MARVIN's own plan rules permitted: horizontal plans — database first, API next, frontend last — where the agent codes each layer against nothing and integration surprises arrive last. Phase 5 now requires the tracer bullet: milestone 1 is the thinnest path proving one flow through every layer the change touches, and `graph_path` (now with a `relations` filter for a structural path, and a file on every hop) is its touchpoint list. The practice loop gained `plan.horizontal` / `plan.vertical` and a nudge on the `TodoWrite` that presents a layer-stacked plan. The constraint that shaped it — *"MARVIN should be project agnostic completely, like tech stack, usages, project"* — killed the first design, a data / api / ui lexicon of framework words. The layers are now **discovered**: a project's code files grouped by directory and split wherever a directory holds two substantial groups, each area's vocabulary its own directory names and file stems kept where distinctive, a milestone crossing layers only on directory-level evidence from two areas, process steps counting for nothing. Measured on 399 transcripts of a real project: **931 horizontal plans, 318 vertical, 201 sessions with a layer-stacked plan.** The same day's practice report was audited the way the first was: two of its four proposals were extractor defects (the graph-first extractor counted `cat docs/x.md`, the review extractor matched the pr-review skill's own echoed body) and are fixed at the source — the gate's own search classifier is now the extractor's, one definition; one was genuine; one, an advisor gate denying an edit six minutes after the consult it demanded had run, is unexplained and now instrumented. Also from 09-04: three extractor false regressions fixed (a scope-not-met handoff is a handoff; pre-orientation is written to the transcript; reading a skill you are editing is not a bypass), and a gate-denied command re-run verbatim now gets the retry nudge.

**v0.1.102–0.1.104 — the practice loop, the ship-review gate, and a night of measuring MARVIN against itself.** A session audit ([ADR-0104](./docs/decisions/0104-ship-review-gate.md)) found every mechanical rule held and every prompt-only one did not: `.gitlab-ci.yml`, a script that fetches secrets, a production sudoers grant and SMTP credentials shipped across **eight pushes with `pr-review` and `security-audit` invoked 0×** — the same ~0× the 2026-05-22 audit measured for soft-nudge language. The review skills are now enforced at `git commit` by a gate that reads the diff. Then the general form of that audit became a feature ([ADR-0105](./docs/decisions/0105-practice-loop.md)): a nightly, read-only pass over a project's transcripts runs deterministic extractors for repeat failures (unreviewed boundary commits, graph-first skipped, stalled turns, missing handoffs, skills read by hand instead of invoked, reviews whose findings went unacted, plans left behind, commands re-run verbatim) and their paired successes, scores them with weights fit from outcomes, proposes a rule at three sessions, enforces an approved one at `prompt` / `nudge` / `deny`, and measures whether it held. The first backtest on a real project — **397 sessions in 11 s** — produced six proposals; three were MARVIN's own and were fixed in the runtime the same night. v0.1.103 made the four hand-written gates rows the Practice pane controls; v0.1.104 adds the cold start (a calibration counter, and rules proven in your other projects offered for adoption), the [Practice guide](./docs/guides/practice.md), and three fixes from the first report: a bare project-local skill name rewritten to its plugin-namespaced form at the gate (29 "Unknown skill" failures, every success namespaced), an advisory nudge on an identical re-run of a failed command, and a once-per-turn block on a three-edit turn under a plan whose checklist never moved. Also: a transcript made unloadable by half an emoji (a UTF-16 slice through a surrogate pair — three fixes, nothing lost), and a chat at 100 % CPU because every row re-laid-out on every streamed event (`ChatMessageRow` was not `Equatable`).

**v0.1.87–0.1.98 — IDE parity, and four bugs that only measurement found.** Two halves. The first is parity with the reference IDE (Antigravity, a VS Code fork), audited item by item into a [parity matrix](./docs/reference/ide-parity.md): a **language-server client** ([ADR-0099](./docs/decisions/0099-lsp-client-for-live-diagnostics.md)) so diagnostics come from the buffer rather than from disk — verified against a real `sourcekit-lsp`, which reported a type error on an **unsaved** edit while the file on disk still said otherwise, the exact capability a CLI runner cannot have; a **command registry** making the menus, the ⇧⌘P palette and the ⌘/ sheet three renderings of one array (it immediately surfaced two double-bound keys); **source control** reaching the reference's feature set, including four routes that had shipped with *zero* callers — the branch name was a `Text`, so the feature was complete, tested, documented and unreachable; a **Problems panel** that searches the whole tree rather than the repo root, where "found nothing" had been rendering as "your code is clean"; and a tranche of self-contained editor commands. The second half is a lesson worth more than the features: **four bugs in a row were diagnosed wrongly from reading source, and settled immediately once something was measured.** A file tree drawing over the title bar took three wrong guesses about ScrollView ideal heights before a geometry probe said *container at y=52, tree at y=0* — not too tall, 52pt too high, exactly the title bar, because `VSplitView` does not inherit the safe area. An app frozen at 100 % CPU with two sessions open was a width latch with **no deadband**: collapsing changed the measured width, and one threshold in both directions let it cross back, each cycle re-forming the split view's panes. A Stop-All button was permanently disabled because it gated on a property nothing had set since the WebView was removed. And two sessions that looked "interconnected" had genuinely separate conversations — distinct SDK session ids per transcript — but collided on the **working tree**, which Golden Rule 1 forbids and nothing enforces. Also shipped: `CLAUDE.md` is finally injected into project context (it never had been), chat prose is selectable across lines, and `Stop Session & All Work` cancels the jobs and wakeups a turn leaves behind.

**v0.1.77–0.1.86 — a day of failures that looked like nothing happening.** Ten releases, one recurring shape. **[ADR-0097](./docs/decisions/0097-verify-against-what-runs.md) — verify against what runs.** The Claude-plan usage bars survived two previous fixes because the SDK never resolves `claude` from `PATH`: it spawns the native binary its own package links to, and the bundler picked that with `find | head -n1`, linking **0.2.113** beside a 0.3.251 SDK. Every turn ran a CLI 138 versions behind while the About panel confirmed the right one. The same pass found `Skill` had been called **29 times across every transcript ever recorded, failing every time, with zero successes** — the pane listed skills the loader had skipped, because `description:` is the load-bearing frontmatter key and the registered identity is always the directory. **[ADR-0098](./docs/decisions/0098-the-rail-must-outlive-the-tool-surface.md) — a rail keyed on vendor tool names is only as durable as those names.** That upgrade removed `Grep`/`Glob`; all four graphify-first guards keyed on them with no `Bash` branch, so searching moved where the rail is blind — **15 of 18 Bash calls search-shaped against 2 graph calls**. **And a run of silent failures:** a `ScrollView` under a frame with no `idealHeight` measured the whole transcript (eight 61-second hangs); the bottom panel mounted tabs only on an `activeTab` *change*, so opening it on the selected tab gave an empty pane with no shell; extended thinking rendered as `unhandled block: thinking`; `_ = try await URLSession.data(for:)` treated an HTTP 500 as success, so Discover ran two minutes and showed nothing; `which("tsc")` under a Finder-launched app's bare `PATH` returned `[]`, rendered as "No problems detected"; and the terminal broke on project switch — sessions keyed by `workDir`, SwiftUI keeping the representable's identity, `updateNSView` swapping the session but not the view. Skills work on OpenRouter (`tools: []`, and the proxy answers `count_tokens` with an estimate rather than a fabricated zero).

**v0.1.65 — the SDK catches up, and two things that only *looked* broken.** Agent SDK **0.2.113 → 0.3.245** ([ADR-0073](./docs/decisions/0073-agent-sdk-0-3-upgrade.md)) — MARVIN was behind the end of its own 0.2 line, on a version predating `TodoWrite`'s deprecation. Every 0.3 default that would change behaviour is pinned back with its reason: `TodoWrite` opted in over the Task tools so the plan spine keeps receiving snapshots; all five in-process MCP servers `alwaysLoad`, because 0.3 defers MCP tools behind `ToolSearch` and the graphify-first hooks would deadlock a turn with no `graph_*` tools. Verified live on Sonnet 5. **"I lost all my sessions"** ([ADR-0072](./docs/decisions/0072-session-list-must-not-parse-transcripts.md)) — nothing was lost: the session list `JSON.parse`d 2.6 GB per request (23 s), the client cancelled and restarted it on every layout rebuild, and hydration waited on it. Scan + cache: 36 ms; hydration no longer depends on the list. **"MARVIN is skipping plan steps"** ([ADR-0068](./docs/decisions/0068-plan-dedupe-provenance-and-negative-claims.md) add. 4) — a 10-step plan was tracked as 16 because its `Sources:` bibliography parsed as steps and one URL was `in_progress`; the parser now stops at a reference heading. Skills and plugins can be **updated**, not just installed ([ADR-0071](./docs/decisions/0071-install-provenance-and-update-path.md)); pane actions moved out of the window toolbar, with tooltips.

**v0.1.56–0.1.64 — stability, backlog review, and find-in-file.** Four app-killing crashes traced and fixed. The **file tree** was retired off SwiftUI's `OutlineGroup` entirely ([ADR-0061](./docs/decisions/0061-file-tree-flat-list-not-outlinegroup.md)): four separate fixes each closed one way for its outline coordinator to disagree with AppKit, and the fourth crash was *caused* by the third — so the tree now flattens to a plain row list and the whole failure class is structurally gone. A second crash resisted two fixes aimed at a mechanism inferred from the stack alone, so MARVIN now **captures the exception itself** ([ADR-0062](./docs/decisions/0062-update-constraints-loop-identified-mitigated.md)) — name, reason and symbols to `~/Library/Logs/MARVIN/exceptions.log` — which identified it on the first occurrence as AppKit's non-converging-layout breaker, now survived rather than fatal. The **check-back guard** stopped swallowing timed promises ([ADR-0055](./docs/decisions/0055-checkback-promise-auto-arm-guard.md) addendum): a background dev server counted as follow-through for "I'll check in ~2.5 minutes", though it never exits and so never reports. **Backlog review** ([ADR-0063](./docs/decisions/0063-backlog-groomer-review-not-execute.md)) and **classification** ([ADR-0064](./docs/decisions/0064-backlog-kind-and-blocked.md)) landed read-only: the groomer reports, you decide. **Find in file** returned (⌘F), and `bin/marvin doctor` stopped telling you to kill your own running app.

**v0.1.55 — verify-then-remediate contract: bounded self-fix, gated scope-fix.** MARVIN's Phase 6/7 loop had a "verify, then what?" gap — it walked the Definition of Done but had no explicit contract for what to do when a check failed. Now split by failure class. **Phase 6 (mechanical):** typecheck / test / build failures MUST self-remediate without asking — capped at 3 attempts per milestone with an early **no-progress stop** (identical errors twice = spinning → stop), then an honest failure report; MUST NOT claim landed, weaken the DoD, or skip the failing check. **Phase 7 (scope):** an unmet DoD bullet gets **surface-and-offer** — state the gap plus the one concrete next step, then gate ("one gap, one gate"); MUST NOT loop back into Phase 6 unprompted. A fully autonomous retry-until-DoD mode was deliberately *not* built — it institutionalizes the Golden-Rule-8 "helpful spiral"; revisit only as an explicit opt-in with its own ADR, cost budget, and progress metric. Prompt-only change in `personality.ts`; also fixed 9 pre-existing typecheck errors in `can-use-tool-dispatch.test.ts` (readonly-array fixture vs the SDK's mutable `PermissionUpdate[]`).

**v0.1.54 — the IDE no longer resets on a transient health blip.** The window "kept resetting" mid-work — pane layout, file-tree expansion, terminal, editor, chat scroll all snapping to default. `ContentView.mainContent` switches its whole view tree on `health.state`, and `HealthMonitor.pollOnce` flipped to `.offline` on any single failed `/api/health` poll (3 s timeout, no hysteresis) — a healthy-but-busy sidecar answering slowly tore down and rebuilt the entire IDE. Fix: demote to `.offline` only after **3 consecutive** misses (hold `.online`/`.connecting` through blips), poll fast while misses are pending so a genuine outage still surfaces in seconds, and bump the poll timeout to 5 s.

**v0.1.53 — backlog "Promote to plan" actually plans.** Promoting a backlog item did nothing: `promoteBacklog` sent "Implement this item…" in whatever mode was active and never switched to Plan mode — but the turn-completed ingest only mints a tier-2 Plan + approval chip when `mode == "plan"` — and if a turn was in flight `sendControl`'s `!isSending` guard silently dropped it while the panel closed anyway. Now it switches to Plan mode and asks MARVIN to present a plan inline (read-only first), and queues the request when busy instead of dropping it.

**v0.1.52 — file-tree crash fixed.** The app trapped (`EXC_BREAKPOINT` in `OutlineListCoordinator.recursivelyDiffRows`) during a file-tree row diff: `FileNode.outlineChildren` returned a non-nil empty array `[]` for empty directories, but SwiftUI's `OutlineGroup` expects `nil` (leaf) or a non-empty array — an agent mutating files mid-session flipped a node into the `[]` shape and the next diff crashed. Empty dirs now return `nil` (leaf). A companion build fix: the install smoke-probe now reaps the forked `next-server` worker (it bound the probe port and survived the parent kill) so installs stop leaking orphan sidecars.

**v0.1.51 — plan-in-context: the model is aware of the active plan every turn.** The plan was UI-only state — a strip rehydrated from the transcript, never injected into the model's prompt — so after a chat switch or context compaction the model lost the plan while the strip still showed it ("MARVIN stopped tracking / won't continue it"). The client now sends a compact `planContext` snapshot (title + `[x]/[~]/[ ]` steps + sub-tasks, marked authoritative) every turn, and the runtime appends it as a `<system-reminder>` **suffix on the user message** — the uncached volatile tail, so it's prompt-cache-safe (Anthropic's caching rules) and never persisted to `turn.user`. Mirrors how Claude Code re-injects its todo list. ADR-0051.

**v0.1.49–0.1.50 — plan integrity.** A Plan-mode turn that hit a transient **529 Overloaded** got its error text ingested as a plan (no `# Plan` heading → fallback title "Plan" → `plan.md`), hijacking the active plan; the turn-completed ingest is now gated on `PlanCard.isPlan` (0.1.49). And a step could read "done" while all its sub-tasks were still open — completion is now a hard invariant: a step with sub-tasks completes **iff every sub-task is completed** (0.1.50). ADR-0046 / ADR-0049 addenda.

**v0.1.44–0.1.45 — plan-step join key + Continue anchoring.** Tasks linked to plan steps by *fuzzy text match*, so a reworded `TodoWrite` item landed as an orphan and the plan never advanced. The executor now tags each item `[N]` (plan step) / `[N.M]` (sub-task), giving a stable join key, with upward roll-up (sub-tasks done → parent done) — ADR-0049. And the **Continue** control re-injects the active plan's concrete steps + a "resume only this, don't re-audit the project" guardrail, so a paused plan resumes itself instead of triggering a whole-project re-audit — ADR-0050.

**v0.1.46–0.1.48 — browser/MCP + background-job polish.** The Playwright MCP didn't start under a Finder-launched app (minimal launchd PATH → bare `npx` ENOENT'd); PATH is now enriched at the sidecar launch *and* on the spawned server's env (0.1.46). MCP-vs-CLI browser selection became a deterministic MUST trigger instead of a soft nudge (0.1.47). And a long-running background job (a dev server) SIGTERM'd on app quit no longer fires a spurious "job did NOT succeed" turn that resurfaced on every relaunch — shutdown/stop signals are treated as "stopped, not finished" (0.1.48). ADR-0045 / ADR-0038 addenda.

**v0.1.43 — full session history via incremental paging.** Restoring a session on cold start loaded only the last 200 `cli.event` lines (`hydrate(tail:200)` + the server's `turns.slice(-tail)`) — and since one exchange spans many events, that was just the last few turns, with no signal it had been clipped. The server now reports `truncated`/`totalTurns`; the client paints the last 200 lines instantly, then a top-of-list control loads the **next 200** (or jumps to the **full log**) on demand, with a live "N of M lines" count. Fast first paint plus user-controlled completeness — the full transcript is always reachable, and the 120 MB worst case is never auto-loaded. ADR-0048.

**v0.1.42 — plan persistence + review-window fixes + backlog capture-at-discovery.** Three changes. **(1) Plan persists across chat switches** ([ADR-0046](./docs/decisions/0046-plan-as-durable-spine.md) follow-up): the plan strip was in-memory/session-scoped, so switching chats or relaunching lost it; `replay` now reconstructs the plan + checklist from the transcript on session load (last `# Plan` reply + latest `TodoWrite` for step progress), and a later `TodoWrite` reconciles into the restored plan instead of orphaning as a task list. **(2) Review window** ([ADR-0034](./docs/decisions/0034-agent-change-review-checkpoints.md) bugfix): a newly-written file (one all-added hunk) showed a half-empty side-by-side and hung the window; added/deleted files now render single-column with a banner, the diff flattens to a virtualized row-level `LazyVStack`, and a >1500-line diff is gated behind "Show anyway" (mirrors GitHub/VS Code). **(3) Backlog capture-at-discovery** ([ADR-0047](./docs/decisions/0047-backlog-capture-at-discovery.md)): "noticed in flight" items were lost when a turn ended without a handoff; a new `provisional` status + `backlog_add … provisional:true` auto-park a discovery the instant it's noticed, with a keep/dismiss review at the handoff.

**v0.1.41 — plan as the durable spine.** Two plan-tracking bugs: a `TodoWrite` emitted mid-plan wholesale-replaced the checklist, so sub-tasks erased the plan's steps and a sub-task-only list fired a false "Plan complete"; and a second plan overwrote the single plan slot, making the original untrackable. The active plan now owns hierarchical steps — incoming `TodoWrite`s **reconcile** into them (matched step → status update, unmatched item → nested sub-task) instead of replacing the list, completion is computed over top-level steps only, and plans live in a revision-aware session list with a strip picker so prior plans stay navigable. `personality.ts` + the approve-to-execute instruction now require a full carry-forward `TodoWrite` (never a partial list). ADR-0046, revising ADR-0036.

**v0.1.40 — fix: AskUserQuestion's "Send choice" did nothing.** The interactive decision sheet (ADR-0040) registered its confirm with the default **5-minute** auto-deny timeout — the one meant for permission confirms. A human weighing detailed options for >5 min was silently auto-DENIED (the turn proceeded ignoring the choice; the registry entry was deleted), so a later "Send choice" click hit a dead confirm and did nothing. AskUserQuestion is the model explicitly blocking on a human decision, so it now registers with NO auto-deny timer — it waits for you; the turn's `finally` (`clearTurnConfirms`) + Stop unwind an abandoned one. Regression test in `confirm-registry-timeout.test.ts`.

**v0.1.39 — Playwright MCP, opt-in + gated.** MARVIN's first EXTERNAL (stdio) MCP server (`npx @playwright/mcp@latest`), off by default. The gate previously blanket-allowed every MCP tool — safe for the in-process graph/memory/backlog servers, unsafe for Playwright's code-exec/egress tools. A `mcpToolPolicy` now classifies the `playwright` tools (observation auto · interaction/navigation confirm · `browser_run_code_unsafe` deny), the subagent read-only invariant restricts scouts to observation, and a `playwrightEnabled` toggle is threaded to the web Setup popover + macOS Settings ▸ Browser (ADR-0045).

**v0.1.38 — Project backlog.** A durable, per-project parking lot for *actionable* "noticed in flight, not in scope" follow-ups that used to evaporate with the chat. A `marvin-backlog` MCP (`backlog_add` / `list` / `resolve`, content-class enforced) + `GET/POST/PATCH /api/backlog` share one store (file-per-item + index, mirroring memory); open items re-inject into next session's context; a macOS panel + tray chip gives Done / Dismiss / Promote-to-plan. Consent-gated capture; a parking lot, never a queue agents pull from (ADR-0044).

**v0.1.37 — server-initiated turns reach an idle client.** Background-job completion (ADR-0038) and timed wakeups (ADR-0031) fire a real turn server-side, but the idle app only attached to a turn's stream on session hydrate — so the completion turn ran into the bus with no listener and was invisible until a session switch. A per-project always-on SSE (`/api/chat/announce`) now re-attaches the idle app to any server-started turn, with a "background job running" chip (ADR-0043).

**v0.1.33–0.1.36 — turn-lifecycle hardening + context panel.** One live turn per session (`POST /api/chat` returns `409` instead of evicting a running turn, and eviction aborts the displaced agent — v0.1.33); **Stop** is authoritative (`cancelLiveTurn` force-ends a wedged turn so the session can't lock — v0.1.34); a click-to-open **context-usage panel** on the status-bar `ctx` chip with a per-category breakdown from live SDK usage (v0.1.35); and a fired wakeup yields to a live interactive turn instead of evicting it (v0.1.36). (v0.1.34 also ended a stray-tag version divergence, resetting the line to 0.1.x.)

**v0.1.32 — memory as a curated durable-facts layer.** A real project's `.marvin/memory.md` had bloated to 419 KB / ~99 % redundant with ADRs, git, and the changelog (the model mirrored its Ship summaries into it). memory now holds ONLY what the next session can't re-derive from those — invariants, gotchas, constraints, external facts. A new in-process **`marvin-memory`** MCP (`remember` / `recall`) is the *enforced* write path: one fact → `.marvin/memory/<slug>.md` + a one-line index, supersede-by-name, with length caps + content-class guards that reject activity/status. `personality.ts` carries a MUST/MUST-NOT firm surface; a **`/memory-compact`** command distills an existing log. The Scope-met chip is retargeted to `.marvin/session-notes.md` so it can't pollute the index. ADR-0042.

**v0.1.31 — "Prompt is too long" fixed.** On a mature project the first message overflowed the model's 200 K window — `buildProjectContext` injected every ADR in full + the whole memory.md (~566 K tokens measured). Two layers (ADR-0041): MARVIN now **builds/maintains the active project's graphs** (code + knowledge, AST-only/free, scoped to the project — never its own repo), and the first-message context is **budgeted** — ADRs as a titles index (details via the knowledge graph + targeted reads), memory as a recent tail, curated docs whole. Measured 566 K → ~13 K tokens.

**v0.1.30 — interactive AskUserQuestion + Node-24 CI.** When the model hits a real decision it calls **AskUserQuestion** and MARVIN renders the options as clickable buttons (single/multi-select + "Other"), returning your pick to the model as the tool result — instead of prose "(a)/(b)" you could only answer by typing. Routed through the existing confirm channel in every mode (ADR-0040). Also bumped every release-workflow action to its Node-24 major ahead of GitHub's cutoff.

**v0.1.27–29 — two-tier to-do / plan polish.** The checklist strip splits into a neutral **"Task list"** (bare `TodoWrite`, no plan) and a purple **"Plan — <title>"** (plan-backed, ticks off in place); a presented plan is auto-written to `.marvin/plans/<slug>.md` and opened in the editor pane ("Open plan"); the plan title/filename derive from the `# Plan` heading wherever it sits (no more garbage slugs); and a completed plan no longer shows a contradictory "Approve & execute" chip. ADR-0036 (two-tier addendum). Plus the Homebrew "MARVIN.app is damaged" fix — the cask now strips `com.apple.quarantine` in a `postflight` (modern Homebrew quarantines casks by default; ad-hoc bundle + quarantine reads as "damaged" on macOS 26).

**v0.1.26 — The plan card.** Plan-mode plans render as a structured, collapsible Cursor-style **plan card** (title, step count, styled headings/steps/code) instead of a plain-text bubble — the plan-mode prompt mandates a `# Plan — <title>` opening heading, detected live and on transcript replay. Approving seeds the To-dos checklist from the plan's steps, and the paused chip now names the next step and what there concretely is to review (the stopping error, or the changed-file count).

**v0.1.25 — Plan-mode UX polish.** Session-scoped strips (no stale plan in a new chat); Approve/Continue as hidden control actions (no fake user message in the chat); **Save plan** to a Markdown file you can follow alongside the chat; collapse/dismiss the checklist (auto-collapses when done); and the checklist relabeled **"To-dos"** — it's the task tracker (used in any mode), while the plan stays a distinct inline message + file.

**v0.1.24 — Plan mode decoupled, chat strip tray.**

- **Plan mode** (ADR-0036 rev) — a read-only planning turn on your chosen **advisor** model presents a numbered plan **inline** in the chat (no modal); an **"Approve & execute"** chip then runs it in a separate **Agent** turn on your **executor** model. Models routed by role; no re-planning.
- **Chat strip tray** — the plan checklist, changed-files Review, and session controls now live in one opaque, divider-separated tray that no longer overlaps the message log.

**v0.1.23 — Background jobs, fetch skills from Git, Plan follow-through.**

- **Background jobs** (ADR-0038) — `run_background_job` runs a long command past the turn and fires a real follow-up turn on exit with the result; shell backgrounding is denied at the gate.
- **Fetch skills from Git** (ADR-0039) — "Add from GitHub" installs a skill from any repo, a `…/tree/…` sub-path, or a plugin marketplace (clone + copy only).
- **Plan-mode follow-through** (ADR-0036) — the plan persists in the chat and becomes the tracked to-do checklist (○→◌→✓); the prompt requires live `TodoWrite` updates.
- **Skills pane** reorganised by state: active here · installed-off-here · recommended to add.

**v0.1.22 — Modes, Cursor-style chat surface, skill enablement.**

- **Ask · Agent · Plan modes** (ADR-0036) — a `mode` axis orthogonal to the auto/gated strategy. Ask is read-only (hard-denied at the gate); Plan runs under the SDK's plan mode and surfaces an approval card before executing; Agent is the unchanged default. The model's `TodoWrite` renders as a live checklist.
- **Cursor-style chat surface** — mode + reasoning controls moved into the input box; chat tabs you can open and close, persisted per project.
- **Per-project skill enablement** (ADR-0037) — installed ≠ active: a core/domain catalog + fingerprint default names the skills relevant to this project and tells the model to ignore the rest (20→7 on this repo). Skills-pane toggles + `.marvin/skills.json`.

**v0.1.21 — Change-review diff editor.**

- **VS Code / Cursor-style diff editor** — the review surface is its own resizable window: side-by-side original │ modified, line numbers, and a Split/Inline toggle (v0.1.20). The editor's diff gutter now tracks lines exactly on scroll — markers come from STTextView's real layout geometry, cached, instead of a line-height guess that drifted (v0.1.21). And **committing a change clears it from the review** the way it leaves VS Code's Source Control list — a committed change is an accepted one (`reconcileCommitted`, drops only, never rewrites a baseline). ADR-0034.
- **Agent change review** — the permission gate snapshots every file's pre-image on first agent touch per session; accept advances the baseline, reject reverse-applies to disk — never `git discard`, which would destroy uncommitted user work. v1 blind spot: Bash-driven mutations aren't pre-imaged. ADR-0034.
- **Per-role reasoning effort** — the advisor is a registered agent definition carrying its own model + effort, settable independently of the executor (the SDK's `advisorModel` option turned out to be unwired; the agents-map registration is what actually works). ADR-0033.
- **Self-scheduled wakeups** — `schedule_wakeup` / `cancel_wakeup` / `list_wakeups` MCP tools backed by a bounded, persistent, boot-re-armed scheduler; a fired wakeup starts a real turn that resumes the session. Bash `run_in_background` is gate-denied (the runtime can't deliver completion notifications, so the capability shouldn't exist). ADRs 0031, 0032.
- **The bundled app owns its port** — launch reclaims `:3030` from any stale sidecar before spawning, and `/api/health` reports the serving process's app version, so "new app on disk, old code in memory" can't recur. ADR-0035.

**v0.1.6 — Brew-installable, project-aware.**

- **Brew cask** — `brew install --cask marvin-ai` produces a working IDE on a fresh Mac with no Swift / Node / pnpm / Xcode required. Bundled Node 22 + Next.js standalone sidecar inside `MARVIN.app/Contents/Resources/` (ADR-0023).
- **Project-aware skill recommendations** — fingerprint detector emits namespaced tags (`framework:next`, `architecture:multi-tenant`, `test:playwright`, …) from a project's manifests + memory file; the suggestion engine maps tags to skills you can either install user-global or build project-local. ADR-0024.
- **Skills pane** — fourth tab in the left pane (Files / Search / Source Control / Skills): suggestions for the current project, your user-global skill catalog, and project-local skills. One-click "park all" closes the audit loop. ADR-0025.

**v1.3 — Fully native IDE surface (shipped 2026-05-05).**

The WebView is gone. The macOS app is a pure SwiftUI IDE shell backed by the
Next.js sidecar over loopback. Full feature parity with the web-era UI plus
IDE features the browser couldn't provide:

- **WebView removed** — all UI surfaces are native Swift; no Tauri, no WKWebView
- **Syntax highlighting** — tree-sitter grammars for Swift, TS/TSX, JS/JSX, Go, Rust
- **Image preview** — binary image files (PNG, JPEG, GIF, WebP, HEIC) open inline
- **Image paste** — ⌘V in chat accepts screenshots and dragged images
- **Find in files** — ripgrep-backed with glob filter and replace-all
- **Push / pull / fetch** — full remote ops in the source control panel
- **Session history** — clock menu in chat header restores any past session
- **Right-pane resize** — min-width fixed so brain + chat never overlap other panes

See [`docs/roadmap.md`](./docs/roadmap.md) and [`docs/history/CHANGELOG.md`](./docs/history/CHANGELOG.md).

---

## Troubleshooting

**First diagnostic — always:**

```bash
curl -s http://localhost:3030/api/health | jq .
```

| Symptom | Likely cause | Fix |
|---|---|---|
| `auth.mode: "none"` | No API key configured | Set `ANTHROPIC_API_KEY`, or paste a key in Settings → Authentication |
| `binaryError` in `/api/health` | Claude CLI not on PATH | `npm install -g @anthropic-ai/claude-code` or set `MARVIN_CLAUDE_BIN` |
| `EADDRINUSE :::3030` | Another instance running | `lsof -iTCP:3030 -sTCP:LISTEN` → kill it |
| MARVIN.app won't open | Gatekeeper ad-hoc signing warning | Right-click → Open, or System Settings → Privacy & Security → Open Anyway |
| Graph pane → "no graph found" | graphify not run on the project | `cd <workDir> && /graphify .` |
| Sidecar didn't spawn with the app | Bundled sidecar crashed | Tail `~/Library/Logs/MARVIN/sidecar.log` for the cause; relaunch MARVIN |
| Build fails: `No module 'STTextView'` | SPM not resolved | `cd macos && swift package resolve` |
| Models dropdown → "fallback list" | The models endpoint could not be reached with the configured key | Check the key in Settings → Authentication; the static list still works |
| Chat sessions not loading | First launch post-install | Open the sessions menu (clock icon) and click a session |

**Lifecycle helpers:**

```bash
bin/marvin status   # auth + model + data dir
bin/marvin doctor   # preflight checks
bin/marvin logs     # tail .marvin/dev.log
```

**Still stuck?** Open an issue at [github.com/RobertIlisei/MARVIN/issues](https://github.com/RobertIlisei/MARVIN/issues) with `/api/health` output, the last 20 lines of `~/Library/Logs/MARVIN/sidecar.log`, and your macOS version.

---

## Documentation

- [White paper](./docs/whitepaper/WHITEPAPER.md) — the design position, the evidence, and the results; [Technical Reference](./docs/whitepaper/TECHNICAL-REFERENCE.md) is the exhaustive companion (both also as [PDF](./docs/whitepaper/WHITEPAPER.pdf) / [PDF](./docs/whitepaper/TECHNICAL-REFERENCE.pdf))
- [Overview](./docs/getting-started/overview.md) — what MARVIN is, who it's for
- [Quickstart](./docs/getting-started/quickstart.md) — install → first session
- [Modes & workflows](./docs/guides/workflows.md) — Ask / Agent / Plan with worked examples, and how MARVIN takes decisions
- [Isolated tabs & worktrees](./docs/guides/worktrees.md) — what a session worktree is, what a fresh one lacks (`node_modules`, `.env`), and how MARVIN prepares it automatically or from `.marvin/worktree.json`; what closing a tab keeps, how branches are integrated, and how the backlog is shared between tabs
- [Practice](./docs/guides/practice.md) — how MARVIN learns from its own sessions: findings, rules, tiers, verification, and the pane that manages them
- [Architecture](./docs/getting-started/architecture.md)
- [HTTP API reference](./docs/reference/api.md)
- [ADRs](./docs/decisions/) — design decisions

---

## Release signing

Every release zip published since v0.1.x is signed with [minisign](https://jedisct1.github.io/minisign/). The signature lives next to the zip on each GitHub Release as `MARVIN-<version>-arm64.zip.minisig`.

**Public key** (pinned here, in the [`homebrew-marvin`](https://github.com/RobertIlisei/homebrew-marvin#release-signing) tap's README, and in [`Casks/marvin-ai.rb`](https://github.com/RobertIlisei/homebrew-marvin/blob/main/Casks/marvin-ai.rb)):

<!-- Canonical machine-readable copy: .minisign-pubkey (repo root). -->
<!-- This pubkey + the matching private key were generated 2026-05-20 -->
<!-- per ADR-0026 §"Key generation". Rotation cadence: 2 years OR -->
<!-- immediately on suspected secret-store breach. -->

```
untrusted comment: minisign public key 0794CFDFA5E629D5
RWTVKeal38+UBwQ3tC8ETdPZkv8fFLchoXdtwi7UI9XMhaJWuUwx4QAQ
```

The same key is mirrored in [`.minisign-pubkey`](./.minisign-pubkey), in the [`homebrew-marvin`](https://github.com/RobertIlisei/homebrew-marvin#release-signing) tap's README, and in [`Casks/marvin-ai.rb`](https://github.com/RobertIlisei/homebrew-marvin/blob/main/Casks/marvin-ai.rb) as the `MARVIN_MINISIGN_PUBKEY` constant. Three pinned copies across two repos — a tap-repo compromise that swapped the cask's pubkey would be visibly inconsistent with this repo's record.

**Verify a downloaded release:**

```bash
brew install minisign
VERSION=0.1.9   # whichever version you downloaded
curl -fLO "https://github.com/RobertIlisei/MARVIN/releases/download/v${VERSION}/MARVIN-${VERSION}-arm64.zip"
curl -fLO "https://github.com/RobertIlisei/MARVIN/releases/download/v${VERSION}/MARVIN-${VERSION}-arm64.zip.minisig"
curl -fLO https://raw.githubusercontent.com/RobertIlisei/MARVIN/main/.minisign-pubkey
minisign -V -p .minisign-pubkey -m "MARVIN-${VERSION}-arm64.zip"
```

A successful verify prints `Signature and comment signature verified` and exits 0. If the signature doesn't verify, **do not install the artefact** — and please open an issue, because either:

- the tap repo or the release was tampered with, or
- our private key was lost (in which case we'll publish a rotation announcement, also signed)

See [ADR-0026](./docs/decisions/0026-release-artefact-signing-minisign.md) for the full signing model, the threat shapes this defends against, and the key-rotation policy.

The cask install path (`brew install --cask marvin-ai`) does not yet auto-verify the signature — Phase 2 of ADR-0026 will add a `preflight` step. Until then, manual verification is the canonical path for users who care.

---

## License

[MIT](./LICENSE) · © 2026 Robert Ilisei
