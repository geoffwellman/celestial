//! HANDOVER TYPES: what a field a step takes or returns holds. A step hands
//! the next ones a set of named fields (the typed handover); each step says
//! the type of every field it takes and returns, so a step that takes a field
//! as one thing while the step before returns it as another is refused when
//! the file is validated, not found out mid-run.
//!
//! A type is one of the named types below, a list of one (`criterion[]`), or
//! a closed set of choices (`approved|changes`).

use std::fmt;

/// The named types, each with what it holds (docs/pipelines.md lists them).
pub const NAMED: &[(&str, &str)] = &[
    ("text", "free text"),
    ("number", "a number"),
    ("usd", "an amount in US dollars"),
    ("bool", "true or false"),
    ("sha", "a commit id"),
    ("ref", "a git branch or tag name"),
    ("path", "a path in the repo"),
    ("glob", "a path pattern, such as lib/**"),
    ("url", "a URL"),
    ("pr", "a pull request, <repo>#<n>"),
    ("criterion", "an acceptance criterion: its id and text"),
    ("finding", "a review finding: its severity, text and place"),
    (
        "result",
        "one criterion's QA result: its id, pass, fail or untraceable, and its evidence",
    ),
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Ty {
    Named(String),
    Choice(Vec<String>),
    List(Box<Ty>),
}

/// A choice word, a step id or an option name: lower-case letters, digits,
/// `_` and `-`, starting with a letter or digit.
pub fn is_word(s: &str) -> bool {
    let mut c = s.chars();
    matches!(c.next(), Some('a'..='z' | '0'..='9'))
        && c.all(|c| matches!(c, 'a'..='z' | '0'..='9' | '_' | '-'))
}

impl Ty {
    pub fn parse(s: &str) -> Result<Ty, String> {
        let s = s.trim();
        if let Some(inner) = s.strip_suffix("[]") {
            let inner = inner.trim_end();
            if inner.ends_with("[]") {
                return Err(format!(
                    "\"{s}\" is a list of lists: a field holds one value or one list"
                ));
            }
            if inner.contains('|') {
                return Err(format!(
                    "\"{s}\" is a list of choices, which is not a type: return the choice as a field of its own"
                ));
            }
            return Ok(Ty::List(Box::new(Ty::parse(inner)?)));
        }
        if s.contains('|') {
            let words: Vec<String> = s.split('|').map(|w| w.trim().to_string()).collect();
            if let Some(w) = words.iter().find(|w| !is_word(w)) {
                return Err(format!(
                    "\"{s}\": the choice \"{w}\" is not a word (lower-case letters, digits, _ and -)"
                ));
            }
            if let Some(w) = words
                .iter()
                .enumerate()
                .find_map(|(i, w)| words[..i].contains(w).then_some(w))
            {
                return Err(format!("\"{s}\" names the choice \"{w}\" twice"));
            }
            return Ok(Ty::Choice(words));
        }
        if NAMED.iter().any(|(n, _)| *n == s) {
            return Ok(Ty::Named(s.to_string()));
        }
        let names: Vec<&str> = NAMED.iter().map(|(n, _)| *n).collect();
        Err(format!(
            "\"{s}\" is not a type: a type is one of {}, a list of one (text[]), or choices (approved|changes)",
            names.join(", ")
        ))
    }

    /// Can a step that takes a field as `self` take it from a step that
    /// returns it as `giver`? The same type, or - for choices - every choice
    /// the giver can return is one the taker knows.
    pub fn accepts(&self, giver: &Ty) -> bool {
        match (self, giver) {
            (Ty::Named(a), Ty::Named(b)) => a == b,
            (Ty::Choice(a), Ty::Choice(b)) => b.iter().all(|w| a.contains(w)),
            (Ty::List(a), Ty::List(b)) => a.accepts(b),
            _ => false,
        }
    }
}

impl fmt::Display for Ty {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Ty::Named(n) => f.write_str(n),
            Ty::Choice(w) => f.write_str(&w.join("|")),
            Ty::List(t) => write!(f, "{t}[]"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn named_lists_and_choices_parse_and_print_back() {
        for s in ["sha", "criterion[]", "approved|changes", "text[]"] {
            assert_eq!(Ty::parse(s).unwrap().to_string(), s);
        }
        assert_eq!(
            Ty::parse(" none | scope ").unwrap().to_string(),
            "none|scope"
        );
    }

    #[test]
    fn what_is_not_a_type_says_why() {
        assert!(Ty::parse("string").unwrap_err().contains("is not a type"));
        assert!(Ty::parse("text[][]").unwrap_err().contains("list of lists"));
        assert!(Ty::parse("a|b[]").unwrap_err().contains("list of choices"));
        assert!(Ty::parse("a|a").unwrap_err().contains("twice"));
        assert!(Ty::parse("a|B").unwrap_err().contains("not a word"));
        assert!(Ty::parse("").unwrap_err().contains("is not a type"));
    }

    #[test]
    fn a_taker_accepts_the_same_type_or_a_narrower_set_of_choices() {
        let p = |s| Ty::parse(s).unwrap();
        assert!(p("sha").accepts(&p("sha")));
        assert!(!p("text").accepts(&p("sha")));
        assert!(!p("sha[]").accepts(&p("sha")));
        assert!(p("pass|fail|untraceable").accepts(&p("pass|fail")));
        assert!(!p("pass|fail").accepts(&p("pass|fail|untraceable")));
        assert!(!p("criterion[]").accepts(&p("text[]")));
    }
}
