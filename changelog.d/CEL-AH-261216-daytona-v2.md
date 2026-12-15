### Changed

- b144: the `daytona` sandbox provider speaks Daytona v2 (api.daytona.com) once `DAYTONA_V2_API_KEY` is in the lifecycle unit's key file; until then it speaks v0 (daytona.io) as before. Each sandbox's receipt records the API that made it (`api: v0|v2`), and every later call goes there, so a v0 sandbox alive at the switch keeps working until it ends. The reaper lists each API apart.
- b144: on v2 a sandbox's size is set when it is made: small (2 cores, 2 GiB guaranteed, 8 GiB at most, 20 GiB disk) unless asked otherwise, by `cel sandbox create --size`, `cel agent start --sandbox-size`, a pipeline step's `runs_on.size`, or the box default `CEL_SANDBOX_DAYTONA_SIZE` (`medium,disk=60` style); the size is recorded on the receipt. A size Daytona v2 would refuse is refused before anything is made.
- b144: the agent image is built on v2 from the same Dockerfile (`cel sandbox image push|refresh|status --provider daytona`), with its own default and refresh record per API.
- b144: `cel doctor` says which Daytona API each key reaches, where a new sandbox is made, and warns of live sandboxes whose API has no key.
