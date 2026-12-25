# Changelog

All notable changes and development provenance for `9router-combo-tester` are documented here.

## Commit 2 - 2026-12-25 (Antigravity / Gemini Helium (High))

Full code audit, security/scrubbing hardening, crash fixes, and CLI/TUI bugfixes.

- **Security & secret scrubbing**
  - Always call `_scrub()` before truncating text across SSE errors, JSON completions, direct probes, reports, UI screens, and CLI output.
  - Added recursive `_scrub_obj()` for `log_event()`, file write locking (`_LOG_LOCK`), single timestamp source for filename/`ts` consistency, and `0o600` permissions on logs and reports.
  - Expanded `_known_secrets()` to include OAuth/auth secret fields (`accessToken`, `refreshToken`, `idToken`, `clientSecret`, `token`, `secret`, `password`) and `_MGMT_TOKEN`, track SQLite `-wal`/`-shm` mtimes, guard cache updates with `_SECRET_LOCK`, throttle disk stat/key reads, and avoid caching transient DB failures.
  - Fixed `_SECRET_PATTERNS` (`\bsk-` boundary, preserve exact prefix on 3-char tokens, full 3-segment JWT masking) and broadened `Bearer` token masking.
  - Scrubbed previously unmasked outputs in `--list`, `--providers`, `--provider --all`, `render_providers`, `render_provider_detail`, `header`, and `render_list`.
  - Properly URL-escaped `DB_PATH` in SQLite read-only URIs (`_sqlite_ro_uri()`).
  - Validated `http`/`https` schemes in `_join_api_url()`, sanitized report filenames against traversal/control chars, and used exclusive file creation (`"x"`).
  - Masked keys of length <= 6 completely (`"***"`).
- **Concurrency & terminal reliability**
  - Fixed `run_test()`/`_abort_response()` cancellation race during `urlopen()` using a locked `"aborted"` flag so cancelled threads close sockets immediately.
  - Handled `"quit"` (`EOF`/`EIO`/`Ctrl-D`) in `App.run_once()` to prevent 100% CPU spinning.
  - Removed `"enter"` as a cancel key in `run_once()` so hints match behavior and accidental Enter does not abort batches.
  - Rewrote `read_key()` to parse full CSI/SS3 sequences (no stray `~` after `PgUp`/`PgDn`, no bogus `"esc"` on Delete/modified arrows/Alt keys), accumulate multi-byte UTF-8 input, and use an 80 ms inter-byte timeout.
  - Added `SIGTERM`/`SIGHUP` handlers in `App.loop()` to restore cursor visibility and `termios`.
  - Fixed `Screen` narrow-terminal floor (`60` -> `20`), applied `colour` in `Screen.box_line()`, aligned `render_batch()` columns with `fit()`, and improved `visible_len()`/`_truncate_ansi()`/`wrap()`/`hint_bar()`.
- **Provider, catalog, probe & completion logic**
  - Fixed `KeyError: 'prefix'` in `loop_provider_detail()` / `provider_models()` when a provider disappears on refresh, and `IndexError`/negative index in `loop_providers()` on empty lists.
  - Rekeyed builtin providers into their alias in `fetch_providers()` even when missing from `/v1/models`, and prevented synthetic `"chat"` default from blocking real `apiType` (e.g. `"responses"`).
  - Fixed `provider_id_alias_map()` Finder PATH fallbacks, gave observed `/api/models` routed prefixes priority in `effective_alias_map()`, warmed catalog cache in `fetch_connection_health()` and `add_model_to_provider()`, and invalidated catalog cache after successful writes.
  - Added backoff tracking for stale `_CATALOG_CACHE`, fixed empty-200 error messaging in `fetch_9router_catalog()`, deduplicated `direct` ids, URL-encoded `cid` and `prefix` with `safe=""`, and validated `disabled` lists.
  - Fixed `add_model_to_provider()` empty-id guard, 2xx `error` check, and per-attempt `try/except` inside the verification loop.
  - Required non-empty text content for `ok=True` in `_parse_json_completion()`, `upstream_direct_probe()`, and `run_test()` (preventing model-only false `PASS`).
  - Added response/error read size caps, guarded `exc.read()` with `exc.close()`, parsed >600-byte error JSON before slicing in `upstream_direct_probe()`, sent Codex headers only for Codex/responses connections, and handled multimodal content lists and `output_text`.
  - Hardened `_read_stream_lines()`: multi-line SSE `data:` buffering, `ttft` stamped on first non-empty text chunk, immediate stop on terminal `error`/`response.failed`, and strict `list` type checks.
  - Improved `diagnose()` ordering (specific errors before generic `"upstream request failed"`), HTTP 401 context for `direct-probe`, HTTP >= 400 exclusion for `[Error] `, and separate DNS diagnosis.
  - Pruned added models from `provider_catalogs[prefix]["new"]`, kept passed rows on `t` ("retest failed only") in `run_batch()`, excluded unregistered `"new"` rows from provider `a`, tracked `added`/`already`/`failed` in `b`, rendered `"adding ..."` progress, surfaced `self.status` in `render_member_picker()`, and made `ask_confirm()` case-insensitive.
- **CLI, portability & env hygiene**
  - Fixed `HOST` trailing slashes, empty env var handling, `expanduser()` on `NINEROUTER_DB`/`NINEROUTER_KEY_FILE`, and `math.isfinite()` check on `NINEROUTER_TEST_TIMEOUT`.
  - Fixed `_parse_iso_ts()`/`_is_future_ts()` for `"0"`/`"false"`/`"null"`, numeric epochs, lowercase `z`, and variable fractional seconds on Python < 3.11.
  - Used `add_mutually_exclusive_group()` for CLI modes, validated dependent flags (`--model`, `--all`, `--yes`, `--retry`), prevented combining `--add-model`/`--model`/`--all`, honored `repeats` in `--provider --model`, and handled `EOFError`/`KeyboardInterrupt` cleanly.
  - Fixed `--no-tui` / non-TTY stdout to suppress ANSI redraws (`app.reload(render=False)`) and check `sys.stdout.isatty()`.
  - Made `copy_to_clipboard()` cross-platform (`pbcopy`, `wl-copy`, `xclip`, `xsel`, `clip`) with `DEVNULL` and `timeout=5`.
  - Documented companion-tool status and upstream link to `https://github.com/decolua/9router`.

## Commit 1 (`2c844b0`) - 2026-12-25 (Hermes / DeepSeek v4.1 Flash)

- Initial project created in **Hermes** using **DeepSeek v4.1 Flash**.
- Prepared for GitHub with `.gitignore`, `api-key.txt.example`, `LICENSE`, `README.md`, sanitized `9router-combo-tester.md`, and removal of `__pycache__/`.
