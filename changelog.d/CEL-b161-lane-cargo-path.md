### Fixed
- An agent sandbox now finds `cargo` and `rustc` with no export. Its launch put only the system folders on `PATH`; it now adds the cargo folder and the agent's own script folder, and sets `RUSTUP_HOME` and `CARGO_HOME`. `docs/sandboxes.md` says what size a Rust lane needs.
