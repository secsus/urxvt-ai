# urxvt AI

A Perl extension for **rxvt-unicode** that turns a plain-language request into a shell command. Review the command inside your terminal, then press **Enter** to accept or **Esc** to cancel. You can also record a terminal session without connecting a model.

## From a question to a command

With the sample log below, press **F12**, type *Count requests by status code in descending order*, and press **Enter**. The proposal appears at the bottom of the window. The first Enter sends the question. A second Enter approves the command.

![urxvt showing four sample log entries and a proposed awk and sort pipeline waiting for approval](docs/review.png)

Run the command, then open **F12** and enter `ai:history`. The history shows which host ran each accepted command and its exit status.

![The terminal shows request counts grouped by status and three successful commands in the history panel](docs/history.png)

Both screenshots show the running extension with a custom terminal palette, synthetic data and a simulated model response. The commands ran in zsh.

## Install

You need an X server, rxvt-unicode built with Perl support, Bash for installation, and zsh for shell integration. The Perl interpreter used by urxvt needs `JSON::PP`, `LWP::UserAgent`, `HTTP::Request` and `LWP::Protocol::https`. On macOS, start XQuartz first.

```sh
git clone https://github.com/secsus/urxvt-ai.git
cd urxvt-ai
./install.sh
./start.sh
```

The installer copies the extension into `~/.urxvt/ext/`, adds it to the urxvt extension list in `~/.Xresources` or an existing `~/.Xdefaults`, and creates the files under `~/.config/urxvt-ai/`. It preserves an existing configuration and system prompt. The launcher loads zsh integration in the new window and leaves your shell startup files alone.

**Try it without an API key.** Press **F12** (or **fn + F12**), type `ai:system-info`, and press **Enter**. Check the host, shell and working directory. Use **Esc** to close the panel. **F12 → Tab** opens settings. The settings menu and some messages are in Russian. The commands below work directly in the F12 prompt.

## Choose a model

For a cloud model, supply the corresponding environment variable to the process that starts urxvt. For a local model, start your server and use its exact model ID in place of `local-model`. Open **F12** and enter `ai:models` or use one of these commands.

| Profile | F12 command | Key or default endpoint |
| --- | --- | --- |
| Anthropic Messages | `ai:model default claude-sonnet-4-6` | `ANTHROPIC_API_KEY` |
| OpenAI Responses | `ai:model openai gpt-5-mini` | `OPENAI_API_KEY` |
| vLLM | `ai:model vllm local-model` | `http://127.0.0.1:8000/v1` |
| LM Studio | `ai:model lmstudio local-model` | `http://127.0.0.1:1234/v1` |
| Ollama | `ai:model ollama qwen3:8b` | `http://127.0.0.1:11434/v1` |

Use `ai:config` to edit your private `~/.config/urxvt-ai/config.json`. The [example configuration](config.example.json) shows how to list several models in one profile. To add an OpenAI-compatible service, put an entry like this inside `profiles`, then select it with `ai:model lab`.

```json
{
  "lab": {
    "provider": "compatible",
    "protocol": "chat",
    "base_url": "https://llm.example.org/v1",
    "api_key_env": "LAB_LLM_KEY",
    "model": "org/model-a",
    "models": ["org/model-a", "org/model-b"]
  }
}
```

Use `chat` for Chat Completions or `responses` for the Responses API. Omit `api_key_env` for a compatible server that needs no key. The extension appends the protocol path to `base_url`. Custom endpoints receive a key only when you configure one explicitly.

| F12 command | Effect in this window |
| --- | --- |
| `ai:effort high` | Request a reasoning effort level |
| `ai:temp 0.3` | Set the temperature |
| `ai:tokens 4096` | Set the response token limit |
| `ai:budget 2048` | Set an Anthropic thinking budget below the token limit |
| `ai:retry` | Ask for a correction after a failed command |
| `ai:clear` | Clear in-memory command history and keep existing recordings |

Model support varies. Use `auto` in place of a value to drop an optional parameter or restore the profile's token limit. For a manual thinking budget, set `ai:temp auto` first. Switching profiles starts a fresh chat context.

## Command approval and SSH

Each window starts in **confirm** mode. At an empty integrated zsh prompt, accepting a proposal runs it. If the panel says **insert without Enter**, accepting it only types the text into the active program. Use `behavior.auto_execute: false` for insert-only behavior in confirm mode.

> **Full access runs commands with your current account's privileges, including commands that may delete files.** To enable it, enter `ai:access full` and confirm the warning. Return to manual approval with `ai:access confirm`. A new session, profile or shell context resets full access.

The prompt displays `[local]` or `[SSH]`. For remote command attribution, copy only [shell.zsh](shell.zsh) to the remote host and source it in the interactive remote zsh. Until the remote hook reports its context, the extension can only identify a potential SSH connection. Shell markers are advisory. Programs can print them, so use manual review on untrusted hosts.

## Record a session

Recording is **off by default**. Start an isolated terminal transcript without a model or an API key.

```sh
./start.sh --session demo --log terminal
```

Choose `terminal` for commands and visible text, `ai` for model exchanges, `all` for both, or `off` to disable recording. A session name alone enables both streams. A log mode alone generates a timestamped name.

| F12 command | Effect |
| --- | --- |
| `ai:session demo all` | Start a new named session with both streams |
| `ai:chat build on` | Start a fresh chat and record model requests and replies |
| `ai:chat private off` | Start a fresh chat without recording model exchanges. Terminal recording stays as configured |
| `ai:log terminal off` | Stop recording terminal text and commands only |
| `ai:log` | Show current recording mode and location |
| `ai:log off` | Close both streams |

Read a session from a normal shell in the checkout. A name opens the latest matching session. Use the ID from the listing to open an earlier one.

```sh
./sessions
./sessions demo
./sessions --commands demo
./sessions --ai demo
```

Each recording has a private directory under `~/.local/state/urxvt-ai/sessions/YYYY-MM-DD/`. The `session.json` file holds the name, time zone and recording settings. The `events.jsonl` timeline links prompts, decisions, commands, host changes and exit statuses to individual chats. Terminal output is a text transcript. Cursor movements and full-screen layouts are not reproduced.

## Privacy

- A model request includes your task, the [system prompt](prompts/system.txt), shell metadata such as the host, user and working directory, and up to 20 accepted AI commands with known results. Sending command output requires `behavior.share_output`, which defaults to false.
- The zsh hook sends submitted command lines to the local extension even when recording is off. Set `URXVT_AI_COMMANDS=0` in zsh to suppress those lines. Prompt metadata and visible terminal output are separate.
- Logs are local and unencrypted. The extension skips hidden keystrokes and masks recognized credentials. Visible text and API payloads can still contain secrets. Turn off both streams before sensitive work and review recordings before sharing them.

## Test

```sh
prove t/*.t
python3 t/x11-smoke.py
```

The Perl suite uses temporary home directories and test credentials. The HTTP integration tests use `HTTP::Daemon` on loopback. The graphical tests require Python 3, Xvfb, xauth, xrdb, xdpyinfo, xwininfo, xwd, XTest and the X11 fixed font. They exercise a real urxvt window and a simulated model without a paid API call.

Additional guides in Russian cover [model profiles](docs/models.md), [session logs](docs/logging.md) and [zsh integration](docs/shell.md).
