### Fixed
- The API key file the risk check and inbox triage write for a model call is never left behind when the call is killed: its cleanup is set before the file exists. A kill in that moment used to leave the key in the temporary folder.
