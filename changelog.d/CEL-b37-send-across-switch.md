### Fixed

- A message sent, read, resolved or filed in the moment a workspace moves to its mail store is no longer refused with "Permission denied": the command waits for the switch and writes where the mail is then. A mailbox that this user may not write is still refused.
