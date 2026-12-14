### Changed
- A risk check card's explanation is whole sentences about the change, up to 900 characters. It used to be cut at 600 characters, mid-sentence.
- The explanation is written about the change: it begins "This PR" or "The change", never "your". A sentence that reads the diff itself (such as "The diff is whole, so...") is dropped.
- A sensitive signal with no file, such as a pay-per-use service, is named on the card with its matched text and where the diff shows it. When the diff does not show it, it is left out of "It touches", and the card does not say the change touches no path. The signal still shows under "Where each signal tripped".
- The touches list is capped: the paths a sensitive signal tripped on come first, then at most five more that the model names. Tests, fakes, fixtures and screenshots are not listed as touches, and a signal with no file is not listed beside a path of its own kind.
- An open card whose explanation an earlier release made is explained again, so it gets the new wording and the capped touches.
- A UI PR's card links the image and video files the PR adds, on the forge's own page for each file at the head the check judged, even when its description links none.

### Fixed
- A call whose explanation has used its three tries says so on its card: what it changed could not be explained from its diff. The card no longer says a later run will explain it.
