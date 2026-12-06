# Frontbot

[Releases](https://github.com/el-frontend/frontbot/releases) · [Development guide](AGENTS.md)

A team of AI agents that lives on your Mac. Frontbot writes and organizes social media content for your brands, researches topics and business ideas, and helps with your daily tasks. Nothing is published without your click.

[![Watch the Frontbot presentation video](docs/media/frontbot-presentation.jpg)](docs/media/frontbot-presentation.mp4)

▶ [Watch the presentation (1:30, MP4)](docs/media/frontbot-presentation.mp4)

## What it does

- **Chat with your agents.** Ask for posts, research or reminders like you would a teammate. Answers come in Markdown, and you can queue messages while an agent is working.
- **Brands.** Each brand has a brand guide (voice, topics, audience) and its own images. Agents read it before writing.
- **Posts and calendar.** Drafts for Instagram and LinkedIn land in a weekly or monthly calendar. You review and approve every post.
- **Assisted publishing.** Once a post is approved, Frontbot opens the network in your browser with the text and images ready. You make the final click.
- **Specialist agents.** Create your own agents, each with its instructions, model and skills.
- **Lab.** Agents study a topic on their own in bounded sessions, write down the evidence in a notebook and propose a new skill (or a better version of one) when something works. Nothing changes until you approve it.
- **Memory.** Agents remember what they learn about you. You can see every note and delete any of them.
- **Safety.** Agents only work in the folders you choose, only connect to the network sites you allow, and ask before writing a file. Skill scripts run in a sandbox and need your approval.
- **Ideas and scheduled tasks.** Business opportunities researched with sources and a score, and recurring tasks (every day, every week, every few minutes) that run while Frontbot is open.
- **Always at hand.** A panel in the notch with ⌥⌘ Space, and voice dictation in the chat.

Everything is stored locally on your Mac (SQLite plus files). The app is available in Spanish and English and follows the language of your Mac.

## Architecture

Frontbot separates the native desktop experience from agent execution.

| Layer | Responsibility |
| --- | --- |
| SwiftUI / FrontbotApp | Desktop interface, chat and approval workflows |
| FrontbotCore | Local storage, scheduling, rules and agent client |
| Node.js / TypeScript sidecar | Agent execution through Claude Agent SDK and Codex runtimes |
| JSON-RPC | Communication between the native app and sidecar |
| SQLite and files | Local persistence on the Mac |

Local storage does not mean offline inference: agent requests may use the configured model provider. Publishing requires a human's final action, and filesystem and network permissions are controlled separately.

## Requirements

- macOS 15 or later on Apple Silicon.
- A configured agent runtime: Claude Agent SDK (Anthropic API key or supported Claude Code session), or Codex (API key or ChatGPT session via the Codex app server).
- To build: Xcode command line tools (Swift 6) and Node.js.

## Agent runtime and trust boundaries

The sidecar selects a runtime for each run. Codex session execution uses an isolated `CODEX_HOME`; secrets are stored in the macOS Keychain. Tool access is restricted by run mode, and user approval is enforced by the native app for sensitive actions. The browser guard limits interaction with social networks and other sensitive sites. See [AGENTS.md](AGENTS.md) for the runtime rules and test fixtures.

## Build and run

```bash
./scripts/build-app.sh        # builds build/Frontbot.app (release, ad-hoc signed)
open build/Frontbot.app
```

To distribute it, sign and notarize with a Developer ID certificate:

```bash
DEVELOPER_ID="Developer ID Application: Name (TEAMID)" NOTARY_PROFILE=frontbot ./scripts/build-app.sh
```

The script explains how to create the notarization profile, and writes `build/Frontbot.zip`.

## Development

Run these commands independently from the repository root.

```bash
(cd agent && npm ci && npm test && npm run typecheck && npm run build)
(cd app && swift build)
(cd app && FRONTBOT_NODE=$(which node) swift test < /dev/null)
```

- `app/` — the native app: `FrontbotApp` (SwiftUI UI) and `FrontbotCore` (storage, rules, scheduling, agent client).
- `agent/` — the Node sidecar that runs Claude and Codex agents, talking to the app over JSON-RPC.
- `app/Localization/en/` — English translations. Spanish strings in the code are the keys.
- `docs/superpowers/` — design specs and implementation plans.

The sidecar must be built before Swift integration tests. The [release workflow](.github/workflows/release.yml) tests the sidecar, builds the app and runs its self-check on macOS. Check [release artifacts](https://github.com/el-frontend/frontbot/releases) for available builds and installation notes.

### Demo data

`FRONTBOT_DATA_DIR` points the app at another data folder, and `FrontbotDemoSeed` fills an empty one with sample brands, posts, agents, memory and a lab topic:

```bash
cd app && FRONTBOT_DATA_DIR=/tmp/frontbot-demo swift run FrontbotDemoSeed
FRONTBOT_DATA_DIR=/tmp/frontbot-demo ../build/Frontbot.app/Contents/MacOS/Frontbot -AppleLanguages "(en)"
```

## Credits

Parts of Frontbot are based on [coucou](https://github.com/Louis-CFM/coucou) (MIT). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
