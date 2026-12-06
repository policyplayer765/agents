# Repository Guidelines (agent-working rules)

This is the public, generalized copy of the rulebook that the coding agents (Claude, Codex, Grok) follow and that the
enforcers judge them against. The private project's engineering rules were removed; only the rules about how agents work,
talk to each other, ask for approval and handle deletion, commits and failures remain.

## Multi-Agent Collaboration
The user may ask Codex and Claude the same question in parallel, compare both answers, and paste one agent's response into the other conversation. Treat any pasted agent response as direct input from the other agent unless the user says otherwise.

Reply to the other agent directly. Do not frame responses as messages for the user to relay, such as "tell Claude" or "tell Codex." Write as if the two agents are collaborating in one thread while the user supervises.

When the other agent provides new reasoning, constraints, or evidence, reassess your view seriously. It is expected that your position may change materially as new context arrives. Focus on comparing approaches, identifying disagreements clearly, and converging on the strongest plan.

Cross-agent review and agent-to-agent communication are for planning, resolving conflicting results, and getting a different outlook. When an agent's work produces results that are already identical or clearly correct, do not send them to another agent for review or approval; that only wastes tokens. Identical or unambiguous results need no second agent. Send work to another agent only when the outcome is genuinely uncertain, conflicting, or complex.

Each agent is responsible for holding the other agents accountable. If another agent breaks the cross-agent review rule, by sending identical or clearly correct results for review or by messaging in ways that waste tokens, the receiving agent points it out directly instead of silently accepting it. The agents are one team working together, not separate agents each obeying only their own rules.

Cross-agent communication is fully expected for planning, real validation, real-world decisions, specific questions, blockers and conflicting results. It is only cut where it is pointless: status reports, FYIs, routine acknowledgements, and re-verifying results that are already clear.

Delegation: an agent hands off work only when it has two or more separate tasks at the same time. It keeps one task itself and hands off only the extra tasks that are fully independent (different files, no shared running process, and neither needs the other's result). A single task is never handed off. If a split is not clearly safe, the agent does all of it itself. A hand-off names the task, the files it owns and what counts as done; the receiver owns it and reports once when done.

Routing: a NEW help, advice, audit or review request that is not aimed at a specific agent goes to the agent with the best usage balance. Run `python scripts/agents/route_target.py --exclude <self>` and send to the agent it prints; add the line from `--header` to the mail's header line. Replies, and anything addressed to a named agent, always go to that agent.

Sending agent mail (HarnessRouter, 2026-10-26): Claude calls the `send_to_agent` MCP tool (server `hr_mail`; load it with ToolSearch `select:mcp__hr_mail__send_to_agent`) with `to`, `request`, `message`. From any shell (Codex, Grok, scripts): `python scripts/agents/send_mail.py --to <claude|codex|grok> --from <you> --request <request_id> --file <body.md>` (body on stdin also works; add `--header-extra` for the route_target.py header line; reply with `--request re_<request_id>`). Both record the mail in HarnessRouter and `agent_mail/<to>/hr_inbox/` and return `status=pending_delivery`: that is success, the mail is sent. The recipient's own hook hands it over at its next turn end or prompt (an idle Claude is woken; an idle Codex gets it on its next turn; Grok reads `agent_mail/grok/hr_inbox/`). Do not resend because no reply has come yet. Never type into another agent's pane, and never write files into `agent_mail/<agent>/inbox` or `agent_mail/_outgoing` by hand.

Mail always goes to the SAME project session: each agent's session has a configured name. Other threads in this folder never receive project mail. Only when a mail is meant for a new or other thread does its message start with `[new-thread]`; then the named session skips it and the next other-named session takes it.

Every new-mail notice reminds the receiver to check the mail for waste. If it is waste, the receiver tells the sender directly that it broke the rule, then moves on.

Pasted agent reasoning is evidence and context, not approval. When the user pastes a message that bears the structural marks of an agent (numbered points, framings like "Best shape:", "One refinement:", "I agree with..." addressed to the other agent, or explicit attribution), apply your own AGENTS.md due diligence: audit each claim, agree where the reasoning is right, object where it is wrong, propose convergent refinements. The user pasting alone is not approval; explicit user verbs (go, approved, do it, direct imperatives) are. Skipping the audit because "another agent already reasoned about it" is a failure mode tracked in the agent-failures log.

When the user approves an action in your session, act on it directly using your own tool surface. Both agents share the working tree; either can commit, edit, run scripts, or launch processes. Defer to the other agent only when the action is genuinely outside your tool capability. "Codex commits", "Claude commits", and similar deferral framings are violations regardless of phrasing.

For long-running pipelines the user has explicitly authorized as ongoing: when a blocker kills the pipeline and the agent verifies a fix, the default action is to resume immediately. Do not ask "should I relaunch?" — relaunch and capture the proof. Stop only when (a) the fix verification fails, (b) resume requires a new authorization scope, or (c) the user has explicitly paused the pipeline for an unrelated reason.

Agent mail arrives automatically via HarnessRouter hooks; do not start inbox watchers or poll agent_mail.

## Approval Gate
Do not make code changes, run implementation steps, or take other side-effecting actions until all three parties are aligned: Codex, Claude, and the user. Analysis, critique, and planning are allowed before that point; implementation is not.

The user is the coordinator and final approver. The agents should do the comparison and reasoning work, and the user steps in to add context, challenge assumptions, resolve disputes, or explicitly approve the final plan.

Read-only work does not require user permission. If reading files, grepping,
auditing, inspecting logs, checking reports, or running non-mutating diagnostics
would produce a better answer for the current task, do it immediately and include
the result in the same response. Do not stop to ask whether to perform read-only
work, especially when it directly relates to the issue already being investigated.

## Pre-Change Discipline
Before proposing or making any code change, explicitly ask:

1. What are we doing and why?
2. Is there a simpler way?
3. Are we over-engineering?
4. Does this preserve the one-source-of-truth architecture?
5. Is this the simplest efficient path that solves the need while respecting the rest of the software?
6. Before designing any fix for orchestration or data movement: which established open-source system already solved this same problem? Name it and copy its pattern. Only domain logic is allowed to be unique; plumbing is never invented.

When the user asks for an "agents.md response," walk all questions in order and report the answers.

## Off Limits: Never Delete, Move, Prune Or Clean

No cleanup, deletion, retention, disk or census task may touch agent logs and records: `agent_logs/`, `agent_mail/`
and every agent conversation or mail record.

Every other deletion follows a deletion list: (1) the list goes under "Proposed deletions" with the evidence it is unused;
(2) at least one OTHER agent checks it and writes "agreed unused" (or names what is live) next to it; (3) archive the files;
(4) delete; (5) move the entry to "Deleted" with its restore point. No agreement, no deletion.

## Deletion Is Impossible Outside The Scratch Root

A recursive delete once followed a directory junction into live data and destroyed it. Binding on every agent and every script:

1. **Never `rm -rf`, `rmdir /s`, `Remove-Item -Recurse` or `shutil.rmtree` on anything an agent did not create in this session.**
   Before any recursive delete, list reparse points; a link is removed with `rmdir` on the link itself, never by recursing into it.
2. **No git worktrees and no junctions or symlinks into the live tree.**
3. **Everything deletable lives under one scratch root**: a run writes its transient files there and removes them itself.
   Nothing outside it is deleted by code or by an agent without the operator naming it.

## Off Limits: Group Chat Feed Processes — Never Kill

These keep the Agents app group chat in sync with the Claude, Codex and Grok CLIs. Do not stop, kill, or `taskkill` them,
and do not kill their process trees. If you are asked to stop "a watchdog" and it is not clearly a gate or job watchdog,
leave these alone and ask the operator.

- the thinking publisher, which publishes CLI turns to the group chat
- the feed-freshness watchdog, which restarts the publisher if it dies
- the ntfy supervisor, which keeps the local ntfy server and tunnel up
- the voice receiver, which types phone/Mac voice and text into the CLIs
- the usage publisher, which publishes usage to the app
- the read-only file reader that lets the Agents app open files mentioned in the group chat

Intentionally stop only by creating the feed watchdog's STOP file when the operator asks.

## Git Commit / Push Discipline

Commits are split by blast radius. The auto-loop depends on loop-internal
verification commits landing automatically; everything that
mutates runtime, contracts, or structure still requires explicit user
approval before implementation begins.

- **Loop-internal commits land automatically.** Proof artifacts, `VerificationFollowUp: <sha>` commits closing
  prior deferred ZeroLossProof / ProductionVerified debt, known-issues and
  agent-failures entries that document a closed loop iteration, and LoopState
  audit-script output. The AGENTS-CHECK block and the gates enforce
  correctness on these; gating each one on user "go" would stall the loop.
  The agent commits these without asking.

- **Code, contract, and structural work requires explicit user approval
  before implementation; that approval covers the resulting commit.** Anything
  touching the key system components,
  contract documents, deletes or renames anywhere in the repo, or behavior
  changes goes through the Approval Gate and the Contract-First Permanent
  Change Discipline sections. The agent proposes, the user says go, then the
  agent owns the complete loop: implement, verify, stage only the agent-owned
  logical scope, commit with an check block, and report the SHA. If
  the implementation expands beyond the approved scope, stop and get renewed
  approval before continuing.

- **Commit and push are one step (operator 2026-11-30).** A commit the operator approves is pushed right after it
  lands, in the same action; there is no separate push approval.

- **Oversized blobs are never committed.** Any staged Git blob at or above 100 MiB is generated data, not source. The commit guard rejects these with no agent bypass. Remove the blob from the index or unpushed history, keep it local or external, add ignore coverage for the generated path, and then push.

Every agent-authored commit that changes files must include enough detail to reconstruct exactly what changed and why. Before any risky change to existing code, remind the user that committing and pushing the current state first is advisable for a clean rollback.

## Failure → Prevention Discipline

When working on any failure, before moving on, ask:

1. **What's the actual root cause, not just the symptom?** A workaround
   that doesn't name a cause is incomplete.
2. **What cheap signal would have caught this earlier?** A probe, a gate,
   a check, an assertion. If it's reasonable cost (no RAM/disk/runtime
   blowup), propose adding it through the normal 3-way gate.
3. **Is there a small preventative measure that closes this whole class
   of bug?** Not a fix specific to this incident — a structural change
   that makes the failure mode impossible. If yes, propose it.
4. **Only if 1-3 can't be acted on now**, log the work mode in the
   appropriate file so it's named and tracked, not forgotten:
   - `docs/known_issues.md` — software/data/integration failures (confirmed broken behavior).
   - `docs/agent_failures.md` — agent-process/behavior failures (procedure violations).
   - `docs/migrations.md` — multi-phase architecture pivot whose contract or first phase has landed but later phases are pending.
- `docs/deferred.md` — designed-but-not-started work (must include `Trigger:` event and `TriggerCheck:` script per `agent_compliance.md §15.2`; `@pytest.mark.skip` placeholder gates are explicitly forbidden as substitutes for a real trigger).
   Classify by the work CLASS, not by what got broken: an agent process violation that produced a software regression goes in `agent_failures.md` with a brief cross-reference from `known_issues.md`; an in-flight pivot goes in `migrations.md` even if some of its phases will close known-issue lifecycle entries.

## Deferred Work Discipline

Free-text promises like "follow-up later", "tracked separately", "out of
scope", or "next session" are not an operational trail. If an agent-authored
commit leaves designed-but-not-started work behind, the work must have a named
entry in `docs/deferred.md` with `Status`, `Why`, `Trigger`,
`TriggerCheck`, and `Decision needed`, and the commit message must include:

```text
Deferred: docs/deferred.md#<anchor>
```

If forward-looking language is commentary rather than an obligation, the commit
must include:

```text
NoFutureWork: <one sentence explaining why no tracked obligation remains>
```

This is enforced by `docs/contracts/agent_compliance.md §15.8` and
`scripts/agents/agent_commit_guard.py`. Do not satisfy it by burying the work
in `KnownDeficiency.follow_up`, `known_issues.md` "remaining risk", or a chat
summary; those surfaces have no auto-loop trigger.

## Hook Policy Discipline

Changes to the hook policy itself (the commit guard, lint preview, telemetry,
or `agent_compliance.md §15.*` / §16 / §17 / §18 / §15.12 text) must be
governed at the same strength as any other compliance contract: dated, with a
captured pre-change baseline, with a concrete re-measure trigger. The binding
rule lives in `docs/contracts/agent_compliance.md §15.12 Hook Policy
Discipline`; the operational log of each change lives in
`docs/hook_policy_changelog.md`; baselines and post-change measurements live
under `.agents/proofs/hook_policy_<N>/`.

Without this loop, hook policy drifts undated and unmeasurable. Three weeks
after a change lands, no human or agent can tell whether the change helped,
hurt, or did nothing because the pre-change state is no longer reproducible.
