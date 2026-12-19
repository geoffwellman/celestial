### Fixed
- The model door's dropped-client test no longer fails with a 504 under load (b193): it sends its ninth request only once the door has taken the half-sent client's slot, read from the door's own slot count, instead of assuming those bytes had been admitted. The test now also keeps the write stall out of its slot check, so no pinned request is cut while it runs.
