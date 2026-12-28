### Fixed
- A `cel gateway pools --apply` that was cut off is finished by running it again: each account keeps the first prefix it had before the first apply. Before, the apply refused until an undo was run.
- `cel gateway pools --undo` puts every account back to the prefix it had before the first apply, also after a re-apply that was cut off. It used to read only the applied record and left the apply's own record behind, so doctor said "cut off" for ever.
- A second apply that fails (the door is down, the switch or an account is refused) leaves the cut one as it found it, so it can still be finished or undone. A switch that looked failed but was carried out is set back before anything is called unchanged.
- `cel gateway refresh` while an apply is cut off keeps the switch on in the config, so a restart of the gateway serves no plain claude name.
- An apply and an undo hold one lock. One that starts while another runs is refused and changes nothing. "Cut off" is one answer everywhere it is read (apply, undo, `--json`, doctor, the steward): the apply's record is there and nothing holds the lock.
- The steward mails core once about a cut apply, at its next pass: when it began, which accounts are moved and which are not, that an old omp/ name still reaches the ones not moved, and both ways out, which are the owner's to run.
- The gateway's other callers: an unnamed connection of another user, or of root, counts when it is there at either look. One of this user's counts while it is still open at the second look. A program named at either look is listed by name.
