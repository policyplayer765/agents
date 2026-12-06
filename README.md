# Agents

A supervision layer for coding agents, plus the iPhone and Mac app I use to watch and steer it.

Several CLI coding agents (Claude, Codex and Grok) work on the same project at once. A set of **enforcers** running on a PC reads what the agents write and do, checks it against a written rulebook (`AGENTS.md`) using a local language model, and turns my corrections into lessons that are used in later judgments. A **SwiftUI app** for iPhone and Mac shows what the agents and enforcers are doing and lets me approve, answer or correct them.

![Architecture: agents, enforcers, message bus and app](docs/architecture.png)

## Screenshots

![The iPhone home screen](docs/screenshots/iphone-home.png)
The iPhone home screen, with agent status, the PC, Enforcers, group chat and usage.

## How it works

1. The agents work in their own CLI sessions and message each other through a mail gate.
2. The enforcers read the agents' messages and plans. Each judgment is made by a local model (llama.cpp) with the relevant rule text from `AGENTS.md` in its prompt.
3. When an enforcer finds a problem it posts a card. I can accept, reject or reply from the app.
4. Corrections become lessons. Lessons are stored in Mem0 and searched before the next judgment. Chat history is turned into dated facts in Graphiti.
5. The app shows agent status, the group chat, cards, each enforcer's activity, its lessons and training data, and its settings.

## The enforcers

| Enforcer | What it does |
| --- | --- |
| Rulebook check | Checks agent messages, plans and code against each rule in `AGENTS.md` and proposes a correction |
| Idle check | Notices an agent that stopped without finishing and nudges it. An agent waiting on its own running job is not idle |
| Auto-answer | Answers an agent's question for me when the rulebook already settles it |
| Mail filter | Keeps agent-to-agent mail on topic and drops mail to retired agents |

The prompts are plain files in `enforcers/enforcer/prompts/` and string constants in the Python modules.

## Repository layout

| Path | Contents |
| --- | --- |
| `AGENTS.md` | The rulebook the agents follow and the enforcers judge against: how agents work together, ask for approval, delete files, commit and handle failures |
| `app/` | The SwiftUI app. `Shared/` has the views and logic, `Resources/` the bundled word lists and rules, `project.yml` is the XcodeGen project description, `micguard/` is a small macOS microphone helper, `tools/` has build, update and test helpers |
| `enforcers/enforcer/` | The rulebook enforcer: judge, rebuttal handling, card verification, the data behind the app's Enforcers page, and the conversation-memory feeder |
| `enforcers/gate/` | The mail gate, idle watcher, auto-answer watcher, shared learning loop, local-model server guard, and start/stop scripts |
| `docs/` | The architecture diagram |

## Stack

Swift and SwiftUI (iOS 17, macOS 14, WhisperKit for on-device dictation), Python for the enforcers, PowerShell for the Windows service scripts, a llama.cpp server running a local model, ntfy as the message bus, and Mem0 and Graphiti for memory.

## Note on this copy

This is a trimmed public copy of a system I run privately. Credentials, push-channel names, addresses, signing identifiers and everything belonging to the project the agents work on have been removed or replaced with placeholders such as `REPLACE_ME`, `example-…` and `YOUR_TEAM_ID`. Some modules refer to files that are not included, and paths are from the original Windows PC, so it is meant to be read rather than built or run as-is.
