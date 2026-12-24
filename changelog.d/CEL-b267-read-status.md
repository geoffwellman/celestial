### Changed
- A usage read that fails says what happened (rate limited, an HTTP status, no answer), and a working account keeps its state and last reading until its reads have failed for 30 minutes (`CEL_SUB_FAILING_AFTER_MIN`). An account whose rate limit says when to ask again is not asked before then (b267).
