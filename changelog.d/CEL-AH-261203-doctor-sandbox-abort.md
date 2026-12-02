### Fixed
- `cel doctor` no longer stops after the Sandboxes section (exit 2) on a box with no sandbox spend yet; every later check runs again, so `cel update` stops reporting doctor as red.
- A first install no longer prints a "No such file or directory" line while setting up the sandbox units.
