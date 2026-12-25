<p align="center">
  <img src="assets/logo.png" width="160" alt="iAgent logo">
</p>

<h1 align="center">iAgent</h1>

<p align="center">
  <strong>A security-first terminal coding agent for macOS, wired into the Apple ecosystem.</strong>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-blue.svg" alt="License: Apache 2.0"></a>
  <img src="https://img.shields.io/badge/platform-macOS%2014%2B-lightgrey.svg" alt="Platform: macOS 14+">
  <img src="https://img.shields.io/badge/Swift-5.9%2B-orange.svg" alt="Swift 5.9+">
  <img src="https://img.shields.io/badge/Swift_packages-none-brightgreen.svg" alt="No third-party Swift packages">
</p>

## Contents

- [Overview](#overview)
- [Requirements](#requirements)
- [Installation](#installation)
- [Usage](#usage)
- [Apple ecosystem](#apple-ecosystem)
- [Keeping data private](#keeping-data-private)
- [Running offline with a local model](#running-offline-with-a-local-model)
- [Choosing a model](#choosing-a-model)
- [Config file](#config-file)
- [Project instructions](#project-instructions)
- [Anthropic specifics](#anthropic-specifics)
- [Development](#development)
- [Contributing](#contributing)
- [Security](#security)
- [License](#license)

## Overview

iAgent is a Claude-Code-style terminal agent written in Swift, with no third-party packages. The one bundled program is Anthropic's `ant` CLI, used only for the Anthropic login. It is wired into the Apple ecosystem: Mac, iPhone, iPad, Watch, Apple TV, AirPods, iCloud data. You can point it at any model:

- **Any OpenAI-compatible server**: OpenAI, OpenRouter, Ollama, LM Studio, vLLM, LiteLLM, Groq, DeepSeek, Together, …
- **Anthropic API** (native Messages API with streaming, adaptive thinking, and prompt caching)
- **Apple's on-device model** through the built-in `fm` command (macOS 27 with Apple Intelligence): no download, no key, nothing leaves the Mac

The coding tools are `read_file`, `write_file`, `edit_file`, `glob`, `grep`, `bash`, and `web_fetch`. Before it runs a command, changes a file, contacts a new web host, or touches anything outside the project, you're asked to approve the call (`y` / `a`lways / `n` / type feedback). Secret files and outgoing messages need confirmation every time, even with `--yolo`. See [SECURITY.md](SECURITY.md) for the full security model.

<p align="center">
  <img src="assets/screenshot-session.png" width="820" alt="iAgent session: bumping a version with an approved edit, refusing to read .env, and a numbered approval menu before adding a reminder">
</p>

## Requirements

- macOS 14 or later (Apple's on-device model needs macOS 27 with Apple Intelligence)
- Swift 5.9 or later (Xcode or the Command Line Tools)
- Optional: Xcode, for iPhone/iPad management and simulators
- A model: a browser sign-in for Anthropic or OpenAI (see [Signing in](#signing-in)), an API key for another cloud provider, or a local server such as Ollama, LM Studio or mlx-lm

## Installation

```bash
git clone https://github.com/rheno/iagent.git
cd iagent
scripts/build-release.sh                   # release build, signed with the hardened runtime → dist/iagent
cp dist/iagent dist/iagent-ant /usr/local/bin/   # or anywhere on PATH, but keep them together
iagent --help
```

## Usage

```bash
iagent                                  # interactive session
iagent "explain this repo"              # interactive, starting with a prompt
iagent -p "fix the failing test" --yolo # one-shot, auto-approve tools
git diff | iagent -p "review this diff" # one-shot from stdin
```

REPL commands: `/help`, `/model [id]`, `/clear`, `/tools`, `/yolo`, `/cost`, `/exit`. Type `/` to open a command
menu that filters as you type: ↑/↓ choose, Tab completes, Enter runs, Esc closes.

The prompt is a full line editor in a framed input box. The row under it lists the main keys, with the model (or, for
Apple's on-device model, the context use) on the right. ↑/↓ recall earlier inputs from this session (history is kept
in memory only, never written to disk). ←/→, Option-←/→ (by word), Ctrl-A/E, Ctrl-U/K/W and Ctrl-L work as in a shell.
For a new line, press Ctrl-J or Option-Enter, or end the line with `\`. Pasted text keeps its newlines and is not
submitted until you press Enter. Ctrl-C clears the input, Ctrl-C twice on an empty prompt (or Ctrl-D) exits, and
Ctrl-C during a turn stops it, including a long `grep`/`glob` search or an approval menu (the tool call is then
refused).

Output looks like Claude Code's. Replies start with ⏺ and are rendered as markdown (headings, lists, code, bold,
links). Tool calls show as `Read(…)`, `Update(…)`, `Search(…)` or `Bash(…)`, with a short result such as
`⎿ Found 5 files`. While iAgent waits, a ✦ "Thinking…" line glows in Apple Intelligence colors with the elapsed time.
Piped output (`-p`) stays plain text.

## Apple ecosystem

On top of the coding tools, the agent gets tools for your whole Apple setup. Just ask in plain language, for example: *"what Apple devices do I have nearby?"*, *"remind me on my phone in 20 minutes to call Dina"*, *"what's on my calendar tomorrow?"*, *"AirDrop report.pdf to my iPhone"*, *"install build/App.ipa on my iPad"*, *"turn off the living room lights"* (via a Shortcut).

| Tool | What it reaches | How |
|---|---|---|
| `apple_devices` | This Mac, USB/Wi-Fi-paired iPhone/iPad/Watch/TV, simulators, Bluetooth accessories (AirPods, keyboards, with battery levels), Apple devices on the LAN (iPhone, iPad, Mac, Apple TV, HomePod) | `system_profiler`, devicectl / libimobiledevice, Bonjour |
| `ios_device` | Physical iPhone / iPad / Watch / Apple TV: info, battery, apps, processes, install/uninstall/launch, copy files in and out of app containers, screenshot, syslog | `xcrun devicectl` (Xcode), falls back to `libimobiledevice` |
| `simulator` | iOS/iPadOS/watchOS/tvOS/visionOS simulators: boot, install, launch, open URL, screenshot, push notification, appearance, location | `xcrun simctl` (Xcode) |
| `airdrop` | Send files/URLs to a nearby iPhone, iPad or Mac (you pick the recipient in the AirDrop sheet) | `NSSharingService` |
| `reminders` | Lists, list, add (a due time also alerts on iPhone/Watch), complete, delete | EventKit, iCloud sync |
| `calendar` | Calendars, events in a range, add (with alert), delete | EventKit, iCloud/Google/Exchange |
| `contacts` | Search by name, email or phone | Contacts framework |
| `notes` | Folders, recent, search, read, create, append | Notes.app via JXA |
| `messages` | Send an iMessage/SMS (with an optional attachment) | Messages.app via AppleScript |
| `shortcuts` | List and run your Shortcuts, which also covers HomeKit/Home, Focus modes and app actions | `shortcuts` CLI |
| `mac` | Notification, say, clipboard (Universal Clipboard puts it on your iPhone/iPad), open URL/app/file, screenshot, volume, dark mode, battery, Wi-Fi, running apps, now playing, display sleep | built-in commands |
| `applescript` | Any scriptable Mac app (Music, Safari, Mail, Finder, Photos, Keynote, …) | `osascript` |
| `apple_fm` | Hand a text task (summarize, classify, extract, rewrite) to Apple's on-device model, optionally with a file and a JSON Schema for structured output. The file is processed on your Mac; only the answer goes back to the main model | `fm respond` (macOS 27) |

**Setup for iPhone/iPad over USB/Wi-Fi.** Install Xcode for `devicectl`/`simctl`, or run `brew install libimobiledevice` for the USB-only basics. Then connect the device, unlock it, and tap **Trust**.

**Privacy prompts.** macOS asks once per capability: Reminders, Calendars, Contacts, Automation (Notes/Messages/System Events), Screen Recording (screenshots), and Local Network (Bonjour scan). Approvals are stored for your terminal app under System Settings → Privacy & Security. The binary embeds an `Info.plist` with usage descriptions, so these prompts work.

**Approvals.**
- Read-only actions (device scans, listing reminders/events, battery, …) run without asking.
- Personal data reads (contacts, notes, clipboard) and any change ask first, with a numbered menu: 1 Yes, 2 Yes and
  don't ask again this session, 3 No (then say what to do instead). Pick with ↑/↓ and Enter, a digit, or y/a/n; Esc
  means No. `--yolo` skips the menu.
- `messages` always asks before each message, even with `--yolo`, and can't be used in non-interactive runs. The same goes for writing shell-startup files.
- Secret files (`.env`, SSH/cloud keys) are never read for a cloud model. With `--local` they can be read after confirming each time.
- A hard-linked file inside the project asks before it is read, since a hard link can't be traced to its other
  names (it could be `~/.aws/credentials`). `grep` skips such files unless you search that file.

**Not possible from macOS:**
- Find My locations.
- Remotely controlling another device's screen.
- Reading iPhone app data outside app containers.
- Reading your Messages history.

Apple TV/HomePod playback control needs a third-party tool such as `pyatv`. Use `--no-apple` to drop these tools for small models.

Debug a tool without a model:

```bash
iagent --run-tool apple_devices '{}'
iagent --run-tool reminders '{"action":"lists"}'
iagent --run-tool mac '{"action":"battery"}'
```

## Keeping data private

**Secrets are always masked.** Before anything is sent to the model (your messages, tool results, project
instruction files), iagent replaces credentials with `[REDACTED]` and tells you when it did:

- known formats: Anthropic/OpenAI/GitHub/GitLab/Slack/AWS/Google/Stripe/npm/Hugging Face keys, JWTs, private key blocks
- `user:password@` in URLs, `Bearer …` tokens, and `password=`/`token:`/`API_KEY=` style values containing letters and digits
- the exact value of your API key, of every environment variable named like `*KEY*`, `*TOKEN*`, `*SECRET*`, `*PASSWORD*`, and of custom `headers` with such names (e.g. `Authorization`)

Secret files are never read for a cloud model at all. Masking is pattern-based. A secret in an unusual format can
still get through, so for confidential work use local-only mode.

**System tools can't be swapped out.** `osascript`, `open`, `pbcopy`, `say`, `screencapture` and the other macOS
tools always run from `/usr/bin`, `/bin`, `/usr/sbin` or `/sbin`, so a folder on your PATH (`.`,
`./node_modules/.bin`) can't put its own copy in their place. Tools from elsewhere, such as Homebrew's
`idevice_id`, are still found on PATH.

**Local-only mode keeps everything on this Mac.** Turn it on with `iagent --local`, `"localOnly": true` in the config,
or `IAGENT_LOCAL_ONLY=1`. In this mode:

- The model server must be on this Mac (`localhost`, `127.0.0.1`, `::1`). Cloud APIs and LAN servers are refused, and
  the provider defaults to Apple's on-device model (`fm`) even if you are signed in to a cloud provider. With `-m <model>`, or on a Mac without
  `fm`, it defaults to Ollama instead. Example: `iagent --local -m qwen3-coder`.
- Tools that send data elsewhere are removed: `web_fetch`, `messages`, `airdrop`, `shortcuts`, `applescript`,
  `ios_device`, `apple_devices`.
- Actions that sync through iCloud or reach other devices are blocked: reminder/calendar/note changes,
  `mac open`, `mac clipboard_set` (Universal Clipboard), `simulator openurl`/`raw`.
- `bash` runs in a macOS sandbox. It can't connect to anything but localhost, resolve DNS names (so data can't leave
  inside a hostname), open apps or URLs, send Apple Events, or write to cloud-synced folders (iCloud Drive, and
  Dropbox, OneDrive or Google Drive under `~/Library/CloudStorage`). `localhost` still resolves. Builds, git, and tests
  that don't need the network work normally.
- Keep the project itself out of synced folders (for example `~/Documents` with iCloud Desktop & Documents on): there,
  every file change is uploaded, whatever mode iAgent runs in.

## Running offline with a local model

### Apple's on-device model (`fm`)

On macOS 27 with Apple Intelligence on, the model is already on your Mac. Agree to the terms once, then start iAgent:

```bash
sudo fm license        # once per Mac
iagent --local         # or just `iagent` when you aren't signed in to a provider
```

iAgent starts `fm serve` on `127.0.0.1:8642` and stops it again when it exits. If a server is already listening
there, iAgent uses it only if your own account started it; on a shared Mac, another user's server is refused, since
it would receive your prompts. To run your own server, start it with `fm serve --port <n>` and pass
`--base-url http://127.0.0.1:<n>/v1 -m system`.

With `fm`, iAgent is a chat assistant only: no file, command or Apple tools. On macOS 27.0, `fm serve` can't call
tools (given a tool list, the model never returns a tool call), and the long agent prompt made it refuse ordinary
questions. Instead it gets a short prompt (about 200 tokens) with the current time, refreshed on every message.
Use it for questions, explanations and code snippets; use a larger model for work on your files.

The model's context holds 4,096 tokens, and iAgent measures it with `fm count-tokens`:

- At startup it counts its prompt and loads `AGENTS.md`, `CLAUDE.md` and `.iagent.md` only while they fit with
  1,024 tokens left for the conversation. A file that doesn't fit is skipped with a warning, so keep a short
  `.iagent.md` for this model.
- The row under the input box shows the context use, e.g. `250 / 4096 tokens`. Once it is three-quarters full, a
  yellow line suggests `/clear`.
- A message that won't fit is stopped before it is sent. `/clear` starts a fresh conversation.

With a larger main model (Claude, GPT, …), the `apple_fm` tool lets that model hand text work to the on-device
model instead, e.g. "summarize notes.txt on-device".

### Other local servers

1. Install a local model server and download a model while you still have internet:

   ```bash
   brew install ollama
   ollama serve &                 # listens on http://localhost:11434
   ollama pull qwen3-coder
   ```

   Or use LM Studio: download and load a model, then start its local server (`http://localhost:1234/v1`).

   Or use [mlx-lm](https://github.com/ml-explore/mlx-lm) (Apple Silicon only, runs on the GPU through MLX):

   ```bash
   pipx install mlx-lm            # or: pip install mlx-lm
   mlx_lm.server --model mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit   # http://localhost:8080/v1
   ```

   The model downloads from Hugging Face on first start and is cached in `~/.cache/huggingface`. After that it works offline.
   The server is local, but keep it bound to `127.0.0.1` (the default); `--local` refuses it otherwise.

2. Start iAgent in local-only mode:

   ```bash
   iagent --local -m qwen3-coder                  # Ollama
   iagent --local --provider lmstudio -m <loaded-model>
   iagent --local --provider mlx -m mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit
   ```

   Once the model is downloaded, no internet is needed.

3. To make this the default, add a profile to `~/.iagent/config.json`:

   ```json
   { "profile": "local",
     "profiles": { "local": { "provider": "ollama", "model": "qwen3-coder", "localOnly": true } } }
   ```

   For mlx-lm use `{ "provider": "mlx", "model": "<the model id you passed to mlx_lm.server>", "localOnly": true }`.
   Then plain `iagent` runs offline. Use `IAGENT_PROFILE=<name>` to pick another profile for one run.

Small models may struggle with the full tool list. Add `--no-apple` to drop the Apple device tools.

## Choosing a model

| Provider | Command | Sign-in or key env var |
|---|---|---|
| Anthropic | `iagent --provider anthropic` (default model `claude-opus-5-5`) | `iagent --login anthropic` |
| OpenAI | `iagent --provider openai -m <id>` (the sign-in lists your models) | `iagent --login openai` |
| OpenRouter | `iagent --provider openrouter -m qwen/qwen3-coder` | `OPENROUTER_API_KEY` |
| Apple on-device | `iagent --provider fm` (model `system`) | – |
| Ollama | `iagent --provider ollama -m qwen3-coder` | – |
| LM Studio | `iagent --provider lmstudio -m <loaded-model>` | – |
| mlx-lm | `iagent --provider mlx -m <model-id>` | – |
| Any OpenAI-compatible | `iagent --base-url http://host:8000/v1 -m <id> --api-key-env MY_KEY` | your choice |
| Anthropic-compatible gateway | `iagent --base-url https://gw.example.com --kind anthropic -m <id>` | `ANTHROPIC_API_KEY` |

If you don't pass `--provider`, iAgent uses Anthropic if you are signed in there, then OpenAI, then OpenRouter if `OPENROUTER_API_KEY` is set. Otherwise it uses Apple's on-device model (`fm`). On a Mac without `fm`, or when `-m` names another model, it uses local Ollama.

The model needs to support tool/function calling. Small local models often struggle with multi-step agent work.

## Signing in

Anthropic and OpenAI open your browser to log in, so no key goes into an environment variable or a file:

```bash
iagent --login                      # choose from a menu, or name the provider:
iagent --login anthropic            # opens the Claude Console
iagent --login openai               # Continue with ChatGPT
iagent --logout openai              # or anthropic
```

- **Anthropic** opens the [Claude Console](https://platform.claude.com), where you log in and pick a workspace. There is no key to create or copy. The login is done by Anthropic's own [`ant` CLI](https://github.com/anthropics/anthropic-cli), which ships next to iAgent as `iagent-ant`, so keep the two files in the same folder. It is kept in `~/.iagent/anthropic`, separate from any `ant` or Claude Code login, and renewed for you; after some weeks you log in again. Usage is billed to your Console organization, not to a claude.ai plan; Anthropic [doesn't let other apps offer claude.ai login](https://code.claude.com/docs/en/legal-and-compliance). Max, Ultra and Team plans include [monthly API credits](https://platform.claude.com/docs/en/about-claude/api-credits-for-subscribers) you can claim for your Console organization.
- **OpenAI** uses your ChatGPT plan ([Sign in with ChatGPT](https://developers.openai.com/siwc/token-sharing-open-source), a preview; needs an eligible plan such as Plus or Pro). Manage or limit iAgent's share in [ChatGPT usage settings](https://chatgpt.com/settings/usage). The sign-in is kept in your macOS Keychain. After you rebuild iAgent, macOS may ask once whether the new binary may use it. `--max-tokens` has no effect here, since OpenAI doesn't accept it on this route. To switch accounts, run `iagent --login openai --new-account`.
- **`ANTHROPIC_API_KEY` and `OPENAI_API_KEY` are no longer used for these two APIs.** Where no browser is available, such as in CI, choose a key explicitly: `--api-key-env ANTHROPIC_API_KEY`, `apiKeyEnv` or `apiKeyKeychain` in the config, or `IAGENT_API_KEY`.
- A sign-in is sent only to `api.anthropic.com` or `api.openai.com`. Gateways and other servers (`--base-url`) keep using their own API key.

## Config file

Settings are applied in this order, with later ones winning: `~/.iagent/config.json`, then `IAGENT_*` env vars, then CLI flags.

```json
{
  "profile": "local",
  "profiles": {
    "local":  { "provider": "ollama", "model": "qwen3-coder" },
    "claude": { "provider": "anthropic", "model": "claude-opus-5-5", "effort": "high" },
    "router": { "provider": "openrouter", "model": "anthropic/claude-sonnet-5-5" },
    "corp":   { "baseURL": "https://llm.internal/v1", "apiKeyEnv": "CORP_LLM_KEY", "model": "llama-4",
                "headers": { "X-Team": "devops" } }
  }
}
```

To switch profiles for a single run: `IAGENT_PROFILE=claude iagent`. Other env vars: `IAGENT_PROVIDER`, `IAGENT_MODEL`, `IAGENT_BASE_URL`, `IAGENT_API_KEY`, `IAGENT_EFFORT`, `IAGENT_LOCAL_ONLY`.

Keys: `provider`, `kind` (`openai`|`anthropic`), `baseURL`, `model`, `apiKey`, `apiKeyEnv`, `apiKeyKeychain` (+ optional `apiKeyKeychainAccount`), `maxTokens`, `effort`, `thinking` (bool), `headers`, `allowInsecureHTTP` (bool), `appleTools` (bool), `localOnly` (bool), `trustedProjects` (list of folders).

For a provider that needs an API key, store the key in the macOS Keychain instead of the file:

```bash
security add-generic-password -s iagent-openrouter -a iagent -w   # prompts for the key
```

Then reference it in the profile: `{ "provider": "openrouter", "apiKeyKeychain": "iagent-openrouter" }`. Never put a plaintext `apiKey` in the file. If you must, `chmod 600 ~/.iagent/config.json`; iAgent warns if other users can read a config that holds an `apiKey` or a credential header such as `Authorization` or `X-Api-Key`.

Remote servers must use `https://`. Plain `http://` is accepted only for localhost/LAN servers such as Ollama and LM Studio.

## Project instructions

If the working directory has an `AGENTS.md`, `CLAUDE.md`, or `.iagent.md`, it can be added to the system prompt. These files steer the model, so a cloned repo could use them to slip in instructions. iAgent shows the start of each file and asks whether to trust the folder. The answer lasts for this session only.

To load them without asking, list the folder in the config file:

```json
{ "trustedProjects": ["~/code/my-app"] }
```

Non-interactive runs (`-p` with piped input, CI) can't ask, so they load instruction files only for folders in `trustedProjects`. The files must be regular files inside the project, up to 1 MB. A symlink to somewhere else is skipped.

## Anthropic specifics

- Requests use adaptive thinking (in a terminal it stays behind the ✦ "Thinking…" line and is summed up as "Thought
  for 4s"; piped output shows it dimmed) with `output_config.effort` (`--effort`, default `high`). Use `--no-thinking` for models without adaptive thinking. It is skipped automatically for Haiku.
- Assistant content blocks, including thinking blocks and their signatures, are sent back unchanged on later turns. The history is append-only.
- Prompt caching is on (`cache_control` at the top level), so the conversation prefix is reused across tool-loop iterations. You can see cache reads with `/cost`.
- On `api.anthropic.com`, two more things are turned on:
  - `eager_input_streaming` for tools.
  - Server-side refusal fallbacks (`fallbacks: "default"`) for Opus 5.5 / Opus 5 / Fable 5.1 / Sonnet 5.5.

  Neither is sent through custom gateways.

## Development

```bash
swift build                                         # debug build → .build/debug/iagent
scripts/fetch-ant.sh                                # once, for --login anthropic in the debug build
swift test < /dev/null                              # run the test suite
.build/debug/iagent --run-tool glob '{"pattern":"**/*.swift"}'   # exercise a tool without a model or API key
```

Redirecting stdin for `swift test` makes the session non-interactive, which enables the tests that check approvals
are refused without a terminal. The tests don't cover the providers' HTTP streaming or the Apple tools (privacy
prompts, Xcode, real devices); exercise those by hand with `--run-tool`.

### Layout

```
Sources/iAgent/
  main.swift               CLI flags, REPL, slash commands, one-shot mode
  LineEditor.swift         interactive prompt: framed input box, line editing, history, / command menu, approval menu
  Agent.swift              agent loop (model → tools → model …), system prompts, stream renderer
  Render.swift             Claude Code–style output: ⏺ markdown replies, tool names and results, ✦ spinner
  AppleFM.swift            Apple's on-device model: fm serve, context fitting (fm count-tokens), apple_fm tool
  Config.swift             presets, config file / env / flag resolution
  Models.swift             message types, provider protocol, HTTP+SSE helpers with retry
  OpenAIProvider.swift     Chat Completions streaming + tool calls
  AnthropicProvider.swift  Messages API streaming + tool_use/tool_result
  Tools.swift              coding tools + permission/approval checks
  Process.swift            argv-based process runner (system tools from system folders), osascript bridge
  AppleDevices.swift       apple_devices, ios_device, simulator, airdrop (+ Bonjour, AirDrop helper)
  ApplePIM.swift           reminders, calendar, contacts, notes, messages
  AppleMac.swift           shortcuts, mac, applescript
  Support.swift            terminal styling, JSON helpers, Ctrl-C handling
  Security.swift           output sanitizer, path policy, secret scrubbing, transport rules
Tests/iAgentTests/
  SecurityTests.swift      regression tests for every control in SECURITY.md
  ToolTests.swift          coding-tool behavior (read/write/edit/glob/grep/bash/web_fetch, invalid JSON, Ctrl-C),
                           date parsing, Wi-Fi interface lookup
  AppleFMTests.swift       Apple on-device model: context fitting, chat prompt, fm schema, apple_fm approvals
  RenderTests.swift        markdown rendering, tool result lines, spinner text, banner icon
  LineEditorTests.swift    prompt editing, history, / completion and wrapping
Info.plist                 privacy usage descriptions embedded into the binary
iAgent.entitlements        hardened-runtime entitlements (Apple Events, Calendars, Contacts only)
scripts/build-release.sh   signed release build
scripts/fetch-ant.sh       downloads and checks the pinned ant CLI (iagent-ant)
SECURITY.md                threat model, controls, standards mapping, residual risks
AGENTS.md                  architecture and conventions for contributors and coding agents
LICENSE                    Apache License 2.0
```

Adding a tool means adding one `Tool(...)` to `Toolbox` (or `AppleTools.all`). It works with both providers.

## Contributing

Contributions are welcome: bug reports, fixes, new tools and documentation.

1. Fork the repository and create a branch from `main`.
2. Read [AGENTS.md](AGENTS.md) for the architecture, conventions and hard constraints, and [SECURITY.md](SECURITY.md)
   before touching permission, path, process or network code.
3. Keep the project free of third-party dependencies (Apple frameworks only; the bundled `ant` CLI is the one exception).
4. Add or update tests. A security change must keep `SecurityTests.swift` green and add a regression test.
5. Run `swift build` and `swift test < /dev/null`, then open a pull request that explains what changed and why.

Please never commit credentials, API keys or personal data, including in test fixtures (use obviously fake values) and
screenshots (use a staged demo).

By submitting a contribution, you agree that it is licensed under the Apache License 2.0, as described in section 5
of the license.

## Security

iAgent's threat model, controls and residual risks are documented in [SECURITY.md](SECURITY.md). Please report
vulnerabilities privately as described there, not in a public issue.

## License

iAgent is licensed under the [Apache License 2.0](LICENSE). See [NOTICE](NOTICE) for attribution.
