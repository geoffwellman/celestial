### Added
- The Bots page lists the seven shipped bot templates beside the declared bots, each one not yet added: off, with what it does, what it may do and its caps per run and per day, and no spend and no run. The owner's **Add from template** on a row runs `cel bot add <id>` (the id is checked against the shipped list, and a dashboard an agent started refuses it); the row then becomes the declared bot, off, and its switch turns it on through `cel bot enable`. A template a bot already declares shows once, as that bot.

### Fixed
- `cel bot add <name>` takes a bare name as the shipped template even where a folder of that name is in the working directory (a repository's `docs` folder made `cel bot add docs` read the folder and fail). A path still names a file.
- The Bots page no longer says "No bot is declared on this box." while templates ship; a failed read of the templates is said on the page, never shown as none.
