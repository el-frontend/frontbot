# Frontbot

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
| Node.js / TypeScript sidecar | Claude and Codex runtimes, plus the reliability evaluation module |
| JSON-RPC | Communication between the native app and sidecar |
| SQLite and files | Local persistence on the Mac |

Local storage does not mean offline inference: agent requests may use the configured model provider. Publishing requires a human's final action, and filesystem and network permissions are controlled separately.

## Requirements

- macOS 15 or later on Apple Silicon.
- An [Anthropic API key](https://console.anthropic.com/settings/keys), or Claude Code signed in on the same Mac for personal use.
- To build: Xcode command line tools (Swift 6) and Node.js 22.18.0 or later.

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
(cd app && FRONTBOT_NODE=$(command -v node) swift test < /dev/null)
```

- `app/` — the native app: `FrontbotApp` (SwiftUI UI) and `FrontbotCore` (storage, rules, scheduling, agent client).
- `agent/` — the Node sidecar that runs the agents and talks to the app over JSON-RPC.
- `app/Localization/en/` — English translations. Spanish strings in the code are the keys.
- `docs/superpowers/` — design specs and implementation plans.

### Agent Reliability · Future AGI Hacks

Frontbot already had research tools, brand guides, memory, drafts and manual publication. The hackathon adds a research, verification and drafting workflow, real Future AGI checks, draft version history and opt-in OpenTelemetry traces. In **Calendar → Agent Reliability**, select a brand and run the IANA demo. It uses a saved public source and a synthetic research finding, and works without API keys. Open the Evidence Inspector to see why a real source URL did not support the incorrect claim. Edit and re-evaluate the saved draft before approving it.

Live research accepts up to three public HTTPS sources containing UTF-8 text. It uses the configured Anthropic API key only when you authorize sending the topic and downloaded source text. Sharing the brand guide is a separate choice. The content agent selects and orders supported claims. Frontbot renders the claim text and applies any literal brand exclusions you enter. Free-form text you add needs a new verification. Approval remains a native action and publishing still takes your click in the browser.

Omega runs `research → verify → draft` and saves a checkpoint after each stage. To reproduce a process crash and two concurrent resumptions offline, run `npm test --prefix agent -- test/research-recovery.test.ts` after installation. See [recovery, idempotency and changes since December 15](docs/reliability/resumable-research.md).

With Node.js 22.18 or newer (the release build uses Node.js 24), replay the dataset from the repository root:

```bash
npm ci --prefix agent
npm run --silent --prefix agent eval:reliability
npm run --silent --prefix agent eval:reliability-demo
```

After installation both commands work offline without API keys or a model. The first compares fixtures with and without evaluation. The second exercises the same JSON-RPC methods used by the native app and collects local spans for the synthetic run. Future AGI `LocalEvaluator` runs the schema, excerpt, structured-value, brand and behavior checks locally. The app retains opted-in trace metadata with the evaluation and offers a copy action. Hosted Future AGI evaluation and external trace export are unavailable in this build.

See the [architecture and audit](docs/reliability/architecture.md), [dataset](agent/evals/reliability-dataset.json), [recorded results](docs/reliability/replay-results.json), [recorded trace](docs/reliability/demo-trace.json) and [demo script](docs/reliability/demo.md).

### Demo data

`FRONTBOT_DATA_DIR` points the app at another data folder, and `FrontbotDemoSeed` fills an empty one with sample brands, posts, agents, memory and a lab topic:

```bash
cd app && FRONTBOT_DATA_DIR=/tmp/frontbot-demo swift run FrontbotDemoSeed
FRONTBOT_DATA_DIR=/tmp/frontbot-demo ../build/Frontbot.app/Contents/MacOS/Frontbot -AppleLanguages "(en)"
```

## Credits

Parts of Frontbot are based on [coucou](https://github.com/Louis-CFM/coucou) (MIT). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
