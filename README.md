# 9Router Combo Tester

A single-file, dependency-free interactive terminal client (`.command`) and CLI diagnostic **companion tool** for [9Router](https://github.com/decolua/9router) (`http://127.0.0.1:20128` by default).

> **Note:** This project is a companion utility for [9Router](https://github.com/decolua/9router) ([9router.com](https://9router.com)) — it is **not** a standalone application. You need a running 9Router instance to list combos, inspect providers, and run requests.

![9Router Combo Tester main menu](./assets/main-menu.jpg)

- Lists 9Router combos and provider prefixes with connection health from 9Router's SQLite database (read-only).
- Sends real streaming requests (or batch/direct upstream probes) and reports TTFT, total latency, HTTP status, exact answering upstream model IDs, token usage, and structured failure diagnosis.
- Includes bounded, opt-in retries with visible cooldowns, interactive provider/model inspection, catalog diffing, safe model enable/add flows, and scrubbed JSONL/Markdown logging.

## Requirements

- **Python 3** (standard library only; no third-party packages required)
- **macOS** recommended (double-click `.command` launcher and `pbcopy` clipboard support; CLI works on POSIX terminals with `termios`/`tty`, and clipboard falls back to `wl-copy`/`xclip`/`xsel`/`clip`)
- A running [9Router](https://github.com/decolua/9router) instance (default: `http://127.0.0.1:20128`)

## Setup

1. Clone or copy this directory anywhere (all project paths are resolved relative to the script).
2. Copy `api-key.txt.example` to `api-key.txt` and put your 9Router API key on the first line:

   ```bash
   cp api-key.txt.example api-key.txt
   ```

   Key lookup order:
   1. `NINEROUTER_KEY_FILE` (absolute or relative to the script folder)
   2. `api-key.txt`, `9router default key.txt`, `key.txt`, or `api_key.txt` in the script folder
   3. Same filenames in the parent folder
   4. `~/.hermes/.env` (`NINEROUTER_KEY=...`) as a last resort

3. Ensure the script is executable:

   ```bash
   chmod 755 9router-combo-tester.command
   ```

## Usage

### Interactive TUI

Double-click `9router-combo-tester.command` in Finder (macOS) or run:

```bash
./9router-combo-tester.command
```

Main screen keys:

| Key | Action |
|---|---|
| `up` / `down` / `home` / `end` / `pgup` / `pgdown` | Navigate combos |
| `enter` | Test selected combo (fallback allowed) |
| `m` | Open member picker to test one combo member directly |
| `a` | Test all members of the selected combo sequentially (batch table) |
| `p` | Open providers section (prefixes, connection health, catalog diff, probes, batch) |
| `l` | Cycle test profile (`quick` -> `long` -> `heavy`) |
| `r` / `ctrl-l` | Reload combos, members, connection health, and server status |
| `ctrl-c` / `ctrl-d` | Quit cleanly |

Inside the providers section (`p`), press `enter` on a provider to inspect its models, fetch live/catalog diffs (`c`), test one (`enter`) or all (`a`) models, run a direct upstream probe (`d`), add server-listed candidates with confirmation (`+` / `b`), or export a Markdown report (`e`).

### CLI Modes

```bash
# List combos
./9router-combo-tester.command --list

# Run one non-interactive test (with optional bounded retries)
./9router-combo-tester.command --self-test <combo-or-model>
./9router-combo-tester.command --self-test <combo-or-model> --retry

# Test every member of a combo directly (no fallback)
./9router-combo-tester.command --test-members <combo> --mode quick|long|heavy

# Inspect providers and a specific provider
./9router-combo-tester.command --providers
./9router-combo-tester.command --provider <prefix>

# Test one or all models of a provider
./9router-combo-tester.command --provider <prefix> --model <model-id>
./9router-combo-tester.command --provider <prefix> --all --mode long

# Add a server-listed candidate model (prompts unless --yes is passed)
./9router-combo-tester.command --provider <prefix> --add-model <model-id> --yes
```

## Configuration (Environment Variables)

| Variable | Default | Purpose |
|---|---|---|
| `NINEROUTER_HOST` | `http://127.0.0.1:20128` | Target 9Router base URL |
| `NINEROUTER_KEY_FILE` | unset | Custom key file path (absolute or relative to script dir) |
| `NINEROUTER_DB` | `~/.9router/db/data.sqlite` | Read-only 9Router SQLite database path |
| `NINEROUTER_TEST_TIMEOUT` | profile default (`90`/`300`/`600` s) | Per-attempt timeout override (positive float) |
| `NINEROUTER_COOLDOWNS` | `10,30,180` | Comma-separated retry cooldown ladder in seconds |

### Test Profiles

- `quick`: short `PONG9` prompt, 64 max tokens, 90 s timeout, 1 run
- `long`: 500+ word explanation, 1500 max tokens, 300 s timeout, 1 run
- `heavy`: 1200+ word report, 4096 max tokens, 600 s timeout, 3 runs

## Logs & Privacy

- Runtime logs are written locally to `logs/tests-YYYYMMDD.jsonl` and exported reports to `logs/provider-<prefix>-<stamp>.md`.
- `logs/` and key files (`api-key.txt`, `.env`, etc.) are excluded by `.gitignore`.
- The tool never prints or intentionally logs raw API keys and applies regex + literal key scrubbing before writing logs, reports, or UI output.
- For technical internals, see [9router-combo-tester.md](./9router-combo-tester.md).

## Related

- Upstream gateway: [decolua/9router](https://github.com/decolua/9router) ([9router.com](https://9router.com))
- Technical reference: [9router-combo-tester.md](./9router-combo-tester.md)
- Changelog & provenance: [CHANGELOG.md](./CHANGELOG.md)

## License

Copyright (c) 2026 Nima Behkar (https://nimabehkar.ir)

Free for personal use, testing/evaluation, and non-commercial academic or scientific research conducted by accredited or reputable institutions. Commercial use requires a separate written commercial license from https://nimabehkar.ir. See [LICENSE](./LICENSE) for full terms.
