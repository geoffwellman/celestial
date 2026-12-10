### Changed
- Another app's `CancelTask` on a task that is a run now asks you instead of being refused (b80). The steward files one card - "The ff app asks to stop widget run ...", **end it** or **keep it running** - and a repeated cancel files no second one. Only your own answer counts: no agent can answer it, and one relayed through core files the card again. The app's GetTask and stream say what you chose: `CANCELED` once the run is ended, or that you kept it running.

### Fixed
- **End it** on the card about a run made for a task the app had canceled now really ends the run; before, nothing acted on that answer (b80). Ending a run, from either card, ends it wherever it is - a running step is stopped first, as one past its timeout is - and its record says you ended it, on which card and why you were asked (`stopped`, docs/pipelines.md "Ending a run").
