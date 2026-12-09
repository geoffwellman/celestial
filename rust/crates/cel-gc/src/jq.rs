//! jq's semantics for the few filters gc's rules were written in: what
//! indexes, what iterates, what compares equal and what `-r` prints. A step
//! jq would stop on is an `Err(())`, so a rule that failed on it in bash
//! fails here too.

use cel_format::json::{self, Value};

pub(crate) static NULL: Value = Value::Null;

/// `.k`: null for an absent key or on null; an error on anything but an
/// object or null.
pub(crate) fn idx<'a>(v: &'a Value, k: &str) -> Result<&'a Value, ()> {
    match v {
        Value::Obj(_) => Ok(v.get(k).unwrap_or(&NULL)),
        Value::Null => Ok(&NULL),
        _ => Err(()),
    }
}

/// `.a.b.c`.
pub(crate) fn path<'a>(v: &'a Value, keys: &[&str]) -> Result<&'a Value, ()> {
    keys.iter().try_fold(v, |v, k| idx(v, k))
}

/// `.[]?`: an array's elements, an object's values, else nothing.
pub(crate) fn each(v: &Value) -> Vec<&Value> {
    match v {
        Value::Arr(a) => a.iter().collect(),
        Value::Obj(o) => o.iter().map(|(_, x)| x).collect(),
        _ => Vec::new(),
    }
}

/// `.[]`: as `.[]?`, but anything else is an error (null included).
pub(crate) fn iter(v: &Value) -> Result<Vec<&Value>, ()> {
    match v {
        Value::Arr(_) | Value::Obj(_) => Ok(each(v)),
        _ => Err(()),
    }
}

/// A number's value, as jq compares numbers.
pub(crate) fn num(v: &Value) -> Option<f64> {
    match v {
        Value::Num(n) => n.parse().ok(),
        _ => None,
    }
}

/// jq's `==`: numbers by value, everything else by structure (objects
/// whatever their key order).
pub(crate) fn eq(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Num(_), Value::Num(_)) => num(a) == num(b),
        (Value::Arr(x), Value::Arr(y)) => {
            x.len() == y.len() && x.iter().zip(y).all(|(a, b)| eq(a, b))
        }
        (Value::Obj(x), Value::Obj(y)) => {
            x.len() == y.len() && x.iter().all(|(k, v)| b.get(k).is_some_and(|w| eq(v, w)))
        }
        _ => a == b,
    }
}

/// A non-empty string.
pub(crate) fn nonempty(v: &Value) -> bool {
    matches!(v, Value::Str(s) if !s.is_empty())
}

/// `x // d`: `d` for null and false.
pub(crate) fn or<'a>(v: &'a Value, d: &'a Value) -> &'a Value {
    if v.truthy() {
        v
    } else {
        d
    }
}

/// `tostring`.
pub(crate) fn tostring(v: &Value) -> String {
    v.interp()
}

/// What `$(jq -r ...)` leaves of one value: `-r`'s text, trailing newlines
/// removed.
pub(crate) fn raw(v: &Value) -> String {
    v.interp().trim_end_matches('\n').to_string()
}

/// `jq . <text>` on one document: None where jq fails (not JSON).
pub(crate) fn parse(text: &str) -> Option<Value> {
    json::parse(text).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(s: &str) -> Value {
        json::parse(s).unwrap()
    }

    #[test]
    fn indexing_and_iterating_fail_where_jq_does() {
        assert_eq!(idx(&p(r#"{"a":1}"#), "a"), Ok(&p("1")));
        assert_eq!(idx(&p("null"), "a"), Ok(&NULL));
        assert_eq!(idx(&p("[1]"), "a"), Err(()));
        assert_eq!(path(&p(r#"{"a":{"b":2}}"#), &["a", "b"]), Ok(&p("2")));
        assert_eq!(path(&p(r#"{"a":"x"}"#), &["a", "b"]), Err(()));
        assert_eq!(each(&p("3")).len(), 0);
        assert_eq!(each(&p(r#"{"a":1,"b":2}"#)), vec![&p("1"), &p("2")]);
        assert!(iter(&p("null")).is_err());
    }

    #[test]
    fn numbers_compare_by_value_and_objects_by_content() {
        assert!(eq(&p("1"), &p("1.0")));
        assert!(eq(&p(r#"{"a":1,"b":[2]}"#), &p(r#"{"b":[2.0],"a":1}"#)));
        assert!(!eq(&p("\"1\""), &p("1")));
        assert_eq!(raw(&p("\"x\\n\"")), "x");
        assert_eq!(raw(&p("{\"a\":1}")), "{\"a\":1}");
    }
}
