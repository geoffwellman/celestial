### Fixed
- Before gateway pools are applied, a reviewer's `sonnet` is the newest bare Sonnet the gateway serves: a newer one listed only under `omp/` or a pool name is no longer picked. Once applied, only a configured pool's name is dropped from an id. A reviewer `--model` naming a pool is refused, with the reason, until the pools are applied (#558 review).
