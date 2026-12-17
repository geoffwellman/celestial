### Fixed
- `cel gc` now removes the checkouts of finished reviews. When a reviewer has retired and its PR has ended, gc copies the files its retirement listed (background-task records, size-capped) beside the retirement record, checks each copy, and then lets the checkout go by the usual rules. A review that is not retired, or whose PR is still open, keeps its checkout.
- Where a review's checkout is already gone, whatever state its retirement is in, gc records that the files were removed and that nothing is kept for them, and it stops holding anything back for that review.
- `cel gc --dry-run` writes nothing: it says what it would settle and leaves the folder as it found it.
- gc settles at most 50 finished reviews a call and syncs the folder once per call; the next call carries on. A dry run asks the packets once, however many checkouts it considers.
- `cel gc --dry-run` reads the retirement packets once for all its candidates, and its "would remove" count over a backlog can exceed what one real pass removes (a real pass settles 50 finished reviews).
