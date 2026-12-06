// Unit tests for Shared/WakeWords.swift: swiftc Shared/WakeWords.swift tools/wakewords_test/main.swift -o /tmp/ww && /tmp/ww
import Foundation
enum Agent: String { case claude, codex, grok }
var pass = 0, fail = 0
func check(_ name: String, _ ok: Bool) { if ok { pass += 1 } else { fail += 1; print("FAIL:", name) } }
// Grok Bot: ignored entirely (no wake, no hey-prefix routing)
let bot = ["Hey Grok Bot, what is this bridge test?", "hey grok bot what is this bridge test", "Grok Bot, what is this bridge test",
           "Grok bot can you check", "hey grokbot, status?", "Hey Grok but what is this bridge test", "Hey grok bought, what is this",
           "Okay, hey Grok Bot, what's up", "Um, Grok-bot are you there", "Hey Rock Bot, what is this", "hey groq bot test", "Hey, Grok, bot, what is it"]
for t in bot {
    check("isGrokBot \(t)", WakeWords.isGrokBot(t))
    check("wakeMatch nil \(t)", WakeWords.wakeMatch(t) == nil)
    check("heyPrefix nil \(t)", WakeWords.heyPrefix(t) == nil)
}
// Real Grok agent: still works
let grok = [("Hey Grok, check the bot logs", "Check the bot logs"), ("hey grok what is the training status", "What is the training status"),
            ("Hey Grok. Run the tests", "Run the tests"), ("hey grok, the robot arm is fine", "The robot arm is fine")]
for (t, rest) in grok {
    check("not GrokBot \(t)", !WakeWords.isGrokBot(t))
    let m = WakeWords.wakeMatch(t)
    check("wake grok \(t)", m?.0 == .grok && m?.1 == rest)
    check("hey grok \(t)", WakeWords.heyPrefix(t)?.0 == .grok)
}
// Others unaffected; "bot" later in a sentence is not Grok Bot
check("claude", WakeWords.wakeMatch("Hey Claude, ask Grok Bot later")?.0 == .claude)
check("codex", WakeWords.wakeMatch("hey codex run it")?.0 == .codex)
check("late mention", !WakeWords.isGrokBot("Hey Claude, can you tell me whether the grok bot integration works"))
check("no wake", WakeWords.wakeMatch("what is this bridge test") == nil)
// 2026-10-28 iPhone wake: a bare agent name never wakes; greeting + name does; primed second pass only for a greeting + <=3 words
for t in ["Claude", "Claude, what is the status", "Codex run the tests", "Grok open the file", "Cloud", "is the cloud down"] { check("bare no wake \(t)", WakeWords.wakeMatch(t) == nil && !WakeWords.startsWithGreeting(t)) }
for (t, a) in [("Yo Claude", Agent.claude), ("Hello, Codex!", .codex), ("Hey Claude", .claude), ("hey, groc", .grok)] { check("greeting wake \(t)", WakeWords.wakeMatch(t)?.0 == a) }
for t in ["Hey Cortex", "Hey, Kodak!", "hey", "Hi there"] { check("candidate \(t)", WakeWords.startsWithGreeting(t)) }
for t in ["Hey Claude can you do this for me", "what is up", "Here is the case.", ""] { check("not candidate \(t)", !WakeWords.startsWithGreeting(t)) }
print("WakeWords tests: \(pass) passed, \(fail) failed")
if fail > 0 { exit(1) }
