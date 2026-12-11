# Writes fake Claude Code / Codex transcripts with ANSI colors, one per file.
import os, sys
out = sys.argv[1]
os.makedirs(out, exist_ok=True)
DARK = len(sys.argv) > 2
E = "\x1b["
R = E + "0m"
def c(code, s): return f"{E}{code}m{s}{R}"
dim = lambda s: c("2", s)
bold = lambda s: c("1", s)
green = lambda s: c("32", s)
red = lambda s: c("31", s)
orange = lambda s: c("33", s)
blue = lambda s: c("34", s)
W = 70
BAR = "48;2;64;61;65" if DARK else "48;2;236;226;216"
ADD_BG = "48;2;46;66;46" if DARK else "48;2;214;240;222"
DEL_BG = "48;2;78;42;52" if DARK else "48;2;248;216;222"

def prompt_bar(text):
    pad = " " * max(0, W - len(text) - 2)
    return c(BAR, f"❯ {text}{pad}") + "\n\n"
def say(text, color="38;5;245"):
    lines = text.split("\n")
    return c(color, "⏺") + " " + lines[0] + "".join("\n  " + l for l in lines[1:]) + "\n\n"
def tool(name, arg, results=(), color="32"):
    s = c(color, "⏺") + " " + bold(name) + f"({arg})\n"
    for i, r in enumerate(results):
        s += ("  " + dim("⎿") + "  " if i == 0 else "     ") + r + "\n"
    return s + "\n"
def drow(num, sign, text):
    """A diff row as Claude Code draws it: number, sign, text, on a tint."""
    bg, fg = (ADD_BG, "32") if sign == "+" else (DEL_BG, "31")
    body = f"{num:>4} {sign}  {text}"
    return f"{E}{bg}m{E}{fg}m{body[:6]}{E}39m{body[6:].ljust(W - 6)}{R}"

def spinner(verb, secs, toks):
    return orange(f"✶ {verb}…") + " " + dim(f"({secs} · ↓ {toks} tokens)") + "\n\n"
def input_box(footer="⏵⏵ auto mode on (shift+tab to cycle)"):
    line = dim("─" * W)
    # The cursor goes back up to the prompt, after "❯ ".
    return f"{line}\n❯ \n{line}\n  " + orange(footer) + f"{E}2A{E}3G"

def write(name, body):
    with open(os.path.join(out, name), "w") as f:
        f.write(body)

write("rate.txt",
      prompt_bar("Add rate limiting to the login endpoint")
      + say("I'll put a limiter in front of the login route, then add tests.")
      + tool("Read", "src/routes/login.ts", [dim("Read 84 lines")])
      + tool("Update", "src/routes/login.ts", [dim("Added 12 lines, removed 2 lines"),
              drow(3, "+", 'import { rateLimit } from "../middleware/rate-limit";'),
              drow(41, "-", 'router.post("/login", login);'),
              drow(42, "+", 'router.post("/login", rateLimit({ max: 5 }), login);')])
      + tool("Write", "src/middleware/rate-limit.ts", [dim("Wrote 72 lines")])
      + tool("Bash", 'sb run --agent codex "Review the limiter"', [dim("Started owl")])
      + tool("Bash", 'sb run --worktree "Load test the login route"', [dim("Started finch")])
      + say("Two subagents and two helpers are on the rest.")
      + spinner("Actioning", "2m 14s", "5.0k")
      + input_box())

write("audit.txt",
      prompt_bar("Audit the auth module and fix what you find")
      + say("I'll split this up: one agent per area.")
      + tool("Agent", "Read the middleware", [dim("Done (6 tool uses · 12k tokens · 38s)")])
      + tool("Agent", "Find auth routes", [dim('Grep: "requireAuth"')], color="34")
      + tool("Agent", "Write tests", [dim("Bash: npm test -- auth")], color="34")
      + tool("Agent", "Update packages", [dim("Bash: npm update")], color="34")
      + dim("─" * W) + "\n"
      + bold(" Bash command") + "\n\n"
      + "   npm update\n" + dim("   Update packages to their latest allowed versions") + "\n\n"
      + " Do you want to proceed?\n"
      + blue(" ❯ 1. Yes") + "\n"
      + "   2. Yes, and don't ask again for npm update\n"
      + "   3. No\n")

write("finch.txt",
      prompt_bar("Load test the login route")
      + say("I'll hit the route with autocannon and watch the 429s.")
      + tool("Bash", "npx autocannon -c 50 -d 20 localhost:3000/login",
             [dim("Running 20s test @ http://localhost:3000/login"),
              dim("50 connections · 41k requests · 38k 429s")])
      + tool("Bash", 'sb run --agent pi "Try edge cases"', [dim("Started kite")])
      + say("The limiter holds at 5 a minute per IP. kite is trying\nbursts across IPs and a reset mid-window.")
      + spinner("Measuring", "1m 02s", "2.1k")
      + input_box())

write("react.txt",
      prompt_bar("Upgrade the app to React 19")
      + say("Upgraded react, react-dom and the testing library, and fixed\nthe two components that used string refs.")
      + tool("Bash", "npm test", [dim("Tests: 212 passed, 212 total")])
      + tool("Bash", "gh pr create --fill", [dim("https://github.com/acme/storefront/pull/412")])
      + say("Opened #412. CI should pick it up in a minute.", "37")
      + input_box("? for shortcuts"))

write("autofix.txt",
      say("Opened #412. CI should pick it up in a minute.", "37")
      + dim("─" * W) + "\n"
      + c(BAR, "❯ [Switchboard, on its own: try 1 of 3] The checks on pull".ljust(W)) + "\n"
      + c(BAR, "  request #412 failed: test/unit. See why with `gh pr checks".ljust(W)) + "\n"
      + c(BAR, "  412` and `gh run view --log-failed`, fix it, and push.".ljust(W)) + "\n\n"
      + tool("Bash", "gh run view --log-failed", [dim("FAIL src/components/Cart.test.tsx"),
              dim("  ● updates the total · act() warning: an update was not wrapped")])
      + say("The cart test fires a click outside act(). React 19 is strict\nabout that now; I'll wrap it and await the new total.")
      + tool("Update", "src/components/Cart.test.tsx", [dim("Added 3 lines, removed 1 line"),
              drow(24, "-", "  fireEvent.click(add);"),
              drow(24, "+", "  await act(async () => {"),
              drow(25, "+", "    fireEvent.click(add);"),
              drow(26, "+", "  });")])
      + spinner("Fixing", "41s", "1.2k")
      + input_box())

write("search.txt",
      prompt_bar("Find out why product search got slow")
      + tool("Bash", "EXPLAIN ANALYZE … search_products('red shoes')", [dim("Seq Scan on products  (cost=0.00..48211.33) 812 ms")])
      + say("It's a sequential scan: the trigram index was dropped in the\nlast migration. I added it back and the query takes 9 ms.")
      + tool("Write", "db/migrations/0042_products_name_trgm.sql", [dim("Wrote 6 lines")])
      + say("Changes are ready to look at.", "37")
      + input_box("? for shortcuts"))

write("idle.txt", say("Done.", "37") + input_box("? for shortcuts"))
