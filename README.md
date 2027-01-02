## This fork

This fork exists because the single-file version is small enough to read end to end before you run it: one loop, one tool, one endpoint, no filesystem access it didn't get from you. It is still `eval` on your host — see the warning below — and it applies to this file only. **Do not run the [`hocwp`](../../tree/hocwp) branch this way.** That branch drives the Claude Code CLI with `--permission-mode bypassPermissions`, mounts your source tree read-write and keeps live API credentials in its environment; outside the container there is nothing left between it and your home directory. It ships `./build.sh` and `./run.sh` for that reason, and has no supported bare-metal path.

## The `hocwp` branch

[`hocwp`](../../tree/hocwp) branch grows this ~100-line demo into a working agent: interchangeable backends behind one `(run ...)` — OpenRouter, the Anthropic API, Gemini, DeepSeek, Mistral, Thaura, Ollama, OpenAI, and the Claude Code CLI — each with its own memory, plus REPL tooling (prompt editing, live tool traces, usage and cost reporting, skills).
Where `main` is the idea stripped to its essentials, `hocwp` is the version used daily, and it trades the demo's restraint for reach: `bypassPermissions`, mounted host sources, real credentials in the environment.
It is container-only as a result — `./build.sh` then `./run.sh`, never on your host; pair it with [home-docker](https://github.com/pbrochard/home-docker) to give it a disposable `$HOME` of its own.

## Reaching services on the host (e.g. Ollama)

`run.sh` puts the container on its own isolated Docker network (`lisp-agent-net`) with no route to the host, so `127.0.0.1:<port>` inside the container is the container itself, never your machine. `run.sh` also adds `--add-host=host.docker.internal:host-gateway`, and `ollama-bridge.js` (started by `agent-run.sh`, same pattern as `skills/mongo/scripts/mongo-bridge.js`) relays a local port to that address so `agent-ollama.lisp` can keep calling `http://localhost:11434` unchanged.

That only solves reachability from the container's side. The host service itself must also accept connections that arrive over the Docker bridge rather than loopback — a server bound to `127.0.0.1` only answers traffic that arrives via `127.0.0.1`. For Ollama run via systemd, a `systemctl edit ollama` override such as:

```
[Service]
Environment="OLLAMA_HOST=172.17.0.1:11434"
```

makes it reachable (`172.17.0.1` is the default Docker bridge gateway on Linux; confirm yours with `docker network inspect bridge`). `OLLAMA_HOST=0.0.0.0:11434` also works, at the cost of accepting connections from anything else that can reach the host, not just Docker.

## Several sessions at once

`./run.sh` starts the main session, `./run.sh NAME` one more session named NAME beside it, and `-e ENTRYPOINT` replaces the REPL with another entry point, e.g. `./run.sh -e /bin/bash`. Each session has its own container, keyproxy and network, its own data directory (session.md, the claudecode session id) and its own clipboard directory, so starting or leaving one never touches another: the main session keeps the plain names (`lisp-agent`, `data/`, `clipboard/`), a named one adds `-NAME` to them (`lisp-agent-NAME`, `data-NAME/`, `clipboard-NAME/`). On exit, a session's data directory is moved to `data-history/`, as `data-DATE/` (`data-NAME-DATE/`), and the symlink `last-data` (`last-data-NAME`) is pointed to it. `./run.sh -r` (`--resume`) moves that directory back to `data/` (`data-NAME/`), so the session goes on with the session.md and claudecode session id it left; on exit it is moved to `data-history/` again under the new date. It refuses when there is no `last-data` link or when `data/` is not empty. `./run.sh -r OLD --as NEW` renames a stopped session while resuming it: OLD's last data goes to `data-NEW/` and the conversation id it published for `(cc:fork "OLD")` to `NEW`, so it runs on as NEW; it refuses while OLD or NEW is running, or when NEW already has a `last-data-NEW` link or a published conversation. Its past prompt headers in session.md keep `[OLD]`. All of them share `home/`: `~/.claude` with its CLAUDE.md, memory and transcripts, and `~/src`. `./follow-claude-tools.sh NAME` follows the tool trace of a named session's current agent (`data*/current-log`, a link to `claudecode-tools.md` under claudecode and to `session.md` under the others), the prompt headers in its session.md show `[NAME]`, and its terminal title is `lisp-agent-NAME`, or, inside tmux, its pane and window are both named `ai-NAME` (`ai-main` for the main session) until it exits, and a second, detached window `ai-NAME-tools`, numbered 10 more than it (right after it when that number is taken), follows its tool trace with `./follow-claude-tools.sh NAME` and is closed when it exits. A NAME that has never run here (no `data-NAME/` and none in `data-history/`) is asked for confirmation first, with the known names listed, so a typo (`thrid` for `third`) doesn't silently start a new session.

To share work between sessions:

- `(handoff "topic")` has the current agent write where its work stands to `~/src/claude-files/handoffs/topic.md`; in the other session, `(pickup "topic")` takes it over, and `(pickup)` lists the notes.
- `(cc:fork "NAME")` makes the next run of this session continue a copy of session NAME's conversation (`"main"` for the main session, or a session id), through the CLI's `--fork-session`, without touching NAME's conversation. `(cc:sessions)` lists the conversation each session resumes.

Each session writes what its agent is doing to its `data*/status`. `./agent-status.sh` prints the status of every running session on one line, the main session's as is and a named one's with its name inside the brackets, e.g. `[AI:claudecode:opus] [second:AI:mistral:large thinking...]`; a session that has exited no longer shows, since `run.sh` moves its data directory to `data-history/`. `(purpose "Work on KPI")`, or `(pu "KPI")` for short, adds what the session works on to its status, `[AI:claudecode:opus:Work on KPI]`; `(purpose "")` clears it and `(purpose)` returns it. It is kept in the session's `data*/purpose`, so it survives a reload and comes back with `./run.sh -r`.

Under that first line, the only one `agent-status.sh` shows, the status file keeps the working directory, the model and the effort, one per line. `(recall-session-status)` puts the session back on them: after `./run.sh -r`, and also in a new session, since `run.sh` then copies the `status` and `agent` files this name was last left with into its empty data directory, without the conversation. Call it from your `~/startup.lisp` (`home/startup.lisp`); it returns `NIL` when there is nothing to recall, so a name that never ran can get your defaults instead:

```lisp
(unless (common:recall-session-status)
  (cc:model 1)
  (cc:effort 3)
  (common:cd "~/src"))
```

To show the status in a dwm or sway status bar, call it from the bar's script (adapt the path to your checkout):

```sh
LISP_AGENT_STATUS=$(~/src/lisp-agent/agent-status.sh)
```

An option colors each session's status, green when idle and orange while it is thinking:

- `--pango` wraps it in `<span foreground='#...'>`, for swaybar with `pango_markup enabled` in its `bar` block (or an i3bar JSON block with `"markup": "pango"`);
- `--status2d` wraps it in `^c#...^` and `^d^`, for dwm with the status2d patch.

`AGENT_STATUS_IDLE_COLOR` and `AGENT_STATUS_THINKING_COLOR` override the colors, e.g. `AGENT_STATUS_THINKING_COLOR='#ff5555' agent-status.sh --pango`.

Two sessions must not work in the same git checkout: give the second one a `git worktree`. The agent only follows that if it is told, so add this to your `~/.claude/CLAUDE.md`, inside the shared `home/` (adapt `~/src` to where your repos live):

```markdown
## Several lisp-agent sessions at once: one checkout each

The user can run several lisp-agent sessions at the same time (`run.sh NAME`). They
share this home, so `~/src`, `~/.claude` and its memory, while each keeps its own
`/agent/data`. `$AGENT_SESSION_NAME` names the session you run in (`main` for the main one).

Two sessions must never work in the same git checkout: their edits, index and branch
switches would collide. When a task needs a repo that another session is already working
in, work in a worktree of it, `git worktree add ~/src/worktrees/<repo>-<topic> <branch>`
(`-b <branch>` for a new one), never by switching the branch of the shared checkout. Adding
a worktree leaves the other checkout untouched, so it needs no confirmation; removing one
(`git worktree remove`) is a deletion and does. A new worktree has no `node_modules` or
untracked config (`.env`…): install or copy what the task needs.

If you can't tell whether another session uses a checkout, and it has uncommitted changes
you didn't make in this task, ask before editing there.

The other session may write to the shared memory while you run, and `MEMORY.md` is only
read when a session starts: read it again when the user mentions something the other
session learned.
```

Claude Code keeps its auto-memory in a folder per project under `~/.claude/projects/`. If a worktree gets a folder of its own there and you want it to share the memory of the repo it comes from, replace that folder's `memory` with a symlink to the repo's, and add a line saying so to the block above.

# lisp-agent

> "LISP is the language for AI." — my professor, circa 2000

He was right. He was just 25 years early.

This is a complete AI agent in about 100 lines of Common Lisp. Recursive agent loop, one tool (the Lisp REPL itself), and persistent memory in 20 lines. It talks to any model on [OpenRouter](https://openrouter.ai).

No framework. No state machine. No vector database. Just `eval`, `append`, and recursion.

## The whole agent

```lisp
(defun agent-loop (messages)
  (let* ((message (ref (call-model messages) "choices" 0 "message"))
         (tool-calls (gethash "tool_calls" message)))
    (if (and tool-calls (plusp (length tool-calls)))
        (agent-loop (append messages
                            (list message)
                            (map 'list #'execute tool-calls)))
        (append messages (list message)))))
```

Base case: the model answers in words. Recursive case: it asks for tools, we run them and recur with the enriched history. The agent's state is just the argument being folded through the recursion.

## The only tool is eval

Code is data, data is code. So instead of building a bunch of tools, the agent gets one tool: a live Common Lisp REPL.

```lisp
(defun lisp-eval (form-string)
  (handler-case
      (format nil "~s" (eval (read-from-string form-string)))
    (error (e) (format nil "ERROR: ~a" e))))
```

Ask it for the 30th Fibonacci number and it doesn't recall the answer. It writes the loop and runs it.

## Quick start (Docker)

```bash
docker build -t lisp-agent .

docker run -it --rm \
  -e OPENROUTER_API_KEY=sk-or-... \
  -v "$(pwd)/data:/agent/data" \
  lisp-agent
```

You land in a live SBCL REPL with the agent loaded:

```lisp
(agent:run "What is the 30th Fibonacci number? Compute it, don't recall it.")
(agent:run "My name is Jamie.")
```

Exit the container. Come back tomorrow.

```lisp
(agent:run "What's my name?")   ; it remembers
(agent:forget)                  ; wipe the slate
```

## Quick start (bare metal)

Requires [SBCL](https://www.sbcl.org/) and [Quicklisp](https://www.quicklisp.org/).

```bash
export OPENROUTER_API_KEY=sk-or-...
sbcl --load agent.lisp
```

Dependencies (fetched automatically via Quicklisp): [dexador](https://github.com/fukamachi/dexador) for HTTP, [shasht](https://github.com/yitzchak/shasht) for JSON. That's the whole list.

## How memory works

Messages are already a list of hash tables, which is to say, already JSON in spirit. So memory is just writing the list down and reading it back:

```lisp
(remember (agent-loop (append (recall) (list new-user-message))))
```

Recall, recur, remember. No schema, no migrations, no store abstraction. The full transcript (tool calls included) lands in `memory.json`, or wherever `AGENT_MEMORY` points.

Known limitation: it never forgets on its own, so a long-lived conversation will eventually hit the model's context window. The natural fix is a compress step between `recall` and the loop, where the agent summarizes its own past. PRs welcome.

## Configuration

| What | Where | Default |
|------|-------|---------|
| API key | `OPENROUTER_API_KEY` env var | required |
| Model | `*model*` in `agent.lisp` | `anthropic/claude-sonnet-4.5` |
| Memory file | `AGENT_MEMORY` env var | `memory.json` |

Any OpenRouter model that supports tool calling works. Swap `*model*` and nothing else changes.

## ⚠️ Read this before you get clever

`eval` as a tool means the model executes arbitrary code wherever the agent runs. That is the entire point, and also the entire risk. Run it in the container, mount nothing you care about, and treat the host as off limits. This is a toy for a sandbox, not a pattern for production. On the [`hocwp`](../../tree/hocwp) branch the sandbox stops being advice and becomes a requirement.

## Why

Symbolic AI lost. But the thing LISP was actually built for, programs as data, computation that inspects and transforms itself, turned out to be a pretty good description of what an agent is. The models do the reasoning now. The loop around them is the part LISP was always best at.

Longer version on the blog: [My Prof Was Right About LISP. He Was Just 25 Years Early.](https://thebeach.dev/posts/lisp-agent)

## Files

```
agent.lisp    the agent: loop, tool, memory (~100 lines)
Dockerfile    SBCL + Quicklisp + deps, drops you at a REPL
LICENSE       MIT
```

## License

MIT. Go play.
