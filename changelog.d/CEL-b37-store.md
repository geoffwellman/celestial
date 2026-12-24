### Added
- `cel store import|verify|export`: the inbox's mailboxes, archives and cursors in one SQLite file, `cel.db` beside them. Import reads a folder of files and refuses a mailbox with a corrupt line, naming the line; verify compares the two record by record and then by what the readers see; export writes the store back as files, byte for byte. Nothing uses the store yet: every command still reads the files.
- `cel inbox export`, `cel inbox cursors` and `cel inbox workspaces` read the mailboxes through the same interface the store implements.
