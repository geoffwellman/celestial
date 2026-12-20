### Fixed
- Gateway: new Codex models such as `gpt-6.3-astra` get their real context window, max output and thinking levels in Pi and omp again. omp now keys its Codex catalog `openai-codex:models-v2:<version>`, which Celestial's readers refused, so every new id was registered bare and ran at 128K with no thinking. One source, omp's model cache, now feeds Pi, omp and OpenCode alike (b204).

### Changed
- Gateway: a published Claude or Codex id with no capability data is no longer registered with defaults. `cel gateway refresh` (and `cel update`) fails naming it, existing entries are kept, `cel doctor` says the same in one line, and the steward tells you once when such an id first appears. To leave a model out on purpose, list it under `gateway.models_without_capabilities` in the box config; doctor then reports it once as your choice and names any listed id the gateway no longer publishes (b204).
