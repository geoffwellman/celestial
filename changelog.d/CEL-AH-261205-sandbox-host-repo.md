### Added
- A sandbox made before `--host-repo` existed can be saved home: its save finds the host checkout from its agent's Rex receipt (the receipt's `repo`, the checkout its lane stands in, or the workspace's checkout of its product), takes it only when that checkout holds what `/cel/work` came from (a commit its `origin` had, or the same `origin` URL), and records where it came from (`life.host_repo_from`).
- `cel sandbox set <id> --host-repo PATH`: the owner, from his own terminal, sets the host checkout (a git checkout) an agent sandbox's work is saved into; agents are refused, by the command and by the guard.
- `cel sandbox save <id> --repo PATH`, which records that checkout as the sandbox's host checkout, is the owner's too: refused from an agent, by the command and by the guard. A plain `cel sandbox save <id>` stays open.
- The daily line to root lists each agent sandbox whose work is not all saved: its id, agent, why, and the command that fixes it.

### Fixed
- The Daytona create/exec test counted the box's own probes of the fake server's port (`GET /`, keyless) as cel requests without the key; the fake's keyless audit entries now carry `actorApiKeyPrefix`, `actorApiKeySuffix` and `actorPartner` as null, as daytona.io answers.
