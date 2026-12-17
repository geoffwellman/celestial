### Fixed
- An agent can no longer source `lib/qa-record.sh` or call its `_qa_*` and `qa_record_*` functions to write the QA status the risk check trusts. The guard refuses it the way it refuses `lib/forge.sh`, in every spelling. `cel qa record` still works.
