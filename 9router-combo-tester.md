# 9Router Combo Tester - Complete Technical Reference

Handoff document for another program or AI agent that has to extend, refactor or debug
this tool. It describes every feature, every function, every screen, every key, every
environment variable, the on-disk contract, the retry state machine and the known
behaviour of the 9Router server this tool talks to.

Everything here was read from the actual source at the time of writing and verified by
running the program. Where a statement depends on the live server, it is marked
OBSERVED (measured on the running instance) or ASSUMPTION.

- Document language: English (ASCII only).
- Program language: Python 3, standard library only, no third-party packages.
- Target platform: macOS (uses `pbcopy`, `termios`, `tty`, Finder alias friendly paths).

---

## 1. What the program is

A single-file, dependency-free terminal companion tool for a local
[9Router](https://github.com/decolua/9router) instance (`http://127.0.0.1:20128` by
default). It is not a standalone application; it connects to a running 9Router gateway
and reads its local SQLite database read-only. It is a *combo tester*: it lists the combos that
9Router exposes, lets you pick one with the arrow keys, fires a real streaming chat
request through that combo, and reports:

- round-trip timings (TTFT = time to first streamed token, and total wall time),
- the HTTP status,
- the exact upstream model id(s) that answered the stream (not the combo name you asked
  for, but the member that actually served the request),
- the server reply text and token usage,
- on failure, the raw server error plus a bounded retry chain with visible cooldowns.

It is designed to be run repeatedly as a diagnostic tool, not as a one-shot script.

Two hard design constraints drove the code:

1. **ASCII-only UI.** The terminal font/locale used on this machine renders Persian and
   box-drawing characters badly, so every glyph in the interface is plain ASCII
   (`+ - | = # .`), and one non-ASCII character found in an earlier revision (U+2026
   horizontal ellipsis) was replaced with `~`. The UI is left-aligned and column-aligned.
2. **Relative addressing.** No absolute path may be baked into the program. The whole
   project folder must be movable/renamable and keep working, including via a macOS
   Finder alias.

---

## 2. Files and layout

Canonical project folder layout:

```
<project-dir>/
    9router-combo-tester.command      the program (single file, mode 755)
    api-key.txt                       API key, first line is used (gitignored)
    api-key.txt.example               placeholder template
```

A macOS Finder alias pointing to `9router-combo-tester.command` also works because
Finder opens the target file directly. The project folder can be moved or renamed
without editing the code, which is the intended property of the relative addressing.

Optional files the program may create or that you may add:

| Path | Created by | Purpose |
|---|---|---|
| `<project>/__pycache__/` | `python3 -m py_compile` | only if you compile it; delete freely |
| `~/.9router/db/data.sqlite` | 9Router itself | read-only source of combo members and provider connection status |
| `~/.hermes/.env` | user | last-resort key source (`NINEROUTER_KEY=...`) |

This reference document is not part of the program; it can be stored next to it.

---

## 3. Path resolution (relative addressing)

Implemented by `_script_dir()`, `_key_candidates()`, `pretty_path()`.

```
BASE_DIR   = dirname(realpath(abspath(__file__ or sys.argv[0])))   # the program's folder
PARENT_DIR = dirname(BASE_DIR)                                     # one level up
```

- `realpath` resolves symlinks so a symlinked launcher still resolves `BASE_DIR` to the
  real project folder where `api-key.txt` sits. For a Finder alias, macOS Finder itself
  opens the target file directly.
- Key candidates, in exact search order:

```
[NINEROUTER_KEY_FILE]            if set; absolute path, or relative to BASE_DIR
BASE_DIR/api-key.txt
BASE_DIR/9router default key.txt
BASE_DIR/key.txt
BASE_DIR/api_key.txt
PARENT_DIR/api-key.txt
PARENT_DIR/9router default key.txt
PARENT_DIR/key.txt
PARENT_DIR/api_key.txt
~/.hermes/.env                   last resort, key = value of NINEROUTER_KEY=
```

- The first candidate that exists, is readable and has a non-empty first line wins.
  Trailing whitespace is stripped; only the first line is used.
- `KEY_FILE` is kept as an alias of `KEY_CANDIDATES[0]` for display purposes only; the
  loader always walks the whole list.
- The secret is never printed. `mask()` shows `first6...last4` (or `first3...last2` for
  keys of 12 characters or fewer). The UI shows the *source path*, not the key.
- `pretty_path()` renders any path portably for the UI: `./x` inside the project,
  `../x` one level up, `~/x` inside the home directory, absolute otherwise.
- Only two paths are not project-relative, by design, because they belong to 9Router or
  Hermes, not to this tool: `DB_PATH` (`~/.9router/db/data.sqlite`, overridable) and
  `HERMES_ENV` (`~/.hermes/.env`).

Verified behaviour: the project was copied to another directory, renamed, and run with
the working directory set to `/` and to `/Users`; key loading, combo listing and live
tests all worked, and the header showed `./api-key.txt` with the new folder name.

---

## 4. Configuration and environment variables

Module-level constants (top of file, after the docstring):

| Name | Value / default | Meaning |
|---|---|---|
| `BASE_DIR` | script folder | root for all relative addressing |
| `PARENT_DIR` | parent of `BASE_DIR` | second-tier key search root |
| `HOST` | `http://127.0.0.1:20128` | 9Router endpoint, no trailing slash |
| `DB_PATH` | `~/.9router/db/data.sqlite` | 9Router SQLite database, opened read-only |
| `HERMES_ENV` | `~/.hermes/.env` | last-resort key source |
| `KEY_NAMES` | `api-key.txt`, `9router default key.txt`, `key.txt`, `api_key.txt` | candidate file names |
| `ENV_KEY_FILE` | `os.environ["NINEROUTER_KEY_FILE"]` | optional override, may be relative |
| `KEY_CANDIDATES` | computed list | full ordered search list |
| `KEY_FILE` | `KEY_CANDIDATES[0]` | primary path, display only |
| `REQUEST_TIMEOUT` | `90` seconds | per-attempt socket/read timeout |
| `PROMPT` | `reply with exactly PONG9` | the test prompt |
| `PROBE` | `PONG9` | expected token in a healthy reply; declared but never referenced by the code, so a reply is never asserted against it |
| `COOLDOWNS` | `(10, 30, 180)` | seconds to wait before retry N |
| `MAX_ATTEMPTS` | `1 + len(COOLDOWNS)` = `4` | total attempts in one flow |

Environment variables:

| Variable | Default | Effect |
|---|---|---|
| `NINEROUTER_HOST` | `http://127.0.0.1:20128` | target endpoint (point it at another 9Router instance) |
| `NINEROUTER_KEY_FILE` | unset | key file; absolute, or relative to the program folder |
| `NINEROUTER_DB` | `~/.9router/db/data.sqlite` | SQLite path for members and connection status |
| `NINEROUTER_TEST_TIMEOUT` | `90` | per-attempt timeout in seconds (float accepted) |
| `NINEROUTER_COOLDOWNS` | `10,30,180` | comma-separated cooldowns; parsed as float then int, negatives clamped to 0; parse errors fall back to the default tuple |

Notes:
- `COOLDOWNS` is read once at import time. Changing the environment after start has no
  effect; a new process is required.
- `NINEROUTER_COOLDOWNS="0,0,0"` makes the retry chain instantaneous, which is what the
  automated tests use. `NINEROUTER_COOLDOWNS="2,3,4"` was used to verify the countdown UI.

---

## 5. Data sources

### 5.1 Combo list - `GET /v1/models`

`fetch_models(key)` performs `GET {HOST}/v1/models` with
`Authorization: Bearer <key>`, 15 s timeout, parses JSON and returns `payload["data"]`.

Combos are then filtered client-side:

```python
combos = [m for m in raw if str(m.get("owned_by", "")).lower() == "combo"]
combos.sort(key=lambda m: str(m.get("id")).lower())
```

`owned_by == "combo"` is the only reliable marker: the `/api/*` management endpoints of
9Router answer `401 Unauthorized` to a Bearer key (OBSERVED), while `/v1/models` is open
to localhost and even answers 200 without any Authorization header (OBSERVED). So the
program cannot rely on authentication for discovery, and must not assume a key is
required for listing.

### 5.2 Combo members - SQLite `combos` table

`fetch_combo_members()` opens the database with
`sqlite3.connect("file:<DB_PATH>?mode=ro", uri=True)` and runs:

```sql
select name, models, updatedAt from combos
```

`models` is a JSON array string; it is parsed into `list[str]`. Returns two dicts:
`members[name] -> [member, ...]` and `updated[name] -> updatedAt`. Every failure
(missing file, locked db, bad JSON) is swallowed: the dicts simply stay empty and the UI
prints `members unknown`.

Members are never written by this tool. It is strictly read-only on 9Router state.

### 5.3 Provider connection status - SQLite `providerConnections` table

`fetch_connection_health()` runs `select name, data from providerConnections`, parses
each `data` JSON blob and builds:

```
prefix -> [(connection_name, testStatus), ...]
```

`prefix` comes from `blob["prefix"]` or `blob["providerPrefix"]`; the status comes from
`blob["testStatus"]` (default `"unknown"`). Used only for the annotation next to each
combo member on the result screen, e.g. `provider/model-name   [conn-a=error, conn-b=error]`.

### 5.4 Server metadata - `GET /api/health|status|version`

`fetch_health(key)` probes `/api/health`, then `/api/status`, then `/api/version` with a
5 s timeout each, and keeps the first 200 response: a dict of at most the first six
key/value pairs, printed as one dim `server    k=v, k=v` line under the header. Because
9Router currently answers 401 on `/api/*` with a Bearer key, this line is usually absent;
it is best-effort only and never affects the test result.

---

## 6. The request and the measurement

### 6.1 Request

`run_test(model, key, timeout=None, cancel=None, state=None)` sends:

```json
POST {HOST}/v1/chat/completions
Authorization: Bearer <key>
Content-Type: application/json

{"model": "<combo id or member id>",
 "messages": [{"role": "user", "content": "<profile prompt>"}],
 "stream": true,
 "max_tokens": <profile max_tokens>}
```

Prompt, `max_tokens` and timeout come from the active test profile (section 17):
`quick` sends `reply with exactly PONG9` with 64 tokens / 90 s, `long` asks for a
500+ word explanation with 1500 tokens / 300 s, `heavy` asks for a 1200+ word report
with 4096 tokens / 600 s and is repeated 3 times by the batch runner.
`NINEROUTER_TEST_TIMEOUT` still overrides the profile timeout. The code does not
compare the reply against `PROBE`; success is decided by the stream mechanics below.

### 6.2 Streaming branch (`content-type` contains `event-stream`)

- Iterates the raw response line by line. Each line is decoded UTF-8 with `replace`.
- Lines that do not start with `data:` are ignored (blank keep-alives, comments).
- `data: [DONE]` terminates the loop.
- `raw_bytes` accumulates the byte length of every raw line read.
- TTFT is stamped on the **first parsed chunk** (not on the first byte), as
  `time.time() - started`.
- Every distinct `obj["model"]` value is appended to `models`, in order of appearance.
  This is the answer to "which model really answered": with a combo you asked for
  `gpt-free` and the stream can report `gpt-6-luna[1m]`. Several ids can appear if the
  combo falls through members mid-stream; the UI notes that explicitly.
- `obj["usage"]` is captured when present; a chunk carrying `finish_reason` also
  refreshes usage.
- `choices[*].delta.content` is appended to `content`.
- A chunk carrying `error` sets `error` but does not abort the read; the loop continues
  to `[DONE]`, so a partially failed stream still shows what arrived.
- If `state` (a dict) is passed, it is updated live on every chunk with
  `phase="streaming"`, `bytes`, `content`, `ttft`, `models`. That dict is what the
  pending screen renders, and it is why progress is visible while the request runs.

Final `ok` for the streaming branch:

```python
if result["content"].lstrip().startswith("[Error] "):
    result["embedded_error"] = result["content"].strip()[:500]
result["ok"] = (not result["error"]) and not result["embedded_error"] and bool(result["content"] or seen_models)
```

So: no error, no `[Error] ...` embedded in the reply text (9Router converts an upstream
`response.failed` event into a text chunk with `finish_reason=stop`), AND (some text OR
at least one model id). A stream that returns 200 with an empty body and no model id is
a FAIL, and so is a 200 whose whole reply is `[Error] <upstream message>`.

### 6.3 Non-streaming branch (any other content-type)

Reads the whole body, records `total`, then:

- unparsable body -> `content` = first 4000 chars, `error = "unparsable body"`, FAIL.
- body containing `error` -> `error` = JSON of the error object, truncated to 600 chars.
- otherwise `content` = `choices[0].message.content`, `usage` copied, `ok = True`,
  `models` = the single `model` field if present.

This branch exists because 9Router (or an upstream) can answer with a plain JSON body
even when `stream: true` was requested; the tool must not crash on it.

### 6.4 Error mapping

| Exception | Mapping |
|---|---|
| `urllib.error.HTTPError` | `http` = status; body kept in `content` (first 4000 chars); `error` = `blob["error"]["message"]` if the body is JSON with an error object, else the first 300 chars of the body, else `exc.reason` |
| `urllib.error.URLError` | `error` = `"<ReasonClassName>: <reason>"` |
| Any other exception (timeout, reset, refused) | `error` = `"<ClassName>: <detail>"`; if the detail contains "timed out", it is rewritten as `"TIMEOUT after <N>s (<ClassName>)"` |
| `cancel` set mid-stream | `cancelled = True`, loop breaks, `total` still recorded; `ok` may remain False |

`total` is always set on every exit path, so the result screen always has a wall time.

### 6.5 Result dict schema

| Key | Type | Meaning |
|---|---|---|
| `model` | `str` | the combo id or member id that was requested |
| `mode` | `str` | profile name used for this request (`quick`/`long`/`heavy`) |
| `timeout` | `float` | response timeout that applied to this request |
| `max_tokens` | `int` | token ceiling that was sent |
| `ok` | `bool` | see the success rules above |
| `http` | `int | None` | HTTP status if a response was received |
| `ttft` | `float | None` | seconds to first parsed stream chunk; `None` if no chunk arrived |
| `total` | `float | None` | total wall time in seconds |
| `content` | `str` | accumulated reply text, or the error body |
| `models` | `list[str]` | every model id seen in the stream, in order |
| `usage` | `dict` | `prompt_tokens` / `completion_tokens` / `total_tokens` when provided |
| `error` | `str` | empty on success |
| `cancelled` | `bool` | user aborted the wait |
| `embedded_error` | `str` | non-empty when the reply body is `[Error] ...` text |
| `raw_bytes` | `int` | bytes read off the socket |

### 6.6 The live `state` dict

| Key | Type | Meaning |
|---|---|---|
| `phase` | `str` | `connecting` (before headers) or `streaming` (chunks arriving) |
| `bytes` | `int` | bytes read so far |
| `content` | `str` | text accumulated so far |
| `ttft` | `float | None` | stamped once, never updated afterwards |
| `models` | `list[str]` | model ids seen so far |

---

## 7. Retry state machine

Purpose: when a whole combo fails (not a single member), give the upstream time to
recover and try again automatically-ish, with the wait visible and interruptible.

```
attempt 1
   FAIL -> [t] cooldown COOLDOWNS[0] (10 s)  -> attempt 2
   FAIL -> [t] cooldown COOLDOWNS[1] (30 s)  -> attempt 3
   FAIL -> [t] cooldown COOLDOWNS[2] (180 s) -> attempt 4
   FAIL -> no retry offered (attempt > len(COOLDOWNS))
   PASS -> no retry offered
```

Rules implemented in `App.run_flow`:

- Retry is **opt-in per failure**: the result screen shows `t retry after Ns` only when
  the attempt failed AND `attempt <= len(COOLDOWNS)`. Pressing `t` starts `countdown()`.
- `countdown()` returns `True` to proceed with the next attempt, `False` when the user
  cancels with `esc`. `s` skips the remaining wait and returns `True` immediately.
- `enter` on the result screen restarts the flow from attempt 1 with an empty history.
- `esc` / `q` returns to the list. `ctrl-c` quits the program.
- The attempt history is a list of `(attempt_number, result_dict)` tuples and is rendered
  as a table on both the countdown screen and the result screen (`earlier attempts` and
  `attempts`), so the failure pattern stays visible after several tries.
- Cooldowns are only consumed by failures. A pass ends the flow with no countdown.
- `MAX_ATTEMPTS = 1 + len(COOLDOWNS)` is displayed as `attempt N of 4` everywhere, so
  shortening `NINEROUTER_COOLDOWNS` automatically shortens the visible numbering.

CLI equivalent: `--self-test MODEL --retry` runs the same chain headlessly, printing a
`cooldown  N.Ns left, then attempt N` line every 200 ms on the same terminal line.

---

## 8. User interface

### 8.1 Rendering primitives (`Screen`)

- Size from `shutil.get_terminal_size((100, 32))`, refreshed every loop iteration.
- `width = max(60, min(cols - 2, 108))`: the layout never gets narrower than 60 or wider
  than 108 columns, regardless of the window.
- `clear()` writes `ESC[H ESC[2J` (home + full clear) on every repaint. There is no
  cursor addressing: each screen is a full redraw. Simple, flicker-free enough in
  Terminal.app/iTerm2, and immune to wrapping bugs.
- `box_top(title)`, `box_line(text)`, `box_bottom()` draw `+--[ title ]----+` frames in
  blue, with the inner body fitted to `width - 4`.
- `visible_len()` counts printable characters while skipping ANSI SGR sequences;
  `fit()` truncates or pads a coloured string to an exact visible width, appending `~`
  when it had to cut text. All column alignment depends on these two functions.
- `wrap(text, width)` is a greedy word wrap used for error and reply bodies.

### 8.2 Colour vocabulary

`cyan` titles, `blue` frames and rules, `green` PASS and good numbers, `red` FAIL and
errors, `yellow` warnings and cooldown text, `magenta` the answering model id,
`grey/dim` secondary text, and `HL` = `ESC[48;5;24m` (256-colour dark blue background)
for the selected row, combined with bold.

### 8.3 Screen: combo list

```
============================================================
                     9ROUTER  COMBO  TESTER
============================================================
  endpoint  http://127.0.0.1:20128
  api key   sk-006...1fda  (./api-key.txt)
  project   9router-combo-tester  (all paths relative to this folder)
  time      2026-12-15 05:59:35
  server    version=0.6.2, ...            <- only when /api/health answers
------------------------------------------------------------
    COMBO                   MEMBERS     MODELS INSIDE THE COMBO
------------------------------------------------------------
  gpt-free               |  6  ---- | cx/gpt-6-luna[1m], cx/gpt-5.6-terra[1m], ...
  xing-astra-f           |  1  ---- | xing/gpt-6.3-astra
------------------------------------------------------------
  selected  gpt-free   6 member(s): cx/gpt-6-luna[1m], ...
  up/down move   enter test   r reload   ctrl-c quit   on failure: retry after 10 / 30 / 180 s
```

Row anatomy (`row_text`): combo id truncated/padded to 22 columns, then a dim `|`, then
member count as `%2d`, then a 4-character capability flag string, then `|`, then the
member list (or dim `members unknown`).

Capability flags come from `capabilities` in the `/v1/models` entry, concatenated in this
order and replaced by `-` when empty:

| Char | Capability key |
|---|---|
| `v` | `vision` |
| `p` | `pdf` |
| `a` | `audioInput` |
| `i` | `imageOutput` |

Scrolling: `visible_rows() = max(6, rows - 16)`; `clamp_scroll()` keeps the selection
inside the window; the offset is recomputed on every repaint.

Empty state: a `+--[ no combos ]--+` box containing the status line (for example
`9Router replied HTTP 401 - check the API key`, or `cannot reach 9Router at <host>
(<ExceptionName>)`).

### 8.4 Screen: running test (pending)

Redrawn roughly every 80 ms while the request is in flight:

```
+--[ running test ]-----------------------------------------+
|  \   gpt-free   attempt 1 of 4                            |
+------------------------------------------------------------+

  prompt     'reply with exactly PONG9'
  elapsed    1.42 s        timeout  90 s
  phase      streaming   received 3841 bytes
  ttft       1.34 s
  answered   gpt-6-luna[1m]
  live reply
    PONG9
  members    cx/gpt-6-luna[1m], cx/gpt-5.6-terra[1m], ...

  esc cancels the wait and keeps the list
```

The spinner cycles `- \ | /`. `live reply` shows the last three wrapped lines of the last
400 characters of the accumulated text. `phase` is the live `state["phase"]`.

### 8.5 Screen: result

```
+--[ result ]-----------------------------------------------+
|   PASS   gpt-free   attempt 1 of 4                        |
+------------------------------------------------------------+

  http       200     ttft 1.34 s     total 1.41 s
  answered   gpt-6-luna[1m]
  tokens     prompt 2096 / completion 7 / total 2103
  received   3841 bytes
------------------------------------------------------------
  server reply
    PONG9
------------------------------------------------------------
  combo members
    - cx/gpt-6-luna[1m]   [account=active]
  ...
  t retry after 10s   enter re-run from scratch   esc back to list   c copy reply   ctrl-c quit
```

Sections, in order: PASS/FAIL tag + model + attempt counter; timings; answering models
(with a note when more than one answered); token usage; bytes received; wrapped server
error in yellow; wrapped server reply (first 2000 chars); combo members with connection
status hints; attempt history table; footer.

The retry hint in the footer appears only when the attempt failed and a cooldown is still
available, and it always shows the cooldown that *this* failure would use
(`COOLDOWNS[attempt - 1]`).

### 8.6 Screen: cooldown

```
+--[ cooldown before retry ]--------------------------------+
|  xing-astra-f   next: attempt 2 of 4                      |
+------------------------------------------------------------+

  [######################..........]   1.6s /   3s

  reason     TIMEOUT after 4s (TimeoutError)
  http       502

  earlier attempts
    1  attempt 1  FAIL  4.00 s  TIMEOUT after 4s (TimeoutError)

  waiting 3s before attempt 2 ...   s start immediately   esc cancel
```

Bar width is `max(20, min(48, width - 34))`; filled cells are `#` in yellow, the rest `.`
in dim. The countdown is driven by wall-clock time, so it is accurate even if the loop
stalls. `reason` is the previous error truncated to 120 characters.

### 8.7 Key map

List screen:

| Key | Action |
|---|---|
| `up` / `left` | move selection up |
| `down` / `right` | move selection down |
| `home` / `end` | jump to first / last combo |
| `pgup` / `pgdown` | move by one visible page |
| `enter` | run the selected combo (fallback allowed); in `heavy` mode it becomes a 3-run batch |
| `m` | open the member picker for the selected combo (test one member directly) |
| `a` | test all members of the selected combo one by one (batch table) |
| `p` | open the providers section (every provider prefix, model lists, probes, batch) |
| `l` | cycle the test mode `quick -> long -> heavy` |
| `r` | reload combos, members, connection status and health |
| `ctrl-l` | same as reload |
| `ctrl-c`, `ctrl-d` | quit (terminal state restored, `bye.` printed) |

Every screen ends with a key-hint bar (`hint_bar`): the key itself in bold yellow, its
label in grey, entries separated by a faint `.` separator, and the bar wraps onto a second line on
narrow terminals instead of squeezing everything into one dense string. Status text and
the retry policy sit on their own dim line under the bar.

Member picker screen (opened by `m`):

| Key | Action |
|---|---|
| `up` / `down` | move the highlight through the members of the combo |
| `home` / `end` | first / last member |
| `enter` | test the highlighted member directly (no combo fallback) |
| `a` | close the picker and test all members of the combo as a batch |
| `esc` / `q` | back to the list |
| `ctrl-c` | quit |

Batch screen (all members, or repeated runs in `heavy` mode):

| Key | Action |
|---|---|
| `esc` / `enter` | while running: cancel the batch (current request is cancelled too) |
| `enter` | when finished: rerun every job |
| `t` | when finished: rerun only the failed jobs |
| `c` | when finished: copy the plain-text batch summary to the clipboard |
| `esc` / `q` | when finished: back to the list |
| `ctrl-c` | quit |

Pending (test running) screen:

| Key | Action |
|---|---|
| `esc` | set the cancel flag; the request is abandoned, the list is kept |
| `enter` | same as `esc` (cancel) |
| `ctrl-c` | quit |

Result screen:

| Key | Action |
|---|---|
| `t` | start the cooldown for the next attempt (only when the attempt failed and attempts remain) |
| `enter` | re-run the same combo from attempt 1, history cleared |
| `c` | copy the reply (or the error text) to the macOS clipboard via `pbcopy` |
| `esc` / `q` | back to the list |
| `ctrl-c` | quit |

Cooldown screen:

| Key | Action |
|---|---|
| `s` | skip the remaining wait and start the next attempt now |
| `esc` | cancel the retry, return to the result screen |
| `ctrl-c` | quit |

`read_key(fd)` decodes these from the raw file descriptor: it distinguishes a lone `ESC`
(30 ms grace) from an escape sequence, maps `A/B/C/D/H/F` and `5~/6~` to the arrow and
paging names, and returns printable characters as themselves. `EOF`/`EIO`/`EBADF` on the
descriptor return `quit`, so closing the terminal does not raise.

### 8.8 Terminal hygiene

`App.loop()` saves `termios` attributes, switches to `setcbreak` (no line buffering, but
signals still work, unlike raw mode), hides the cursor (`ESC[?25l`), and in `finally`
restores the attributes, shows the cursor (`ESC[?25h`), clears the screen and prints
`bye.`. `ctrl-c` is caught and turned into a clean exit. Nothing is left behind in the
terminal.

---

## 9. Concurrency model

There is no `curses` and no async framework. The blocking HTTP read runs in a daemon
`threading.Thread`; the main thread polls the terminal with
`select.select([tty_fd], [], [], 0.08)` so it can both read keys and repaint.

```
run_once():
    cancel = threading.Event()
    state  = {}
    thread = Thread(target=worker, daemon=True)   # worker -> run_test(..., cancel, state)
    thread.start()
    while thread.is_alive():
        poll tty (80 ms); esc/enter -> cancel.set()
        render_pending(...)                        # live screen, every tick
    return box.get("res")                          # the result dict
```

Consequences worth knowing when extending:

- Key handling during a request is limited to cancel; there is no queue of pending keys.
- `run_test` swallows all exceptions, so `box["res"]` is essentially always set; if it
  were not, `run_once` returns `None` and `run_flow` silently returns to the list.
- The worker thread is a daemon: quitting mid-request does not wait for it, and the
  socket is abandoned when the process exits.
- `state` is shared without a lock. CPython dict updates are atomic enough here; the UI
  may read a half-updated snapshot (for example a new `bytes` with the previous `content`)
  for one frame, which is invisible in practice.
- Rendering happens only on the main thread.

---

## 10. Command line interface

```
9router-combo-tester.command                          interactive TUI
9router-combo-tester.command --list                   print combos and exit
9router-combo-tester.command --self-test MODEL        one headless test (any model id)
9router-combo-tester.command --self-test MODEL --retry  full attempt chain
9router-combo-tester.command --test-members COMBO     test every member of a combo once
9router-combo-tester.command --mode quick|long|heavy   pick the test profile
9router-combo-tester.command --providers              list provider prefixes and exit
9router-combo-tester.command --provider PREFIX        provider info + server model catalog
9router-combo-tester.command --provider P --model M   test one model via 9Router + directly
9router-combo-tester.command --provider P --all       test every model of the provider
9router-combo-tester.command --provider P --add-model M [--yes]
                                                      add a server-listed model to P's
                                                      9Router list (approval required)
9router-combo-tester.command --no-tui                 plain listing (also the automatic
                                                      fallback when stdin is not a tty)
```

`--mode` applies to `--self-test` (prompt, max_tokens, timeout), and to
`--test-members` (same plus `heavy` repeats each member 3 times).
`--self-test` runs one request per attempt; repeats are a batch feature.
`--test-members` exits 0 only when every run passed.

Exit codes:

| Code | Meaning |
|---|---|
| `0` | success (`--list` always returns 0 if the server answered; `--self-test` returns 0 on PASS; `--test-members` returns 0 when all pass; TUI returns 0 on clean quit) |
| `1` | `--self-test` / `--test-members` FAIL, unknown combo, or `--list` could not reach the server |
| `2` | no API key found; the candidate list is printed with portable paths |

`--self-test` output format (stable enough to parse in scripts):

```
target : xing/gpt-6.3-astra
members: -
mode   : quick (short reply, 64 tokens, 90 s timeout, 1 run)
attempt 1/1: FAIL http=503 ttft=- total=1.24 s models=-
            error: [openai-compatible-chat-.../gpt-6.3-astra] [404]: {"error":{"message":"Model \"gpt-6.3-astra\" is not supported by any configured account in this group","type":"model_not_found"}} (reset after 2m)
            diagnosis: model not offered in this account group
            hint     : the vendor /v1/models list is the source of truth; only the ids it lists can answer
status : FAIL
models : -
```

Diagnosis/hint lines only appear when the result is not a plain PASS. With `--retry`
the cooldown progress lines are printed between attempts.

A PASS line looks like:

```
attempt 1/4: PASS http=200 ttft=1.34 s total=1.41 s models=gpt-6-luna[1m]
            reply: PONG9
```

`--list` output:

```
19 combos on http://127.0.0.1:20128
  gpt-free               cx/gpt-6-luna[1m], cx/gpt-5.6-terra[1m], ...
  xing-astra-f           xing/gpt-6.3-astra
```

`human_ms()` formats every duration: below one second as `NNN ms`, otherwise as
`X.XX s`. Timings are measured with `time.time()`, i.e. wall clock, not CPU.

---

## 11. Function and class index

| Symbol | Signature | Responsibility |
|---|---|---|
| `_script_dir` | `() -> str` | resolve the program's real folder (`__file__` or `argv[0]`) |
| `_key_candidates` | `() -> list[str]` | build the ordered key search list |
| `_cooldowns` | `() -> tuple[int, ...]` | parse `NINEROUTER_COOLDOWNS`, clamp negatives, fall back to `(10, 30, 180)` |
| `c` | `(text, colour) -> str` | wrap text in a foreground colour |
| `bold` / `dim` | `(text) -> str` | wrap text in SGR 1 / SGR 2 |
| `visible_len` | `(text) -> int` | printable width, ANSI-aware |
| `fit` | `(text, width) -> str` | pad or truncate to an exact visible width, `~` on truncation |
| `human_ms` | `(seconds) -> str` | `-`, `NNN ms`, or `X.XX s` |
| `wrap` | `(text, width) -> list[str]` | greedy word wrap |
| `pretty_path` | `(path) -> str` | `./x`, `../x`, `~/x` or absolute |
| `load_key` | `() -> (str | None, str | None)` | first readable candidate, else `~/.hermes/.env`, else `(None, None)` |
| `mask` | `(key) -> str` | `first6...last4` display form |
| `http_get` | `(path, key, timeout=15) -> (status, bytes)` | authorised GET |
| `fetch_models` | `(key) -> list[dict]` | `/v1/models` data array |
| `fetch_health` | `(key) -> dict` | best-effort server metadata |
| `fetch_combo_members` | `() -> (dict, dict)` | members and `updatedAt` from SQLite |
| `fetch_connection_health` | `() -> dict` | provider prefix -> connection statuses |
| `run_test` | `(model, key, timeout, cancel, state) -> dict` | the whole request, streaming or not |
| `Screen` | class | terminal size, clear, box drawing, fit/flush |
| `read_key` | `(fd) -> str` | decode one keypress or escape sequence |
| `App.__init__` | `(key, key_source)` | state container (see below) |
| `App.reload` | `()` | refetch models, members, connections, health; set status |
| `App.selected` | `() -> str | None` | current combo id |
| `App.visible_rows` | `() -> int` | `max(6, rows - 16)` |
| `App.clamp_scroll` | `()` | keep the selection visible |
| `App.header` | `()` | top banner, used by every screen |
| `App.row_text` | `(item, width) -> str` | one list row, with capabilities and members |
| `App.render_list` | `()` | list screen |
| `App.render_result` | `(result, attempt, history)` | result screen |
| `App.render_pending` | `(model, spin, elapsed, attempt, state, history)` | live in-flight screen |
| `App.render_countdown` | `(model, cooldown, left, attempt, history, last)` | cooldown screen with bar |
| `App.render_attempt_history` | `(history)` | shared `attempts` table |
| `App.member_hint` | `(member) -> str` | `[conn=status, ...]` annotation |
| `App.run_once` | `(tty_fd, model, attempt, history) -> dict | None` | worker thread + polling + live repaint |
| `App.countdown` | `(tty_fd, model, cooldown, attempt, history, last) -> bool` | interruptible wait |
| `App.run_flow` | `(tty_fd, model)` | attempt loop and result-screen key handling |
| `App.loop` | `()` | terminal setup, list loop, cleanup |
| `copy_to_clipboard` | `(text) -> bool` | `pbcopy` wrapper, never raises |
| `main` | `(argv=None) -> int` | argument parsing and mode dispatch |

`App` state: `key`, `key_source`, `screen`, `models` (raw `/v1/models` payload),
`combos` (filtered list), `members`, `members_updated`, `conn_health`, `index`,
`offset`, `status`, `health`, `last_result`, `last_model`, `cancelled` (set to `None` in
`__init__` and never used again - harmless leftover).

---

## 12. Verification recipes

Quick checks that exercise every layer without the TUI:

```bash
# discovery + member mapping, no TUI
./9router-combo-tester.command --list

# one real streaming request, parsed output, exit code 1 on failure
./9router-combo-tester.command --self-test gpt-free

# full retry chain with short waits (fast, safe for CI)
NINEROUTER_TEST_TIMEOUT=4 NINEROUTER_COOLDOWNS="2,3,4" \
  ./9router-combo-tester.command --self-test xing-astra-f --retry; echo "exit=$?"

# syntax check (creates __pycache__, delete it afterwards if you care)
python3 -m py_compile ./9router-combo-tester.command

# ASCII purity: must print 0
python3 - <<'PY'
s = open("./9router-combo-tester.command", encoding="utf-8").read()
print(sum(1 for ch in s if ord(ch) > 127))
PY
```

Manual equivalents, for when you need to bypass the tool:

```bash
curl -s -H "Authorization: Bearer $(head -1 api-key.txt)" \
     http://127.0.0.1:20128/v1/models | jq -r '.data[] | select(.owned_by=="combo") | .id'

curl -sN -H "Authorization: Bearer $(head -1 api-key.txt)" \
     -H 'Content-Type: application/json' \
     -d '{"model":"gpt-free","messages":[{"role":"user","content":"reply with exactly PONG9"}],"stream":true,"max_tokens":64}' \
     http://127.0.0.1:20128/v1/chat/completions

sqlite3 -readonly ~/.9router/db/data.sqlite \
  "select name, models from combos order by name;"

sqlite3 -readonly ~/.9router/db/data.sqlite \
  "select name, json_extract(data,'$.prefix'), json_extract(data,'$.testStatus') from providerConnections;"
```

Observed on the instance this document was written against (2026-12-15):

- 19 combos, `owned_by = combo`.
- `gpt-free` -> `gpt-6-luna[1m]`, HTTP 200, TTFT ~1.3-1.4 s, reply `PONG9`,
  usage `2096 / 7 / 2103`.
- `deepseek-4.1` -> `deepseek-v4.1-flash-free`, HTTP 200, ~1.7 s.
- `xing`, `xing-astra`, `xing-astra-f` are single-member combos whose only member
  (`xing/gpt-6.3-astra`) was failing upstream: timeouts, then HTTP 502
  `Upstream did not send response headers within 60000 ms`, or 503
  `Service temporarily unavailable`. This is a server-side outage, not a client bug, and
  is the situation the retry chain was built for.
- `GLM-5.3` and `muse-glimmer` had no members in the database.
- `/api/*` with a Bearer key -> 401; `/v1/models` -> 200, and also 200 with no header.

---

## 13. Known behaviours, traps and decisions

Read this before changing anything.

1. **The key is nearly optional on localhost.** `/v1/models` answers 200 without
   Authorization (OBSERVED). Do not "fix" the program by assuming a 401 for a missing
   key; a missing key is detected locally, before any request, and exits with code 2.
2. **Combo membership is not in the HTTP API.** It comes from SQLite. If the schema
   changes (`combos.models` renamed, `providerConnections.data` restructured), the UI
   silently degrades to `members unknown` and no member annotations. The JSON-in-a-column
   layout is the only coupling point to 9Router internals.
3. **`owned_by == "combo"` is the only discriminator.** A model that is not a combo
   (a direct provider model) never appears in the list. If 9Router starts marking combos
   differently, the list becomes empty while `/v1/models` is still healthy.
4. **Several model ids can appear in one stream.** When a combo falls through members,
   the ids differ across chunks. The tool reports all of them rather than guessing.
5. **TTFT is stamped on the first *parsed chunk*, not the first byte.** A server that
   opens the stream and then stalls shows a large `received` count with `ttft` still
   pending; that is the signature of an upstream header-timeout failure.
6. **`max_tokens: 64`** keeps replies short. Do not raise it without also raising the
   timeout: long generations are what turn a latency test into a hang.
7. **A 200 with no content and no model id is a FAIL.** This is deliberate; it catches
   the "empty stream" case that 9Router produces when a combo has no usable member.
8. **The retry chain is per combo, not per member.** Members are not individually
   retried; a failing member is the upstream's problem. This was an explicit requirement.
9. **Cooldowns are opt-in and interruptible.** Nothing waits without the user pressing
   `t` (or `--retry`). `esc` cancels, `s` skips. Keep that property if you refactor.
10. **Full redraw, no cursor addressing.** `clear()` + reprint on every frame. It costs a
    few hundred bytes per frame and buys immunity to wrapping, resize and scroll bugs.
11. **The UI must stay ASCII.** One non-ASCII character (U+2026) previously slipped in and
    broke alignment. `fit()` uses `~` for truncation. Keep the ASCII check in CI.
12. **`COOLDOWNS` is frozen at import time.** Tests override it through the environment
    before exec; a runtime setter would need a small refactor (`MAX_ATTEMPTS` is derived).
13. **`run_test` never raises.** Any change that lets an exception escape breaks
    `run_once`'s assumption and will return `None` to `run_flow`.
14. **Rendering is single-threaded.** The worker only mutates `state`; only the main
    thread writes to stdout. Keep that split.
15. **`pbcopy` is macOS-only.** On Linux, `copy_to_clipboard` returns `False`. The UI
    now checks its return value before reporting success (fixed in 18.8).
16. **`--no-tui` also triggers when stdin is not a tty**, so piping the program into
    `head`/`grep` cannot hang waiting for keys.
17. **Exit code 2 on a missing key** is what makes the tool safe to call from a script
    without silently testing against nothing.

---

## 14. Extension points

Where to touch the code for likely future work:

| Goal | Where |
|---|---|
| Test a raw model instead of a combo | allow any `/v1/models` entry in `reload()`; the rest is unchanged (`members` will be empty) |
| Add a latency history / trend line | append `(timestamp, model, result)` to a JSON file next to the script; render in `render_result` |
| Persist results for later analysis | same, or write JSONL; keep it project-relative so the folder stays portable |
| Batch test every combo | loop over `App.combos`, reuse `run_test` without the TUI, print a table; `--list` already proves the plumbing |
| Per-member testing | split `members[combo]` and call `run_test` with each member id directly (works if the member is addressable as a model id) |
| Compare stream vs non-stream | flip `stream` in the payload; the non-streaming branch already parses the reply |
| Add token-rate metrics | `usage.completion_tokens / (total - ttft)` in `render_result` |
| Configurable prompt | replace the `PROMPT` constant with an env var (`NINEROUTER_PROMPT`), same pattern as the others |
| Windows/Linux port | replace `termios`/`tty`/`pbcopy`, keep `select`-based polling |
| Automated health gate | `--self-test <model> --retry` plus the exit code is already a usable probe |

Style rules the code follows and that a refactor should preserve: stdlib only, no
classes for data, no logging framework, module-level constants at the top, one screen per
`render_*` method, every user-visible string in ASCII, every path derived from
`BASE_DIR`.

---

## 15. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `No API key found ...` then exit 2 | no candidate file readable | put the key in `api-key.txt` next to the script (first line, no quotes) |
| Header shows `api key (none)` | same as above, but the TUI was started with a key from `~/.hermes/.env` that disappeared | check the source path printed in the header |
| `cannot reach 9Router at http://127.0.0.1:20128 (ConnectionRefusedError)` | 9Router is not running | start it; do not restart it from inside an automated tool without the operator's approval |
| `9Router replied HTTP 401 - check the API key` | key rejected for `/v1/models` | verify the key file's first line |
| Combos listed, members `members unknown` | `~/.9router/db/data.sqlite` missing, moved or unreadable | check `NINEROUTER_DB`; the tool degrades gracefully by design |
| Every xing test times out, then 502 | upstream `gpt-6.3-astra` down; 9Router's own upstream header timeout is 60 s | wait for the provider, or test another combo; use `--retry` to poll |
| `TIMEOUT after 90s (TimeoutError)` | `REQUEST_TIMEOUT` reached before any chunk | lower `NINEROUTER_TEST_TIMEOUT` for faster feedback, raise it to see late 502s |
| Retry hint missing after a failure | `attempt > len(COOLDOWNS)` (chain exhausted) | press `enter` to re-run from scratch |
| Layout wraps or misaligns | terminal narrower than 60 columns, or a non-ASCII character was added | widen the window; run the ASCII check |
| Countdown stuck at 0.0 s | `COOLDOWNS` contains 0 | intended: `s`/`0` waits pass instantly |
| Cursor left hidden after a crash | process killed before the `finally` block | `tput cnorm`, or `reset` |
| `__pycache__` appears in the project | `py_compile` was run | delete it; it is not needed at runtime |

---

## 16. Quick facts for an agent

- Single file, 4283 lines, 171074 bytes, mode 755, Python 3, stdlib only.
- Entry point: `main()`; interactive path: `App(key, source).loop()`.
- Everything the UI shows is derived from three sources: `/v1/models`, two SQLite
  tables, and one streaming chat completion.
- One request per attempt; up to `1 + len(COOLDOWNS)` attempts, user-driven.
- Success = HTTP 200 AND no error AND reply is not `[Error] ...` text AND
  (reply text OR at least one model id).
- All paths are relative to the script's folder; `api-key.txt` sits beside it.
- Keep the interface ASCII; keep the terminal restored; keep the retry opt-in.
- Three test profiles: `quick` / `long` / `heavy` (`l` in the TUI, `--mode` on the CLI).
- `m` opens the member picker (test one member directly); `a` runs every member as
  a batch; `--test-members COMBO` does the same headless.

---

## 17. Test modes, member testing, batch runner and diagnostics

Added after the first vendor outage investigation; everything here is additive.

### 17.1 Profiles (`PROFILES`, `current_profile`)

| Profile | Prompt | max_tokens | timeout | repeats |
|---|---|---|---|---|
| `quick` | `reply with exactly PONG9` | 64 | 90 s | 1 |
| `long` | 500+ word explanation of HTTP streaming | 1500 | 300 s | 1 |
| `heavy` | 1200+ word report on gateway retries/fallbacks/timeouts | 4096 | 600 s | 3 |

- `ACTIVE_MODE` starts at `quick`; `l` on the list screen cycles
  `quick -> long -> heavy -> quick`; `--mode` sets it for one CLI run.
- `current_profile()` returns a copy of the active profile; when
  `NINEROUTER_TEST_TIMEOUT` is set it overwrites the profile timeout
  (that env var still wins, for fast automated checks).
- `run_test` stamps `mode`, `timeout`, `max_tokens` into the result so the result
  screen can show exactly what was sent.
- In `heavy` mode `start_target()` turns a single target (combo or member) into a
  batch of 3 runs; `--test-members` repeats each member 3 times.
- The batch runner for `a` / picker-`a` runs each member once regardless of mode
  (a heavy all-members batch would be 3 x N long runs).

### 17.2 Member testing (no combo fallback)

- `m` on the list screen opens `render_member_picker(combo, idx)`:
  members come from the SQLite `combos.models` array, each row carries the same
  `[conn=status]` hint as the list.
- `enter` in the picker calls `start_target(tty_fd, member, note=...)` with the
  member id itself as the model (for example `xing/gpt-6.3-astra` or
  `deepseek-4.1`), i.e. the request goes straight to that 9Router model and no
  combo fallback can answer instead. The result screen prints the note
  `direct member of <combo> (no combo fallback)`.
- `a` in the picker (or `a` on the list screen) runs `run_batch(...)`.

### 17.3 Batch runner (`run_batch`, `render_batch`)

- Jobs are `(model, run_no, repeats)` tuples; results are kept per job in order.
- The screen shows one table: `# / MODEL / RUN / STATUS / HTTP / TTFT / TOTAL / NOTE`,
  plus a live block for the running job (elapsed, ttft, bytes, answered model,
  tail of the reply). The current row is reverse-video.
- While running: `esc`/`enter` cancels the current request and aborts the batch
  (status `batch cancelled`, back to the list).
- When finished: `enter` reruns all jobs, `t` reruns only failed jobs,
  `c` copies `batch_summary()` as plain text, `esc` returns to the list.
- `--test-members COMBO` is the headless equivalent; it prints one line per job
  with `PASS/FAIL`, http, ttft, total, reply length and diagnosis, and exits 1
  if any job failed.

### 17.4 `diagnose(result)` - known failure patterns

| Match (in `error`, case-insensitive, or status) | Label | Hint |
|---|---|---|
| `cancelled` / `result["cancelled"]` | cancelled by user | - |
| error starts with `TIMEOUT` | timeout - no complete answer | stream did not finish in time |
| content starts with `[Error] ` / `embedded_error` set | upstream error inside the stream | 9Router turned `response.failed` into text; treat as FAIL |
| `model_not_found`, or HTTP 404 with `model` | model not offered in this account group | vendor `/v1/models` is the source of truth |
| `client_not_allowed` or HTTP 403 | client identity rejected (403) | vendor UA/version gate |
| `service temporarily unavailable` | vendor service unavailable (503) | service-level outage, not key/UA/model |
| `chat_completions_disabled` | vendor disabled `/v1/chat/completions` | use the responses endpoint via 9Router |
| `upstream request failed` | upstream request failed | vendor upstream rejected the call |
| `reasoning effort` | reasoning_effort not accepted | model lacks that effort level |
| `insufficient` + `balance` | vendor account out of balance/quota | top up or use another connection |
| HTTP 401 / `invalid api key` / `unauthorized` | 9Router rejected the API key (401) | check `api-key.txt` |
| HTTP 429 / `rate limit` / `quota` | rate limited / quota exhausted | wait for the reset window |
| connection reset/refused, `RemoteDisconnected` | connection dropped before completion | retry |
| HTTP 404 (other) | 404 not found | check model id/endpoint |
| HTTP >= 500 (other) | server error NNN | upstream or gateway failed |
| HTTP 400 (other) | bad request (400) | upstream rejected the payload |
| `ok` true | ok | - |
| no content and no error | empty reply | - |
| anything else | failed | - |

`diagnose()` is a pure function over a result dict, so it also works on results
loaded from old logs. The result screen prints `diagnosis` and a wrapped `hint`;
`--self-test` and `--test-members` print them as extra lines.

Recognised real-world examples (December 2026):

- 9Router wraps a vendor 404 as HTTP 503 whose message contains
  `[<connection>/<model>] [404]: {... "type":"model_not_found"}} (reset after 2m)`.
  The `model_not_found` branch labels it `model not offered in this account group`
  even though the transport status is 503.
- Streamed `[Error] <upstream message>` in a 200 reply sets `embedded_error` and
  makes the run FAIL, so the retry flow becomes available for it.
- A vendor 503 (`{"error":{"message":"Service temporarily unavailable","type":"api_error"}}`)
  hits every model and every UA; `diagnose` labels it `vendor service unavailable (503)`
  with the hint that it is not a local or UA problem.

### 17.5 Cancellation semantics change

`run_once(..., render_fn=None)` now returns `None` immediately after `esc`/`enter`
(waits 0.5 s for a clean stop, otherwise leaves the daemon thread to die on its
socket). `run_flow` sets status `cancelled` and returns to the list; `run_batch`
sets `batch cancelled`. A custom `render_fn` can be passed to replace
`render_pending` (the batch screen uses this). Drawing errors are caught and only
set `status`, so a render bug cannot abort a request.

### 17.6 New App methods

| Method | Purpose |
|---|---|
| `render_member_picker(combo, idx)` | picker screen |
| `pick_member(tty_fd, combo)` | picker loop; returns `("test", member)`, `("all", None)` or `None` |
| `batch_summary(jobs, results)` | plain-text summary for the clipboard |
| `render_batch(title, jobs, results, current, spin, elapsed, state, done)` | batch screen |
| `run_batch(tty_fd, members, title, repeats=1)` | sequential batch runner + result key loop |
| `start_target(tty_fd, model, note=None)` | single flow, or repeated batch in heavy mode |

---

## 18. Providers section (p / --providers / --provider) and logging

A separate top-level section that works on 9Router providers instead of combos.

### 18.1 Where the data comes from

| Source | Used for |
|---|---|
| `GET /v1/models` (grouped by `owned_by`, combos excluded) | provider prefixes and their model lists (`srv` rows) |
| SQLite `providerConnections.data` (JSON) | connection id, name, active flag, `testStatus`, `errorCode`, `lastError`, `lastErrorAt`, `rateLimitedUntil`, `backoffLevel`, `defaultModel`, `modelLock_*`, `apiKey`, `providerSpecificData.prefix/baseUrl/apiType` |
| SQLite `providerNodes.data` (JSON) | node name/type/prefix/baseUrl/apiType for custom nodes (openai-compatible, embeddings, ...) |
| SQLite `combos.models` | unchanged (combo members) |
| `GET /api/providers/<connectionId>/models` (management API, CLI token) | the provider's own live model list, per connection - works for OAuth/builtin providers too |
| `GET /api/models` (management API) | the model catalog 9Router itself knows, filtered by provider alias |
| `GET /api/models/disabled?providerAlias=P` | which models are currently switched off for that provider |

`fetch_providers(key)` merges connections and nodes into a dict keyed by prefix, then
merges provider-id rows into their short alias (`codex` -> `cx`, `claude` -> `cc`, ...)
using `provider_id_alias_map()`, which reads 9Router's own CLI map from the installed
package. That is why `cx` now shows its real connection (`<account-name>`)
instead of `conn=0`. Locks and `defaultModel` that are not present in `/v1/models` become
`known` rows next to the `srv` rows so previously configured models can be tested
even after the vendor dropped them from its catalog.

API keys stay in memory (`conn["key"]`): `_scrub()` masks `sk-...`, `Bearer ...`, common
vendor prefixes (`gsk_`, `hf_`, `nvapi-`, `tvly-`, `vck_`, `thk_`, `oc_`, `ydc-`, `cfut_`, `fc-`,
`jina_`, `AQ.`, raw JWTs) and, through `_known_secrets()`, every literal key stored in
`providerConnections` plus the 9Router key, before anything is written to the screen or to disk. The management token is derived from
`~/.9router/machine-id` + `~/.9router/auth/cli-secret` (same value 9Router's own CLI sends)
and is never printed or logged.

### 18.2 Screens and keys

List screen -> `p` -> providers screen:

```
   #   PREFIX       CONN  STATUS                  MODELS  BASE / NODE
   1   antigravity  2     active                  0       (builtin)
  ...
   44   example      3     unavailable             19      https://api.example.com/v1
```
Keys: `up/down/home/end` move, `r` reload providers, `enter` open, `esc` back.

Provider detail screen (header: node, apiType, baseUrl, status, active, model counts;
then each connection with status/errorCode/backoff, lastError, locks, rate limit; then
last server-catalog and direct-probe results; then the model table where `new` rows are
shown in yellow):

| Key | Action |
|---|---|
| `enter` | test the highlighted model through 9Router (`start_target`, no combo fallback) |
| `a` | test every model of the provider (models + known ids + new candidates) as a batch, then write the report |
| `c` | fetch the **server model catalog**: live vendor list per connection + 9Router `/api/models` (+ direct `{baseUrl}/models` fallback); models the server lists but 9Router does not become yellow `new` rows |
| `+` | add the highlighted `new` model to 9Router's list for this provider - asks `[y = approve, n = cancel]`, then enables a disabled model or registers it as a custom model, verifies it in `/v1/models` (up to 3 reads, 1 s apart) and logs `provider-add`. Rows of origin `srv` or `known` are refused with a status line: only server-catalog `new` candidates can be added |
| `b` | add all `new` **live-server** candidates at once (one approval, one log line per model; catalog-only ids such as image/transcribe models are left to `+`) |
| `d` | direct upstream probe for the highlighted model: one tiny request straight to the vendor (bypasses 9Router; needs a connection with `baseUrl` + API key) |
| `e` | export the provider report to `logs/provider-<prefix>-<stamp>.md` |
| `h` / `r` | refresh providers from 9Router + SQLite |
| `esc` | back to the provider list |

#### What `c` (server catalog) actually does

It answers one question: *what does the provider's own server say it can serve, and
which of those models is missing from 9Router's list?*

1. **live** - for every connection of the prefix it calls
   `GET /api/providers/<connectionId>/models` (9Router itself talks to the vendor with
   the stored OAuth/API credentials). For `xing` this is the vendor's `/v1/models`;
   for `cx` (codex) it is the ChatGPT Codex backend model list.
2. **catalog** - `GET /api/models` filtered to `provider == prefix`: the models 9Router's
   own catalog knows for that alias.
3. **direct** - only when *live* returned nothing: `GET {baseUrl}/models` with the
   connection key (the old probe, still used for openai-compatible nodes).

The union of the three is compared with the current `/v1/models` list for that prefix.
Everything present on a server source but absent from 9Router is listed as a candidate
(`new`), with the sources that reported it and whether 9Router currently has it in its
`disabledModels` list (i.e. adding it means *enabling* it, not registering a new one).

Example for `cx`: live = 9 ids, catalog = 18 ids, 14 candidates (review variants,
`gpt-reserve`, image models, `transcribe`).

### 18.3 Provider-specific tests (beyond the combo tests)

1. **Server model catalog** (`fetch_provider_catalog`) - merges the live vendor list
   (`GET /api/providers/<connectionId>/models` per connection), 9Router's own catalog
   (`GET /api/models`) and, as a fallback, the direct `GET {baseUrl}/models` probe
   (`upstream_catalog_probe`, one request per connection key with a Codex-style UA).
   Reports HTTP status and id count per source/connection and the diff against the
   9Router list:
   - `new` (yellow rows): the server lists it, 9Router does not -> candidate to test
     and add;
   - models in 9Router but not in the live vendor list (the xing 404 case);
   - `disabled`: the model is known to 9Router but switched off, so adding it means
     enabling it.
2. **Add to 9Router** (`add_model_to_provider`) - after an explicit approval (`+` / `b`
   in the TUI, or `--add-model` + `--yes` on the CLI) it writes exactly one provider
   entry through 9Router's own management API:
   - in `disabledModels` -> `DELETE /api/models/disabled?providerAlias=P&id=M` (enable);
   - otherwise -> `POST /api/models/custom {providerAlias, id, type: "llm", name}`;
   - then it re-reads `/v1/models` to verify the model really appeared, and appends a
     `provider-add` log line with `action` (`enable` / `custom` / `already`), `ok`,
     `http` and `detail`. Nothing is written before the approval.
3. **Direct upstream probe** (`upstream_direct_probe`) - sends one streaming request
   straight to the vendor: `{baseUrl}/responses` for `apiType=responses` (UA
   `codex_cli_rs/0.200.0`, `originator`, `version` headers) or `{baseUrl}/chat/completions`
   otherwise, 32 tokens, 40 s timeout. Uses the same SSE parser (`_read_stream_lines`)
   and the same `diagnose()` as the normal tests, so a vendor 404 shows up raw alongside
   the `[404]` the 9Router wrapper turns into a 503 - that difference is exactly how the
   "wrapped 404 vs real 503" behaviour was found. Builtin OAuth providers (`cx`) have no
   API key to send, so the probe reports that and you use `enter` (through 9Router) instead.
4. **Connection health** - testStatus, errorCode, lastError, modelLocks, rate-limit window
   and backoff level for every connection of the prefix (read-only; the tester never
   edits the DB or resets locks).
5. **Single / group model tests** - the ordinary `run_test()` through 9Router, either one
   model or a batch of all of them (including the `new` candidates, so a model can be
   tested *before* it is added), honouring the active mode (quick/long/heavy).

### 18.4 Logging and reports (files written)

| File | Content |
|---|---|
| `logs/tests-YYYYMMDD.jsonl` | one JSON line per event: `ts` (local time with milliseconds and UTC offset), kind, model/prefix, ok, http, ttft, total, chars, mode, diagnosis, action, note/title |
| `logs/provider-<prefix>-<YYYYmmdd-HHMMSS>.md` | full provider report: provider block, connections table, 9Router model list, stale ids, server catalog (sources + new candidates + disabled flags), direct probe, test results table, summary |

`log_event()` is called from `run_flow` (kind `single`), `run_batch` (kind `batch`),
`loop_provider_detail` and `fetch_provider_catalog` (`provider-catalog`),
`upstream_direct_probe` callers (`provider-direct`), `add_model_to_provider`
(`provider-add`) and the CLI provider paths (`provider-test`, `provider-batch`).
`ts` is always `datetime.now().astimezone().isoformat(timespec="milliseconds")`, e.g.
`2026-12-16T17:59:05.907+03:30`, so every test, catalog fetch and model add in the
shared log can be ordered exactly.
`build_provider_report()` is markdown with ASCII only; `save_provider_report()` writes it
relative to the script folder (`logs/`). Nothing is ever written outside the project folder.

### 18.5 CLI additions

```
--providers                      print every prefix with models/conn/status/base
--provider PREFIX                info + connection health + model list + server catalog,
                                 writes the report, exits 0
--provider PREFIX --model M      test M via 9Router AND directly, writes the report,
                                 exits 0 only if the 9Router test passed
--provider PREFIX --all          test every model (mode repeats honoured), writes the report,
                                 exits 0 only if all passed
--provider PREFIX --add-model M  add M to the provider's 9Router list; asks for approval
                                 on a TTY, or requires --yes
--provider PREFIX --add-model M --yes   non-interactive approval + add + verify + log
```

`--model` accepts the bare id (`gpt-6.1-sol`) and prefixes it with the provider; the
direct probe strips the prefix again before calling the vendor. `--add-model` only
accepts ids that the server catalog (or the current list) actually reports, so a typo
cannot create a phantom model. `--add-model` without `--provider` exits 2 with a message
instead of being ignored.

### 18.6 New data-layer functions

| Function | Purpose |
|---|---|
| `_scrub(text)` | mask `Bearer ...`, `sk-...`, vendor key prefixes, `AQ.`/`eyJ` tokens and every literal stored key (`_known_secrets()`) |
| `iso_now()` | exact local timestamp (ms + offset) used by every log line |
| `log_event(record)` | append a scrubbed JSON line to `logs/tests-YYYYMMDD.jsonl` |
| `_db_rows(sql)` | read-only SQLite helper |
| `provider_id_alias_map()` | provider id -> /v1/models alias (`codex` -> `cx`) from 9Router's CLI map |
| `mgmt_token()` | CLI token for 9Router's own `/api` endpoints (never printed) |
| `mgmt_call(method, path, body)` | authenticated call to `/api/...`, returns (status, json, error) |
| `fetch_provider_nodes()` | providerNodes id -> prefix/baseUrl/apiType |
| `fetch_providers_raw()` | providerConnections merged with nodes (keys in memory only) |
| `fetch_provider_models(key)` | `/v1/models` grouped by owned_by, combos excluded |
| `fetch_providers(key)` | full provider dict incl. models, stale ids, status, active; merges provider ids into their aliases |
| `fetch_vendor_models(info)` | live per-connection model list via `/api/providers/<id>/models` |
| `fetch_9router_catalog(prefix)` | `GET /api/models` filtered by provider (5 min cache) |
| `fetch_provider_catalog(info)` | merge live + catalog (+ direct fallback), compute `new` candidates and `disabled` flags |
| `add_model_to_provider(prefix, model, name)` | enable or register one model, verify in `/v1/models`, log `provider-add` |
| `upstream_catalog_probe(info)` | direct `GET {baseUrl}/models` per connection (fallback source) |
| `upstream_direct_probe(info, model)` | one request straight to the vendor endpoint |
| `_read_stream_lines(resp, result, state, started, cancel)` | shared SSE parser (chat + responses styles) |
| `build_provider_report(info, catalog, direct, jobs, results)` | markdown report text |
| `save_provider_report(text, prefix)` | write report to `logs/` |

`fetch_connection_health()` was fixed to take the prefix from
`providerSpecificData.prefix` (it previously looked at a non-existent top-level field,
so the `[conn=status]` hints in the combo member list never appeared).

### 18.7 Review fixes (post-implementation audit)

- `_scrub()` now also masks every key value stored in `providerConnections` (literal match,
  cached by `_known_secrets()`) and the common vendor key prefixes, because 27 of 40 stored
  keys (`tvly-`, `gsk_`, `hf_`, `nvapi-`, `AQ.`, ...) were not covered by the old `sk-` /
  `Bearer` rules.
- Provider detail header shows the counts honestly: `models` (9Router list), `known-only`
  (lock/default ids only) and `new` (server-catalog candidates not yet in 9Router). The old
  line reported `known-only = len(rows) - len(models)` which silently included `new` rows.
- `+` refuses rows whose origin is `known` (lock/default-only ids): the CLI path already
  required the id to be server-listed, the TUI path did not.
- `--add-model` without `--provider` now exits 2 with an error instead of silently listing
  combos.
- Add verification re-reads `/v1/models` three times, 1 s apart, before declaring failure,
  and the failure text says the write may still have been accepted (no auto-rollback).
- `hint_bar()` truncates a single token that is wider than the terminal (`~` suffix) so a
  very narrow terminal can never overflow the frame.

### 18.8 Bugfix audit (2026-12-21)

Full changelog and verification details are recorded in `logs/bugfix-20261221.md`. Key
changes applied to `9router-combo-tester.command`:

- Fixed `run_test()` overwriting `result["models"]` with an empty local `seen_models`
  list on streaming responses; added `_parse_json_completion()` and `_extract_error_msg()`
  for safe non-streaming JSON and `HTTPError` handling (no `AttributeError`, no false
  `PASS` on empty choices, no literal `"None"` error string).
- Fixed `fit()` infinite loop for `width <= 0`, replaced naive ANSI width counting with
  `_ANSI_RE` + `_truncate_ansi()`, and replaced `U+00B7` in `hint_bar()` with ASCII `.`.
- Added `_provider_prefixes()`, `_bare_model_id()`, and `_full_model_id()` so vendor
  namespaces (`@cf/...`, `nvidia/...`, `openai/...` under `groq`) are preserved across
  provider diffs, catalog fetches, `add_model_to_provider()`, and CLI `--add-model`.
- Added dynamic catalog alias derivation (`_catalog_alias_map()`, `effective_alias_map()`)
  from `/api/models` `routedModel` prefixes (merges `cloudflare-ai -> cf` and resolves 32
  other aliases while keeping `opencode-zen` distinct from `oc`); fixed
  `fetch_connection_health()` and `fetch_9router_catalog()` to use resolved aliases.
- Fixed `_read_stream_lines()` to exclude reasoning/tool deltas from `content`, handle
  `response.incomplete` (`max_output_tokens`), and support immediate socket abort on `Esc`.
- Fixed `upstream_catalog_probe()` multi-connection aggregation,
  `upstream_direct_probe()` `responses` prompt/limit/JSON handling, `add_model_to_provider()`
  abort-on-failed-disabled-check, and CLI/TUI `--add-model` guard parity (lock-only refused).
- Filtered expired SQLite `modelLock_*` timestamps from `conn["locks"]` (retaining
  `conn["all_locks"]` for `known`-only discovery) and marked expired `rateLimitedUntil`.
- Fixed TUI/CLI hygiene: empty-list negative index guard, `render_result()` `hint_bar()`
  and `self.status`, clipboard return checks, `run_batch()` scrolling/attempt label/partial
  cancel preservation, `_scrub()` on displayed outputs, `--provider --model` test row in
  reports, CLI logging (`cli-test-members`, `cli-self-test`), `--no-tui` exit code on
  failure, 403/timeout diagnosis, millisecond report filenames, secret-cache mtime
  invalidation, and `NINEROUTER_TEST_TIMEOUT <= 0` rejection.

### 18.9 Full audit & hardening (2026-12-25)

Full details and provenance are recorded in `CHANGELOG.md`:

- **Commit 1 (`2c844b0`)**: initial project created in Hermes with DeepSeek v4.1 Flash
  and prepared for GitHub.
- **Commit 2**: comprehensive audit and bugfixes performed in Antigravity with Gemini
  Helium (High) covering secret scrubbing/truncate-after-scrub, WAL/OAuth secret cache
  invalidation, SQLite URI escaping, provider refresh crashes (`KeyError`/`IndexError`),
  locked cancellation race handling, `EOF` busy-loop fix, full CSI/UTF-8 `read_key()`,
  `SIGTERM`/`SIGHUP` terminal restoration, alias merging when absent from `/v1/models`,
  strict non-empty completion checks, response/error read caps, `diagnose()` ordering,
  `--no-tui` non-ANSI output, mutually exclusive/validated CLI flags, cross-platform
  clipboard fallback, and `decolua/9router` companion-tool documentation.
