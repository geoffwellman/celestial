### Fixed
- `sudo cel watchdog install` now refuses, naming the folder, when a folder above /opt/cel-rust, /var/lib/cel, /etc/cel or /usr/local/libexec/cel (up to /) is not root's or others can write to it; /usr/local/libexec is checked before the build. A rustup proxy symlink's target must also sit in folders of root's all the way up to /opt/cel-rust. Root-owned 0755 folders, the normal state, pass.
- Folders above root's own may be group-writable only by root's group (gid 0); another writable group (Debian's 2775 root:staff /usr/local) is refused with `sudo chmod g-w <folder>` as the fix.
