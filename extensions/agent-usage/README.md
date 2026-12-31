# Agent Usage

Quotas for your AI coding agents in the Prism launcher and in widgets:
Codex, Claude, Grok, Amp, Antigravity, Devin, and Z.ai.

- **Agent Usage** lists each agent with its primary quota as a ring and the
  time until it resets. The detail shows every window, per-model limits, and
  credits. Return refreshes; ⌘⇧C copies a plain-text summary.
- **The AI Usage widget** shows your agents as rings, numbers, or bars, in the
  order you set. It shows as many as fit its width and pages through the rest.
- **Settings**: choose and order the agents (those already signed in on this
  Mac are on by default and marked Configured), switch between remaining and
  used quota, and optionally paste a Z.ai API key.

Agent Usage reads the logins each agent's own CLI or app already saved; it
never signs in for you. Usage is fetched when you open the list or a widget
appears, at most once a minute per agent, and the last results are kept in
Prism's data folder for this extension so they show at once next time.

| Agent | Reads | Sends to |
| --- | --- | --- |
| Codex | `~/.codex/auth.json`, `~/.config/codex/auth.json`, or `CODEX_HOME` | chatgpt.com |
| Claude | Claude Code's login in the Keychain, or `~/.claude/.credentials.json` | api.anthropic.com |
| Grok | `~/.grok/auth.json` | cli-chat-proxy.grok.com, auth.x.ai |
| Amp | `~/.local/share/amp/secrets.json` | ampcode.com |
| Antigravity | the running language server (`ps`, `lsof`), or `agy usage` | localhost (or through `agy`) |
| Devin | `~/.local/share/devin/credentials.toml`, or the Devin app's saved login | server.codeium.com |
| Z.ai | the key from settings, `ZAI_API_KEY`, `~/.config/zai/key.json`, or a Claude Code token pointed at z.ai | api.z.ai |

Capabilities: `network`, `readHomeFiles`, `keychainRead` (Claude Code's login),
`spawnProcesses` (`ps`, `lsof`, and `agy usage` for Antigravity, plus
`security` for Claude Code's login). The first Keychain read asks for permission.

## Development

```sh
swift test                      # 240 tests, stub providers, no network
bash ../../tools/check.sh .     # build, test, lint, smoke
```

`smoke` loads the list and widgets once, which reads your real logins and
fetches usage like the app would.
