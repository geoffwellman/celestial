### Added
- A talk on the dashboard goes on while you move between screens (b70). The voice keeps talking and listening, with one transcript, across every screen, back and forward, and a change of workspace in the header. While a talk is open, every screen shows a bar under the header: who the talk is with, "Microphone on", its state in words, a link to the Talk screen and **End talk**.
- A dropped connection no longer ends a talk at once. The bar says "The connection to the voice dropped; reconnecting." and the page picks the talk up again (`POST /api/talk/resume`): the same talk id, transcript and agent, nothing more counted against the monthly cap, and no extra minutes. The server allows three pick-ups in one talk, only while its minutes are not up, and builds each from its own record of the talk. A talk that cannot be picked up is handed to its agent once, with one line saying so.
- Closing the tab, reloading or leaving the dashboard app sends the talk's end, with what was heard, as the page goes, so the agent gets the talk at once instead of after the sweep. The sweep still covers a crash or a lost network.

### Changed
- A talk that ends without End being pressed (its minutes ran out, or its connection could not be restored) says so in the bar on whatever screen you are on, until you dismiss it or open the Talk screen.
- A microphone that will not open is said in one plain line with what to do: blocked by the browser, not found, or in use elsewhere. No talk is asked for and nothing is counted.

### Fixed
- Leaving the Talk screen, or pressing back, ended the talk mid-sentence.
- A microphone that opened but could not be set up stayed on; it is now switched off, as it is after every end and every failed start.
