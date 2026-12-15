### Added
- A pipeline step that runs on Daytona now records the image its sandbox was made from, as a step in host Docker does: the agent snapshot's name and digest, the cel commit its recipe is read at and the hash of its setup files. A Daytona sandbox made from a different snapshot than the one recorded is refused, and the step says which two (b115).
