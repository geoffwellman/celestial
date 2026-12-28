### Added
- `cel gateway pools --apply` lists where each running Claude Code's requests go, from its process and the settings files it reads, in the order Claude Code reads them. A settings file that turns on a provider switch (`CLAUDE_CODE_USE_BEDROCK`, `_VERTEX`, `_FOUNDRY`, `_MANTLE`, `_ANTHROPIC_AWS`, `_ANTHROPIC_GOOGLE_CLOUD`) is named as sending its requests elsewhere.
- Before the apply, the list names the owner's Claude Code settings file and his running Claude Code sessions that the apply would refuse, with the exact lines before and after, token and key shown as dots. The Accounts screen's Apply shows the same, and says why an apply is refused before it is pressed. A settings file that does not send to the gateway gets no lines and is left alone.
- A Claude Code agent on a profile with no `via: gateway` is named by the apply with its workspace, its profile and the file that holds the fix; the words are the same as the launch's refusal.

### Fixed
- `cel quota` and `cel gateway pools --check` no longer say a Claude Code is on the box's own login when a settings file sends it to the gateway, or when its route cannot be read. "Own login" is said only of one that uses it.
- The apply refuses a work agent in Claude Code that the box's own login would pay for, and names it.
