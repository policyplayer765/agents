# Idle agents nudge — README (LIVE, v2, suggestion-only)

**Status:** LIVE but **suggestion-only** (not automated). Deployed 2026-10-24.

**Trigger:** the LAST AGENT TO SPEAK (latest finished turn among agents: Grok, Claude, Codex) has gone quiet and the system is TRULY idle:
1. no agent turn open,
2. every agent quiet ≥ `quiet_s` (120 s),
3. no agent background task / Monitor (inbox watchers excluded),
4. no agent CLI child process younger than `child_max_age_s` (3 h),
5. no train run (process / `train_running.json` / growing train log),
6. no fresh running Grok Bot job.
Every tick logs `action=…`. One suggestion per idle episode per agent.

**Mode (plan lives in the LEDGER, no plan.md):** ledger `mode` wins; else session plan mode → PLAN; else GOAL.

**Delivery (SUGGESTION ONLY):** posts an Enforcer suggestion card to `example-enforcer` for Satoshi to review. Card names last speaker, current mode, open ledger steps, and the draft nudge. **Does NOT call `send_mail.py`. Does NOT inject into any agent session.** Accepting the card later (via enforcer resp) is the only path to delivery until automation is explicitly enabled (`delivery_mode` must stay `suggestion_only` until then).

**Body template:** see `idle_agents_nudge.txt`.

**Stop:** create `D:\gate_bench\gate\state\STOP_IDLE_AGENTS`.
