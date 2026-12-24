### Fixed
- A steward tick no longer reloads systemd's user manager. Every tick ran `systemctl --user enable` for the dashboard's unit, which reloads the manager even when nothing changes, and each reload started the other timers' countdown again: gc ran a second time within 30 seconds up to four times an hour, and the risk checkpoint's hourly labels ran every 10 to 15 minutes.
