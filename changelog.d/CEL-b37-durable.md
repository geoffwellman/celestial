### Fixed
- A power cut or a reset during `cel store switch`, `back` or `reconcile` no longer leaves a workspace whose files are shorter than the store recorded, or zeros where the mail should be: the files reach the disk before the store commits anything about them.
- `cel store back` reads back the archive and every cursor it wrote, not the mailbox alone, before the files are in charge again.
