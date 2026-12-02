### Fixed
- `cel gc` no longer keeps every worktree because another process was exiting at the moment it checked. A process whose working directory cannot be read is checked once more 20 ms later. It is ignored only if it has exited by then; otherwise it still keeps every worktree.
