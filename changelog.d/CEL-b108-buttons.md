### Changed

- Backlog: Sign off, Move up, Move down, Alt with the arrows and Drop it say what they are doing at once ("Signing off b3."), hold their controls until cel answers, and send one change at a time. cel's refusal comes in its own words and the row is as it was; when cel gives no answer, the page says it does not know whether the change was made and reads the backlog again. (b108)
- Inbox: an answer says "Sending: <title>." until cel has answered, then "Answered: <title>". A refused answer comes back to its card with cel's reason; when cel gives no answer, the card comes back and the page says it does not know. (b108)
- Land all: the confirm says "Landing N PRs." at once and is held until cel answers; a refusal keeps the confirm for another try. (b108)
- Pull request page: Request changes, Ask a question and Ask for visuals say what they are sending at once, and say what cel answered. (b108)
- Agents: Attach, Restart, Stop and Send say what they are doing at once. An act whose answer never comes no longer leaves the agent's buttons stuck. (b108)
- Give work: a request says "Sending to core." or "Starting <product>'s run." until cel answers. (b108)
- Away mode: the rail's toggle says it is turning away mode on or off until cel answers. (b108)
- Refusals and unknown outcomes are told apart everywhere a dashboard button sends a change. A refusal (cel's own words, or a command that never ran) shows those words and changes nothing on the page. An unknown outcome (cel was started and timed out or was killed) says "Not sure it was done" and reads the state again; it is never shown as "not sent". Before, a cel error that came as a 502 or 503 was shown as no answer, and a stopped land was shown as refused. (b108)
- Give work, pipeline run start: when cel gives no answer, the page says it is not sure the run started and names the Runs screen to look at before sending the ask again, instead of "Not started". (b108)
- Land all: a PR whose land was stopped is shown as not sure it landed, with what to look at, instead of as refused. (b108)
- Decisions: a bulk answer says each card's own result. A card the server gave no result for is named as not known in the line, so no card vanishes from it. (b108)
