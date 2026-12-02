//! The status lines lib/common.sh prints (`c_ok`, `c_warn`, `c_err`, `c_hd`),
//! byte for byte, so a ported command's output reads as the bash one's did.

pub fn ok(s: &str) -> String {
    format!("  \x1b[32m\u{2713}\x1b[0m {s}\n")
}

pub fn warn(s: &str) -> String {
    format!("  \x1b[33m!\x1b[0m {s}\n")
}

pub fn err(s: &str) -> String {
    format!("  \x1b[31m\u{2717}\x1b[0m {s}\n")
}

pub fn hd(s: &str) -> String {
    format!("\n\x1b[1m{s}\x1b[0m\n")
}

#[cfg(test)]
mod tests {
    #[test]
    fn match_common_sh() {
        assert_eq!(super::ok("a"), "  \x1b[32m✓\x1b[0m a\n");
        assert_eq!(super::warn("a"), "  \x1b[33m!\x1b[0m a\n");
        assert_eq!(super::err("a"), "  \x1b[31m✗\x1b[0m a\n");
        assert_eq!(super::hd("a"), "\n\x1b[1ma\x1b[0m\n");
    }
}
