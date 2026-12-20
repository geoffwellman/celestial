### Added
- `cel sandbox correct-stop <id>` puts back as cel's own stop a stop the reaper had taken for the owner's: its provider's stop of a sandbox whose record said it was running, when the stop was cel's. The owner alone, from his own terminal; no agent, core included, can run it. It refuses a sandbox still running, a stop cel made, the owner's own stop from his shell and a lifetime stop. It prints the record before and after and the fields it changed; mail wakes the sandbox again afterwards.

### Fixed
- The sandbox reaper no longer acts on a provider listing taken before the sandbox's stop or resume was recorded. A save's own stop that landed between a pass's listing and its judgement was read as a start by someone else: the record was set running, root was told the sandbox was started by someone not the owner, and the provider's next stop of it was recorded as the owner's. Such a sandbox is now judged by the next pass, on a listing of its own.
