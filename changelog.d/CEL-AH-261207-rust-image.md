### Changed
- The sandbox image (local-docker, and the Daytona agent snapshot) can now build and test Celestial: it has Rust at exactly the version `rust/rust-toolchain.toml` names (minimal profile, clippy, rustfmt and the musl target), yq and `ss`. A test holds the image's Rust pins to the toolchain file. The image is rebuilt by the next `cel update`; the next `cel sandbox image push --provider daytona` makes a new snapshot. See docs/sandboxes.md.
- `cel box offload` sandboxes on Daytona now boot the agent snapshot (as agent sandboxes do) rather than Daytona's default image, so `cargo` builds and full test runs offloaded from a Celestial checkout find their tools. With no snapshot pushed, the command runs here, saying so.

### Added
- `cel sandbox image push --provider daytona --candidate` builds a snapshot without making it the one sandboxes boot: try an unmerged image through `--image`, and a later plain push promotes it without building again.
