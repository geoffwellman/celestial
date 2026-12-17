### Added
- Talk can use Qwen realtime (Alibaba Cloud Model Studio, Singapore or Beijing) as a third voice. Set `talk.qwen.workspace_id` and `talk.qwen.usd_per_minute` in the box config and `DASHSCOPE_API_KEY` in a workspace's `env.local`. Alibaba's realtime connection cannot be opened from a browser without the key, so the dashboard relays it: the page opens a socket to the dashboard with a single-use ticket and the key stays on the server. Alibaba publishes its prices only in its console, so no rate is assumed: without `talk.qwen.usd_per_minute` Qwen cannot start a talk, and with it the minutes count toward the same monthly cap.
- Settings for one voice can now sit under `talk.<voice>:` in the box config.

### Fixed
- Talk with Qwen realtime: an error from Alibaba after the session is set up (such as a reply asked for while one is still going) no longer ends the talk; only a setup failure, a refused key or a spent balance does. A busy reply is asked again once, not before a response's tool calls are answered, and calls from a response the owner talked over are not answered.
