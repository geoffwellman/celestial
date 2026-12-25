//! A program chooses how its mail is kept once: a second choice fails. (Its
//! own test binary: the choice is per process.)

use cel_format::mailboxes::{keep, Files};

#[test]
#[should_panic(expected = "kept twice")]
fn a_second_choice_fails_loudly() {
    keep(Files::open);
    keep(Files::open);
}
