### Fixed
- `cel update` and `cel setup` no longer build the local sandbox image (`cel-sandbox-base:local`, about 3 GB) into a nearly full disk. Below a free-space floor (`CEL_BOX_IMAGE_MIN_FREE_GB`, 10 GB when unset; 0 turns it off) the build is skipped with one warning, the rest of the update goes on, a later update builds it, and `cel doctor` says what it needs.
