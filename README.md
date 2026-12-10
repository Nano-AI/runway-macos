<a id="readme-top"></a>

<div align="center">

<p>
  <a href="https://github.com/Nano-AI/runway-macos/releases/latest"><img src="https://img.shields.io/github/v/release/Nano-AI/runway-macos?style=flat-square&color=DE7356" alt="Latest Release" /></a>
  <a href="https://github.com/Nano-AI/runway-macos/stargazers"><img src="https://img.shields.io/github/stars/Nano-AI/runway-macos?style=flat-square" alt="Stargazers" /></a>
  <a href="https://github.com/Nano-AI/runway-macos/network/members"><img src="https://img.shields.io/github/forks/Nano-AI/runway-macos?style=flat-square" alt="Forks" /></a>
  <a href="https://github.com/Nano-AI/runway-macos/issues"><img src="https://img.shields.io/github/issues/Nano-AI/runway-macos?style=flat-square" alt="Issues" /></a>
  <a href="https://github.com/Nano-AI/runway-macos/blob/main/LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" /></a>
  <a href="https://github.com/Nano-AI/runway-macos/releases/latest"><img src="https://img.shields.io/badge/macOS-14%2B-000000?style=flat-square&logo=apple&logoColor=white" alt="macOS 14+" /></a>
  <a href="https://www.swift.org/"><img src="https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6.0" /></a>
</p>

<br />

<h1 align="center">Runway — macOS</h1>

<p align="center">
  Native macOS menu bar utility for tracking live quota, active coding agents, and Claude Code-style usage stats across <strong>Antigravity</strong>, <strong>Codex</strong>, and <strong>Claude</strong>.
  <br />
  <br />
  <a href="#screenshots">Explore Screenshots</a>
  &middot;
  <a href="https://github.com/Nano-AI/runway-macos/releases/latest">Download Latest Release</a>
  &middot;
  <a href="https://github.com/Nano-AI/runway-macos/issues/new?labels=bug">Report Bug</a>
  &middot;
  <a href="https://github.com/Nano-AI/runway-macos/issues/new?labels=enhancement">Request Feature</a>
</p>

</div>

---

<details>
  <summary>Table of Contents</summary>
  <ol>
    <li>
      <a href="#about-the-project">About The Project</a>
      <ul>
        <li><a href="#screenshots">Screenshots</a></li>
        <li><a href="#key-highlights">Key Highlights</a></li>
        <li><a href="#built-with">Built With</a></li>
      </ul>
    </li>
    <li>
      <a href="#getting-started">Getting Started</a>
      <ul>
        <li><a href="#prerequisites">Prerequisites</a></li>
        <li><a href="#option-1-download-prebuilt-release">Option 1: Download Prebuilt Release</a></li>
        <li><a href="#option-2-build-from-source-makefile">Option 2: Build From Source (Makefile)</a></li>
      </ul>
    </li>
    <li>
      <a href="#usage">Usage</a>
      <ul>
        <li><a href="#menu-bar-display-modes">Menu Bar Display Modes</a></li>
        <li><a href="#usage--stats-views">Usage &amp; Stats Views</a></li>
        <li><a href="#keyboard-shortcuts">Keyboard Shortcuts</a></li>
        <li><a href="#data-sources--privacy">Data Sources &amp; Privacy</a></li>
        <li><a href="#troubleshooting">Troubleshooting</a></li>
      </ul>
    </li>
    <li><a href="#roadmap">Roadmap</a></li>
    <li><a href="#contributing">Contributing</a></li>
    <li><a href="#license">License</a></li>
    <li><a href="#acknowledgments">Acknowledgments</a></li>
  </ol>
</details>

---

## About The Project

**Runway** lives quietly in the top-right macOS menu bar (`LSUIElement = true`, zero Dock clutter) and gives you an instant, unified cockpit for every AI coding agent you run locally — **Antigravity**, **Codex**, and **Claude**.

<a id="screenshots"></a>

### Screenshots

<table>
  <tr>
    <th align="center">Usage — Dark Mode</th>
    <th align="center">Usage — Light Mode</th>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/usage-dark.png" alt="Runway Usage Dark Mode" width="420" /></td>
    <td align="center"><img src="docs/screenshots/usage-light.png" alt="Runway Usage Light Mode" width="420" /></td>
  </tr>
  <tr>
    <th align="center">Stats — Dark Mode</th>
    <th align="center">Stats — Light Mode</th>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/stats-dark.png" alt="Runway Stats Dark Mode" width="420" /></td>
    <td align="center"><img src="docs/screenshots/stats-light.png" alt="Runway Stats Light Mode" width="420" /></td>
  </tr>
  <tr>
    <th align="center" colspan="2">One-Click Visual Share Card (Copied to Clipboard as <code>@2x</code> PNG)</th>
  </tr>
  <tr>
    <td align="center" colspan="2"><img src="docs/screenshots/stats-share-card.png" alt="Runway Shareable Stats Card" width="620" /></td>
  </tr>
</table>

### Key Highlights

- **Native macOS status item + popover**: Translucent vibrancy chrome, crisp Light & Dark mode contrast, monospaced digits, and zero Electron overhead. Uses a standard `NSPopover`, so it opens on every workspace with tiling window managers like AeroSpace.
- **3-Icon Compact % Menu Bar Mode**: Show the 3 official mini logos paired directly with each tool's live percentage (`[Claude] 92%  [Codex] 78%  [Antigravity] 34%`) right in your top-right menu bar (amber at 75%, red at 90%), or switch to the 3-bar template gauge or minimal icon.
- **Fits Your Screen**: The popover sizes itself to its content with no scrollbars, and only scrolls the card area if it would otherwise run past the bottom of the screen.
- **Interface Size**: Scale the whole popover to 90%, 100%, 115%, or 130% in Settings &rarr; Appearance.
- **Most Used &rarr; Least Used Ordering**: Providers, model breakdowns, and edited projects automatically sort from highest activity to lowest so what matters most is always at the top.
- **Live Running Coding Agents Monitor**: Samples active `claude`, `codex` / `codex-rs`, and `agy` CLI processes plus active Antigravity brain sessions every 10 seconds.
- **Claude Code `/stats` Parity & One-Click Visual Share Card**: `7D` / `30D` / `180D` / `1Y` and provider filters, dot-matrix activity heatmap with warm terracotta intensity bars, favorite model, total tokens (`Input · Output · Cache read · Cache write`), longest session, streaks, peak hour, playful fun-fact line, Most Used Models & Most Edited Projects, and **Copy Card** (renders a `@2x` PNG share card straight to your macOS clipboard alongside a plain-text fallback).
- **Daily vs Weekly Visibility**: Each provider card shows session & weekly quota bars plus a `Today vs 7d` token and session readout. The headline percentage is always the limit closest to running out (e.g. a 92% weekly beats a 0% 5-hour window). Plan badges include Claude **`Max (20x)`** and Codex **`Pro (5x)`** / **`Pro (20x)`**.
- **Local-First & Read-Only Privacy**: Zero third-party servers, zero telemetry, zero external Swift package dependencies — credentials and local logs stay strictly on your Mac.

### Built With

<p>
  <a href="https://www.swift.org/"><img src="https://img.shields.io/badge/Swift_6-F05138?style=for-the-badge&logo=swift&logoColor=white" alt="Swift 6" /></a>
  <a href="https://developer.apple.com/xcode/swiftui/"><img src="https://img.shields.io/badge/SwiftUI-0D96F6?style=for-the-badge&logo=swift&logoColor=white" alt="SwiftUI" /></a>
  <a href="https://developer.apple.com/documentation/appkit"><img src="https://img.shields.io/badge/AppKit-1D1D1F?style=for-the-badge&logo=apple&logoColor=white" alt="AppKit" /></a>
  <a href="https://developer.apple.com/documentation/servicemanagement"><img src="https://img.shields.io/badge/ServiceManagement-5E5CE6?style=for-the-badge&logo=apple&logoColor=white" alt="ServiceManagement" /></a>
  <a href="https://github.com/Nano-AI/runway-macos/releases/latest"><img src="https://img.shields.io/badge/macOS-14%2B-333333?style=for-the-badge&logo=apple&logoColor=white" alt="macOS 14+" /></a>
</p>

<p align="right">(<a href="#readme-top">back to top</a>)</p>

---

## Getting Started

### Prerequisites

- **macOS 14.0+** (Sonoma or newer, Apple Silicon `arm64`)
- **Swift 6 / Xcode Command Line Tools** *(only required when building from source)*
- Optional local CLIs for live provider data: `claude`, `codex`, and/or `agy`

### Option 1: Download Prebuilt Release

1. Open the [Latest Release](https://github.com/Nano-AI/runway-macos/releases/latest) page on GitHub.
2. Download `Runway-v0.1.0-macos-arm64.zip` (and optionally verify its SHA-256 checksum).
3. Unzip the archive and drag **`Runway.app`** into `/Applications`.
4. Launch **Runway** from `/Applications` — it appears immediately in your top-right menu bar.

> **Note**: Because Runway is ad-hoc signed locally rather than notarized with a paid Apple Developer ID, on first launch macOS Gatekeeper may ask you to right-click `Runway.app` &rarr; **Open** (or allow it in *System Settings &rarr; Privacy & Security*).

### Option 2: Build From Source (`Makefile`)

```bash
git clone https://github.com/Nano-AI/runway-macos.git
cd runway-macos

# Build dist/Runway.app and launch it directly into your menu bar
make run
```

All available `Makefile` targets:

| Command | Description |
| :--- | :--- |
| `make run` | Build signed `dist/Runway.app` and launch it in the menu bar |
| `make app` | Build release binary, assemble `dist/Runway.app`, validate `Info.plist`, and ad-hoc sign |
| `make install` | Build `dist/Runway.app` and install to `/Applications/Runway.app` |
| `make zip` | Package `dist/Runway.app` into `dist/Runway-v0.1.0-macos-arm64.zip` + print SHA-256 |
| `make test` | Run the full offline Swift Testing unit test suite |
| `make build` | Build the release binary via `swift build -c release` |
| `make clean` | Clean SwiftPM build artifacts and remove `dist/` |

> **Launch at Login** is on by default and re-registers itself on every launch, so rebuilding or moving the app never silently drops it. It requires the bundled `Runway.app`; install it with `make install` so the login item points at a stable `/Applications/Runway.app`. If macOS asks for approval, Settings shows an **Open Login Items** button.

<p align="right">(<a href="#readme-top">back to top</a>)</p>

---

## Usage

### Menu Bar Display Modes

Configure the top-right status bar appearance inside Settings (`⌘,`):

- **Bars** *(default)* — Crisp `@2x` template 3-bar vertical micro-gauge for **A · X · C** that adapts automatically to Light/Dark menu bars and tinted wallpapers.
- **Compact** — Official full-color mini logos paired directly with live monospaced percentages (`[Claude] 92%  [Codex] 78%  [Antigravity] 34%`), ordered most used &rarr; least used, switching cleanly between **Used %** and **Remaining %**.
- **Icon** — Minimal single template glyph.

### Usage & Stats Views

- **Usage Tab**: Expandable provider cards ordered dynamically from **most used &rarr; least used**, with the total number of running agents in the header and an `N active` pill on each card. Each card shows quota bars (the binding limit first), reset countdowns, a runway forecast, and a `Today vs 7d` comparison; click a card to expand it (one at a time, accordion-style) for per-model quota or token totals, extra credits, local activity, and quick actions (`Copy Card`, `Open`). Cards fill in one by one as each provider answers. **Copy All** copies an image of every card.
- **Stats Tab**: Mirrors and elevates Claude Code's `/stats` dashboard across all three tools:
  - **Filters**: `7D` / `30D` / `180D` / `1Y` and `All` / `AGY` / `Codex` / `Claude`.
  - **Copy Card**: One-click button that renders a crisp `@2x` PNG share card straight to your macOS clipboard (alongside a plain-text summary fallback) so you can paste it directly into Slack, Discord, X, or GitHub.
  - **Dot-Matrix Activity Heatmap**: Subtle center dots for idle days and warm terracotta intensity bars (`0–4`) with month headers, `Mon` / `Wed` / `Fri` labels, and `Less ··· More` legend.
  - **Claude Code `/stats` Metrics**: Favorite model, total tokens (`Input · Output · Cache read · Cache write`), sessions, longest session duration, current & longest streaks, active days (`X/Y`), peak hour (`14:00-15:00`), and a playful fun-fact line.
  - **Tool Share & Leaderboards**: Proportional provider share strip plus side-by-side **Most Used Models** and **Most Edited Projects** ranked most used &rarr; least used.

### Keyboard Shortcuts

Available whenever the Runway popover is open:

| Shortcut | Action |
| :--- | :--- |
| `⌘R` | Refresh all enabled providers and live active agent counts |
| `⌘,` | Toggle Settings pane open or closed |
| `⌘[` / `⌘]` | Switch between **Usage** and **Stats** tabs |
| `⌘1` / `⌘2` / `⌘3` | Expand or collapse provider cards |
| `Esc` | Return from Settings to Dashboard (or dismiss popover) |
| `⌘Q` | Quit Runway |

Right-clicking any provider card opens a native context menu (`Refresh`, `Copy Card`, `Open Usage Page`, `Expand / Collapse`). Copy actions put a `@2x` PNG of the card(s) on the clipboard, with a plain-text summary as fallback.

### Data Sources & Privacy

All credentials and local logs stay **strictly on your Mac** and are read **read-only**. Runway never sends credentials or telemetry to any third-party service.

| Provider | Primary Live Source | Local History, Projects & Active Agent Detection |
| :--- | :--- | :--- |
| **Antigravity** | Official `agy usage --json` CLI (fallback: `agy -p "/usage" --output-format json`). `agy` exposes no plan/tier, so no plan badge is shown | Bounded 180-day scan of both the desktop (`~/.gemini/antigravity/brain/`) and CLI (`~/.gemini/antigravity-cli/brain/`) conversation stores: per-step `input_tokens` / `output_tokens` / `cache_read_tokens` and models from `transcript.jsonl`, projects from `conversation_summaries.db`; live `agy` CLI processes & recently active brain sessions (`&le; 120s`) |
| **Codex** | `GET https://chatgpt.com/backend-api/wham/usage` via `$CODEX_HOME/auth.json` or `~/.codex/auth.json` (maps `prolite` &rarr; **`Pro (5x)`**) | Bounded 180-day scan of `~/.codex/sessions/**/*.jsonl` (deduplicated per-rollout cumulative `token_count`, session durations, hourly buckets, `session_meta`/`turn_context` `cwd` projects, and last server-reported `rate_limits`); active `codex` / `codex-rs` processes |
| **Claude** | `GET https://api.anthropic.com/api/oauth/usage` via macOS Keychain (`Claude Code-credentials`, read through `/usr/bin/security`) or `~/.claude/.credentials.json` | `~/.claude/stats-cache.json` (`dailyActivity`, `dailyModelTokens`, `hourCounts`, `longestSession`, lifetime `modelUsage`) merged with bounded 180-day scan of `~/.claude/projects/**/*.jsonl` (cache read/write, per-model tokens, hourly activity, and `cwd` projects); active `claude` CLI processes |

When launched as a GUI `.app` bundle (where macOS LaunchServices supplies a minimal `PATH`), Runway automatically searches `~/.local/bin`, `~/.gemini/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, and `/usr/bin`. You can also configure a custom **Antigravity CLI Path** override directly in Settings (`⌘,`).

### Troubleshooting

- **Provider shows "Not signed in"**:
  - **Antigravity**: Run `agy` in Terminal, then click **Check Again** (or set **Antigravity CLI Path** in Settings if installed in a custom directory).
  - **Codex**: Run `codex login` in Terminal. If only `OPENAI_API_KEY` is configured without ChatGPT OAuth tokens, Runway surfaces API Key mode with local session stats.
  - **Claude**: Run `claude` in Terminal to refresh your Claude Code OAuth session.
- **macOS asks for your password on launch (Claude Keychain)**:
  - Runway reads `Claude Code-credentials` through `/usr/bin/security`, the same tool Claude Code uses to store it, so the item's access list already trusts it and no prompt appears, even after rebuilding Runway.
  - The token is cached in memory until it expires. If access is ever denied, Runway remembers that for the session (no prompt loops) and falls back to `~/.claude/.credentials.json` and local Claude logs.
- **Popover only opens on one workspace (AeroSpace / tiling WMs)**: Fixed by using a standard `NSPopover`; update to the latest build.
- **`open` fails with error -600 right after `pkill -x Runway`**: macOS still lists the old instance while it exits, so `open` tries to activate it instead of launching a new one. Run `open` again, or wait for it to exit first: `pkill -x Runway; while pgrep -qx Runway; do sleep 0.1; done; open /Applications/Runway.app`.

<p align="right">(<a href="#readme-top">back to top</a>)</p>

---

## Roadmap

- [x] Native macOS 14+ menu bar app (`NSStatusItem` + `NSPopover`) with zero external dependencies (`Swift 6`)
- [x] Live quota & reset countdowns for Antigravity, Codex (`Pro (5x)` / `Pro (20x)`), and Claude (`Max (20x)`)
- [x] Official full-color bundled provider logos & 3-icon Compact % menu bar mode
- [x] Live running coding agent monitor (`claude`, `codex`, `agy` & active brain sessions)
- [x] Dynamic most-used &rarr; least-used ordering with zero internal scrolling
- [x] Claude Code `/stats` tab (`7D / 30D / 180D / 1Y`, dot-matrix heatmap, longest session, peak hour, cache read/write, fun fact) & one-click `@2x` PNG visual share card
- [ ] Optional macOS notifications when a provider crosses warning/critical thresholds or resets
- [ ] Exportable weekly/monthly usage reports (Markdown / CSV)
- [ ] Homebrew Cask formula for one-command installation

See the [open issues](https://github.com/Nano-AI/runway-macos/issues) for a full list of proposed features and known issues.

<p align="right">(<a href="#readme-top">back to top</a>)</p>

---

## Contributing

Contributions make the open-source macOS developer ecosystem stronger and are always welcome.

1. Fork the Project
2. Create your Feature Branch (`git checkout -b feat/amazing-feature`)
3. Run the full test suite (`make test`) and verify zero Swift 6 warnings
4. Commit your Changes (`git commit -m 'feat: add amazing feature'`)
5. Push to the Branch (`git push origin feat/amazing-feature`)
6. Open a Pull Request

<p align="right">(<a href="#readme-top">back to top</a>)</p>

---

## License

Distributed under the **MIT License**. See [`LICENSE`](LICENSE) for full details.

<p align="right">(<a href="#readme-top">back to top</a>)</p>

---

## Acknowledgments

- [Best-README-Template](https://github.com/othneildrew/Best-README-Template) for the README structure
- [Anthropic Claude Code](https://docs.anthropic.com/en/docs/claude-code) for `/stats` activity visualization inspiration
- [Apple Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos) & SwiftUI for native macOS menu bar design patterns
- [Shields.io](https://shields.io) for README status badges

<p align="right">(<a href="#readme-top">back to top</a>)</p>
