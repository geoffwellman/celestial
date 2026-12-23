### Added
- A talk's request can be cancelled, or replaced by a new version, by voice. A cancelled or replaced request is never sent, not during the talk and not when it ends; the Talk screen shows it as cancelled or replaced. A request already sent during the talk cannot be unsent: the agent gets one follow-up saying it was cancelled or replaced, and the voice says only what the tool's answer says happened.
- An agent's answer shows on the Talk screen as formatted text: bold, lists, code, fenced code blocks (which scroll sideways in their own box) and http(s) links. No HTML in an answer is rendered.

### Fixed
- A request the owner cancelled during a talk was still sent to the agent when the talk ended: no tool could cancel it, so it stayed in the end-of-talk message.
- In-flight answers called every PR that was not open "not open (merged or closed)", with its checks unknown, so a merged PR read as waiting to land. The forge now gives each PR its state: open (with its review and CI), merged (with the day), closed without merging, or unknown when the forge does not answer. The same answer holds for GitHub and Forgejo.
