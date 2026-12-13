### Added
- A risk check card opens with its PR's link at the head the check judged: the first line of what happened, and the card's PR link, point at that head (a GitHub pull request's files at that head).
- A card for a PR that changes UI shows the PR's own screenshots and video, inline on the decision card and as links in the text card. They are the images, video and attachments the PR's description links. A UI PR with none says so in one plain line; a PR that changes no UI has no such line.
- A risk check card says in a few plain sentences what its PR changed, and names each data, settings, money and deploy path it touches. A path a sensitive signal tripped on is always named, even when the explanation leaves it out. The explanation is written once per call and head, from the diff at the head the check judged, and kept in the record.
- `checkpoint.explain_model` in the box config picks the chat model that writes explanations. Its default is `deepseek/deepseek-v4.1-flash`, reached through the classifier's provider and key.

### Changed
- A risk check card is filed only with its link, its explanation and, for a UI PR, the answer on its screenshots and video. A call missing one of them is recorded and waits, and the next run asks again. If the explanation model cannot be reached, or the box has no key, nothing is filed and the labelling step says so once.
- Open risk check cards are filled in on a later run, in place: the same question, with the same id, and an answer you already gave is never touched.

### Fixed
- A secret in a PR's diff never reaches the explanation model, nor a risk check card: the secret rules redact it from the prompt, the contents of secret-named files are not sent, and an explanation that echoes one is redacted.
- The paths a sensitive signal tripped on are named on the card for every family of signal, data and messages and contracts included, even when the model names none.
- The classifier's key no longer appears in a process's command line: it is passed to curl from a private header file.
- A labelling step that runs out of time no longer stops risk check explanations: they have their own time, a call is not started with too little of it, and a call that cannot be explained backs off instead of holding the other calls.
- Screenshots and video in a risk check card load only from GitHub's attachments and image hosts, or the forge the PR lives on; any other address is a plain link.
