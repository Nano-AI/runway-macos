# Runway — macOS

A native macOS menu bar utility (`Nano-AI/runway-macos`) that tracks live quotas, reset countdowns, running coding agents, and historical coding analytics across **Antigravity**, **Codex**, and **Claude** — with zero Dock clutter and no browser tabs.

Built with Swift 6, SwiftUI (`MenuBarExtra`), and zero external package dependencies for macOS 14.0+ (Sonoma and later).

---

## Features

- **Menu Bar at a Glance**: Three configurable display styles in the top-right status bar:
  - **Bars** *(default)* — Crisp `@2x` template 3-bar vertical micro-gauge for **A · X · C** (adapts automatically to Light/Dark menu bars and wallpaper tinting).
  - **Compact** — Inline monospaced percentages (e.g., `A 34 · X 78 · C 92`), respecting Used % vs Remaining %.
  - **Icon** — Minimal single template glyph.
- **Usage Dashboard & Live Running Agents**:
  - **Live Running Agents Strip** — Continuously samples active coding agents every 10 seconds across Claude Code CLI, OpenAI Codex CLI (`codex` / `codex-rs`), and Antigravity (`agy` CLI & active `~/.gemini/antigravity/brain/` sessions), displaying the live total and per-tool counts right below the header and on each active provider card.
  - **Cohesive Native macOS Chrome** — Neutral translucent vibrancy with restrained graphite usage bars that escalate semantically at `≥ 75%` (amber) and `≥ 90%` (red), paired with authentic full-color official logos for Antigravity, Codex, and Claude.
  - **Expandable Provider Cards** — Primary (5-hour/session) and secondary (7-day/weekly) meters with live reset countdowns; click any card to reveal model-tier breakdowns, extra credits, local token/session activity, and quick actions (`Copy`, `Open`, `Refresh`).
- **Stats Tab (Usage Analytics & Contribution Heatmap)**:
  - Switch between **Usage** and **Stats** directly inside the popover.
  - Filter by **Timeframe** (`7D` / `30D` / `All`) and **Provider** (`All` / `AGY` / `Codex` / `Claude`).
  - **Contribution Activity Heatmap** — GitHub / Claude Code-style daily activity grid with normalized intensity levels (`0–4`), active days, current streak, and best streak.
  - **Token & Session Summary** — Total tokens (with Input / Output / Cached breakdown), total sessions, and most-used provider share.
  - **Leaderboards** — Ranked **Most Used Models** and **Most Edited Projects** merged cleanly across all three tools.
- **Offline-Resilient**: Never blanks out existing quotas while refreshing; retains last-known-good snapshots as `Stale` on transient failures and falls back cleanly to local CLI logs when offline.

---

## Quick Start

### Requirements

- macOS 14.0+
- Xcode / Swift 6 toolchain (`swift --version`)

### Clone, Build & Run the `.app` Bundle

```bash
git clone https://github.com/Nano-AI/runway-macos.git
cd runway-macos

# Build release binary, assemble dist/Runway.app (with SwiftPM icon resource bundle), validate Info.plist, and ad-hoc sign
./Scripts/bundle-app.sh

# Launch as a menu-bar-only app (LSUIElement = true, no Dock icon)
open dist/Runway.app
```

For faster local iteration, pass `--debug`:

```bash
./Scripts/bundle-app.sh --debug
open dist/Runway.app
```

### Optional: Install to `/Applications`

```bash
cp -R dist/Runway.app /Applications/
open /Applications/Runway.app
```

> **Note**: **Launch at Login** (`SMAppService.mainApp`) requires running the signed `Runway.app` bundle (it is automatically disabled with a note if launched bare via `swift run`).

### Run Tests

```bash
swift test
```

---

## Keyboard Shortcuts

Available when the Runway popover is open:

| Shortcut | Action |
| :--- | :--- |
| `⌘R` | Refresh all enabled providers and active agent counts |
| `⌘,` | Toggle Settings pane open or closed |
| `⌘1` / `⌘2` / `⌘3` | Expand or collapse Antigravity / Codex / Claude cards |
| `Esc` | Return from Settings to Dashboard (or dismiss popover) |
| `⌘Q` | Quit Runway |

Right-clicking any provider card also opens a context menu (`Refresh`, `Copy Summary`, `Open Usage Page`, `Expand / Collapse`).

---

## Data Sources & Privacy

All credentials and local logs stay **strictly on your Mac** and are read **read-only**. Runway never transmits credentials to third-party servers — it only calls the official provider endpoints you are already signed into locally.

| Provider | Primary Live Source | Local History, Projects & Active Agent Detection |
| :--- | :--- | :--- |
| **Antigravity** | Official `agy usage --json` CLI (with fallback to `agy -p "/usage" --output-format json`) | Bounded 90-day scan of `~/.gemini/antigravity/brain/<conversation-id>/` timestamps & `transcript.jsonl` workspace/activity metadata; active `agy` CLI processes & recently active brain sessions (`≤ 120s`) |
| **Codex** | `GET https://chatgpt.com/backend-api/wham/usage` using OAuth tokens from `$CODEX_HOME/auth.json` or `~/.codex/auth.json` | Bounded 90-day scan of `~/.codex/sessions/**/*.jsonl` (deduplicated per-rollout cumulative `token_count`, `session_meta`/`turn_context` `cwd` projects, and last server-reported `rate_limits`); active `codex` / `codex-rs` CLI processes |
| **Claude** | `GET https://api.anthropic.com/api/oauth/usage` using OAuth credentials from macOS Keychain (`Claude Code-credentials`) with fallback to `~/.claude/.credentials.json` | `~/.claude/stats-cache.json` (`dailyActivity` + `dailyModelTokens`) merged with bounded 90-day scan of `~/.claude/projects/**/*.jsonl` (per-model tokens, daily buckets, and `cwd` projects); active `claude` CLI processes |

When launched as a GUI `.app` bundle (where macOS LaunchServices supplies a minimal `PATH`), Runway automatically searches `~/.local/bin`, `~/.gemini/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, and `/usr/bin` for CLIs. You can also set a custom **`agy CLI Path`** override directly in Settings (`⌘,`).

---

## Troubleshooting

- **Provider shows "Not signed in"**:
  - **Antigravity**: Run `agy` in Terminal to sign in, then click **Check Again**. If `agy` is installed in a non-standard location, set **agy CLI Path** in Settings (`⌘,`).
  - **Codex**: Run `codex login` in Terminal. (If you only configure `OPENAI_API_KEY` without ChatGPT OAuth tokens, Runway displays API Key mode with local session stats.)
  - **Claude**: Run `claude` in Terminal to refresh your Claude Code OAuth session.
- **macOS Keychain prompt for Claude**:
  - Runway reads the `Claude Code-credentials` Keychain entry once and caches the token in memory until expiration.
  - If you click **Deny** / **Cancel** on the Keychain prompt, Runway remembers the denial for the rest of the session (never looping prompts) and falls back cleanly to `~/.claude/.credentials.json` and local Claude logs.

---

## Project Layout

```text
Package.swift                                  # SwiftPM manifest (Runway executable, Swift 6, macOS 14+)
Resources/Info.plist                           # LSUIElement=true bundle metadata (com.runway.macos)
Scripts/bundle-app.sh                          # Build, assemble, copy resource bundles, lint & sign dist/Runway.app
Sources/
  AgentStatusCore/                             # Pure Foundation/Security library (models, providers, active agent monitor, analytics, store)
  AgentStatusApp/
    Resources/Icons/                           # Official bundled provider icons (antigravity.png, codex.png, claude.png)
    Theme/ Components/ Views/                  # Native SwiftUI/AppKit menu bar app, Usage & Stats views, Settings
Tests/
  AgentStatusCoreTests/                        # Offline Swift Testing unit test suites
```
