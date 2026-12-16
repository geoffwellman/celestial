### Fixed
- The sandbox image's agent CLIs are the versions `agents.yaml` pins again: `pi` 1.9.1 (it was 1.4.0) and `claude` 2.1.345 (it was 2.1.334). A test now holds the Dockerfile's pins to `agents.yaml`, as it already did its Rust to the toolchain file. Sandboxes made before the new image is pushed keep the old one.
