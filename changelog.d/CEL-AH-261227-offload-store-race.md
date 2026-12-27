### Fixed
- `cel box offload` runs started together no longer trip over each other in a new sandbox. They set up its git store and shipped their commit at the same moment, and one could refuse to run with "cannot mkdir repo.git: File exists".
