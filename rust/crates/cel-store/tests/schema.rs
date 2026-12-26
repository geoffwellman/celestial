//! A store that an earlier build made goes on working. A build reads one version of
//! the schema, so one that changes it must upgrade the stores in use as well: without
//! that, `cel update` would stop the mail of every workspace that is switched.
//!
//! `fixtures/store-v2.sql` is a store in charge of a workspace's mail, written out by
//! the first build that switched one. When the schema changes it stays as it is.

mod common;

use cel_store::copy::copy_all;
use cel_store::holder::{holder, Holder};
use cel_store::mixed;
use common::*;
use rusqlite::Connection;

#[test]
fn a_store_in_use_since_version_2_is_read_sent_to_and_copied() {
    let d = folder("schema-v2");
    let c = Connection::open(d.join("w.db")).unwrap();
    c.execute_batch(include_str!("fixtures/store-v2.sql"))
        .unwrap();
    drop(c);
    assert_eq!(holder(&d, WS).unwrap(), Holder::Store);
    let mb = mixed::open(&d);
    let want = ["1000", "900", "1000", "1100", "1050", "3000"];
    assert_eq!(ids(&*mb, WS), want);
    assert_eq!(mb.cursors(WS).unwrap().len(), 2);
    mb.hold(WS)
        .unwrap()
        .append(&line("4000", "status", "ana", "root", "sent by this build"))
        .unwrap();
    assert_eq!(ids(&*mb, WS).last().unwrap(), "4000");
    let copied = copy_all(&d, &[]).unwrap();
    assert!(copied.failed.is_empty(), "{:?}", copied.failed);
    std::fs::remove_dir_all(d).unwrap();
}
