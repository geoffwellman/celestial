### Changed
- A steward pass starts about a quarter fewer processes. The review sweep reads each workspace file once instead of asking the shell about every repo, the mail hooks read which agent runs where without a process, and the list of providers is read once per pass. Every provider is asked as often as before, and what the steward says, mails and mends is the same.
