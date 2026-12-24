### Changed
- The Backlog search runs as you type. The items the page already shows match at once, and the archive's matches are added when the server answers; until then one line says the archive is still being searched. A search with no match says so only once every part has answered. Rows already on screen keep their place as the archive's answer arrives.
- The archive search no longer runs `cel backlog search` per product and workspace. It matches the backlog the dashboard already holds, with the same rule and order as before (words, id, title, why, criteria, evidence, verdict note), so a search answers in milliseconds instead of 1.4 to 2.7 seconds.
- The Hosts & spend page shows its sandboxes and its week as two parts. The sandboxes and the box no longer wait for the week's runs, and a part still being read says so.

### Fixed
- A search that failed or could not reach the archive now says so and keeps the matches the page already has, instead of showing nothing.
- After a dashboard restart, the Hosts sandboxes and week show their last saved reading with its age, rather than waiting for the whole page.
- The page's own copy of an item wins over the archive's copy in a search: a status, verdict or title change in the page's feed shows at once, and an item the feed starts or stops matching follows it.
- A repeated search no longer reads an earlier answer for the same words as its own; a slower answer to an older query never replaces a newer one.
