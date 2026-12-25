//! Mail opened before its program chose how it is kept fails: a program that
//! reads or writes mail must say whether it keeps files or the store first.
//! (Its own test binary: the choice is per process.)

use cel_format::mailboxes::open;
use std::path::Path;

#[test]
#[should_panic(expected = "opened before its program chose how it is kept")]
fn opening_before_a_choice_fails_loudly() {
    let _ = open(Path::new("/nonexistent-inbox-for-test"));
}
