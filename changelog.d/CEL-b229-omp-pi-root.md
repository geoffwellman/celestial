### Fixed
- Starting omp from a pi agent's shell no longer renames pi's session folders: cel stops putting pi's default root in the environment of the agents it launches, and `cel doctor` names any running agent that still carries it (b229).
