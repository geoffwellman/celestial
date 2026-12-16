### Changed

- The Daytona key you already have now serves Daytona v2 too. With only `DAYTONA_API_KEY` in the lifecycle unit's key file, every new sandbox - agent, job, offload and pipeline step - is made on v2 with it. `DAYTONA_V2_API_KEY`, when set, is still v2's own key, and sandboxes made on v0 keep reaching v0 with `DAYTONA_API_KEY`.
- `CEL_SANDBOX_DAYTONA_API=v0` pins new sandboxes to Daytona v0, the way back to it. `v2`, or unset, is the default rule; any other word is refused by name, before anything is made.
- `cel doctor` says which key serves which Daytona API and where new sandboxes are made, and says so when a pin sends them to v0. Its warning for a live v2 sandbox now means there is no Daytona key at all.
- `cel sandbox image status` names the variable that holds each API's key.
