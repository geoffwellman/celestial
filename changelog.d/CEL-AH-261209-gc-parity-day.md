### Fixed
- The gc parity test no longer fails when its bash and Rust passes straddle midnight UTC: a PR closed long ago is dated relative to the test's clock, half a day off a day boundary, so both passes print the same "Nd ago".
