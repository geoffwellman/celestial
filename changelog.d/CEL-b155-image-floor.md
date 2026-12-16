### Changed
- The box's free-space floor is one setting: `CEL_BOX_FREE_FLOOR_GB` (read as `FREE_FLOOR_GB`), in whole GiB (2^30 bytes), 20 when unset, 0 turns the checks off. `cel doctor`'s disk line and both image builds read it.
- The sandbox image's separate floor (`CEL_BOX_IMAGE_MIN_FREE_GB`) and its size knob (`CEL_BOX_IMAGE_BUILD_GB`) are gone. A build's size is the size of the image it replaces; a first build takes a named default.

### Fixed
- A product image build (`cel image build`, and the steward's rebuild after a lockfile change) that would leave the disk below the floor is not started. One line says so, the current image stays in use, and a later run builds it. The steward does not record that as a failed rebuild.
- `cel doctor`'s disk line compared free space with a decimal floor while printing "floor 20G"; it now compares and prints in GiB, the unit the floor is set in.
