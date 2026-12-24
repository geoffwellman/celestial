### Added
- A QA recording can film screens behind a sign-in. A `signin:` in a repo's `preview:` block names the steps, and cel makes a test login for that one recording: no other device can use it, and it is in no log, picture or pull request (b252).
- `cel doctor` names a key in a `preview:` block that cel does not read, with the keys it may be (b252).
