### Fixed
- `cel pr land` no longer says a PR was not landed when its merge went through and only the answer was lost. After a merge request that fails or gets no answer, it reads the PR back: merged at the head it checked is reported as landed, with the usual steps after a land, and a PR still open is reported as not landed.
- When the PR cannot be read back either, `cel pr land` says it is not known whether it landed and exits 3. It never sends the merge again by itself.
- Land all and a PR's page say "not sure it landed" for such a PR. Land all starts no other PR of that repo until the PR has been read, then carries on, and the line corrects itself.
