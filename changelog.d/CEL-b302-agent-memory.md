### Fixed
- A Rex launch that cannot read the box's memory limits (`agent_memory` in config.yaml) now stops and says so, as it does for its other settings. Before, the agent started on the default limits without a word, and the limit all running agents share was set back to its default too.
