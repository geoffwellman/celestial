### Fixed

- A server an agent starts through omp's shared helper is no longer counted as another agent's. `cel doctor` names the agent that started it when that can be told, and "omp's shared services" otherwise.
- When the kernel ends a server for memory in a scope omp's shared helper uses, the record of an agent's death says it may have been another agent's server.
- `cel serve list` shows the servers omp's helper runs, each with the agent that started it, and no longer stops at a server with no recorded start time.
