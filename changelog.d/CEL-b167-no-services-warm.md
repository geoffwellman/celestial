### Changed
- The dashboard's five-minute warm-up no longer runs `cel services` for every workspace: its answer was kept only 8 s, so it served nothing, and it cost a minute of high CPU every five. The Services screen reads and stays warm as before while it is open.
