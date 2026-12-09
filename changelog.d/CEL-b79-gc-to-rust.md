### Changed
- All of `cel gc` now runs in Rust (b79): the idle reap and the process checks that decide which agent it stops, the reviewer retirement `cel pr land` and `cel agent stop reviewer` use, and the gc lines `cel doctor` prints. They make the same decisions and say the same things as before. New `cel gc retire-target`, `cel gc retire-reviewer` and `cel gc doctor-lines` are what those commands call.
- When `cel doctor` cannot read gc's lines (no runtime built for this checkout), it says so in one warning instead of printing nothing.
- When `cel pr land` cannot run its reviewer retirement at all, the merge still stands and it says why; `cel gc` retires the reviewer once it can.
