//! `<program> version [--json]`, shared by all three binaries.

use crate::build::{COMMIT, MAILBOX_PROTOCOL, MODEL_RELAY_PROTOCOL, PROFILE};

/// The text form: one line.
pub fn text(program: &str) -> String {
    format!("{program} {COMMIT} mailbox-protocol {MAILBOX_PROTOCOL} profile {PROFILE}")
}

/// The JSON form: one object. Every value is a fixed identifier, so it is
/// written by hand rather than pulling in a serializer.
pub fn json(program: &str) -> String {
    format!(
        "{{\"program\":\"{program}\",\"commit\":\"{COMMIT}\",\"mailbox_protocol\":{MAILBOX_PROTOCOL},\"model_relay\":{MODEL_RELAY_PROTOCOL},\"profile\":\"{PROFILE}\"}}"
    )
}

/// Runs `version [--json]` for `program`; anything else is a usage error.
/// Returns the process exit code.
pub fn main(program: &str, args: &[String]) -> i32 {
    match args
        .iter()
        .map(String::as_str)
        .collect::<Vec<_>>()
        .as_slice()
    {
        ["version"] | ["--version"] => {
            println!("{}", text(program));
            0
        }
        ["version", "--json"] => {
            println!("{}", json(program));
            0
        }
        _ => {
            eprintln!("{program}: usage: {program} version [--json]");
            2
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn argv(a: &[&str]) -> Vec<String> {
        a.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn text_names_commit_protocol_and_profile() {
        let t = text("cel");
        assert!(t.starts_with("cel "));
        assert!(t.contains(COMMIT));
        assert!(t.contains(&format!("mailbox-protocol {MAILBOX_PROTOCOL} ")));
        assert!(t.ends_with(PROFILE));
    }

    #[test]
    fn json_is_one_object_with_every_field() {
        let j = json("cel-agent");
        assert_eq!(
            j,
            format!(
                "{{\"program\":\"cel-agent\",\"commit\":\"{COMMIT}\",\"mailbox_protocol\":{MAILBOX_PROTOCOL},\"model_relay\":{MODEL_RELAY_PROTOCOL},\"profile\":\"{PROFILE}\"}}"
            )
        );
    }

    #[test]
    fn commit_is_never_empty() {
        assert!(!COMMIT.is_empty());
    }

    #[test]
    fn only_version_is_accepted() {
        assert_eq!(main("cel", &argv(&["version"])), 0);
        assert_eq!(main("cel", &argv(&["version", "--json"])), 0);
        assert_eq!(main("cel", &argv(&[])), 2);
        assert_eq!(main("cel", &argv(&["inbox", "read"])), 2);
        assert_eq!(main("cel", &argv(&["version", "--yaml"])), 2);
    }
}
