### Fixed

- A server an agent starts through omp's shared helper is no longer counted as another agent's. `cel doctor` names the agent that started it when that can be told, and "omp's shared services" otherwise.
- An agent is no longer recorded as killed for memory when the kernel killed another agent's server in its old scope.
- `cel serve list` shows the servers omp's helper runs, each with the agent that started it, and no longer stops at a server with no recorded start time.
