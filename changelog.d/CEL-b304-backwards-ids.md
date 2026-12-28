### Fixed
- The list before `cel gateway pools --apply`, `cel quota` and the pools' check read a model that the gateway wrote backwards for Claude Code (`claude-fable-5-dd-` and the id reversed, as `/model` saves it) as the id it means. Before, an owner's file that held one was given lines that left it as it was, and the gateway would have refused it after the apply.
- A Claude Code on a model that is not Claude's is no longer listed as cut off by the apply: its accounts are in no pool, and the gateway serves the plain id as before. In the owner's lines such a model loses an `omp/` that no account carries afterwards.
- The list says of a settings file with no address that the shell or the own login decides where it goes, not that it sends to the own login.
