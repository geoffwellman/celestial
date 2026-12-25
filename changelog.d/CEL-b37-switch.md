### Added
- `cel store switch <ws>` puts one workspace's mail in the store's charge: it imports the workspace, checks the copy record by record, seals its files read-only and only then sets the store in charge. Each step is committed before the next, so an interrupted switch leaves either the files or the store in charge, whole. `cel store back <ws>` gives the mail back to the files byte for byte, with their modes; `cel store reconcile <ws>` takes what a late writer put in the sealed files, once. Nothing is switched by this release: the box's workspaces stay on their files until the switch is run.
- A workspace whose store is damaged, empty beside sealed files, or missing its import record is refused by name; its sealed files' old mail is never shown in its place.

### Changed
- The mailbox protocol is 2. An older runtime refuses a switched workspace rather than reading it without noticing; `cel store switch|back|reconcile` are core's and the owner's, and an agent is refused them.

### Fixed
- A switch or a bring-back could not lock a mailbox it had sealed (a sealed file cannot be opened for append), so a second switch and a bring-back both failed on it.
- A bring-back stopped midway could double the mail it had written, or refuse every later bring-back. Each bring-back now records its files before it changes them, and the next run finishes it, taking a late line once.
- A switch that waited for the locks acted on an answer from before them; it asks again under the locks.
- A switch whose commit reported an error after it had taken effect unsealed files the store was in charge of; the store's answer now decides.
- A watch of a workspace that could not be read stayed silent after it was repaired; it now says why it waits and follows from the end of the mail once the workspace can be read.
- A sealed mailbox's mode was recorded as 0644 when a switch was run again, and cursor files came back 0644 after a bring-back.
