//! JSON as the mailbox writes it: objects keep their key order, numbers keep
//! their literal text, and output is `jq -c`'s, byte for byte for every
//! value the mailbox holds. Hand-written because the mailbox needs exactly
//! jq's rendering, and because `cel-agent` may depend on nothing heavier.

use std::cmp::Ordering;

#[derive(Clone, Debug, PartialEq)]
pub enum Value {
    Null,
    Bool(bool),
    /// The literal as written; a number is never re-formatted.
    Num(String),
    Str(String),
    Arr(Vec<Value>),
    /// Insertion order, as jq keeps it.
    Obj(Vec<(String, Value)>),
}

impl Value {
    pub fn str(s: impl Into<String>) -> Value {
        Value::Str(s.into())
    }

    /// An object from its pairs, in order.
    pub fn obj<K: Into<String>>(pairs: impl IntoIterator<Item = (K, Value)>) -> Value {
        Value::Obj(pairs.into_iter().map(|(k, v)| (k.into(), v)).collect())
    }

    pub fn get(&self, key: &str) -> Option<&Value> {
        match self {
            Value::Obj(p) => p.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }

    /// The string at `key`, when it is one.
    pub fn get_str(&self, key: &str) -> Option<&str> {
        self.get(key).and_then(Value::as_str)
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            Value::Str(s) => Some(s),
            _ => None,
        }
    }

    /// jq's `. + {key: v}`: replaces in place, or appends.
    pub fn set(&mut self, key: &str, v: Value) {
        if let Value::Obj(p) = self {
            match p.iter_mut().find(|(k, _)| k == key) {
                Some(slot) => slot.1 = v,
                None => p.push((key.to_string(), v)),
            }
        }
    }

    /// jq's truthiness: everything but null and false.
    pub fn truthy(&self) -> bool {
        !matches!(self, Value::Null | Value::Bool(false))
    }

    /// `jq -c` output.
    pub fn compact(&self) -> String {
        let mut s = String::new();
        self.write(&mut s);
        s
    }

    pub fn write(&self, out: &mut String) {
        match self {
            Value::Null => out.push_str("null"),
            Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
            Value::Num(n) => out.push_str(n),
            Value::Str(s) => escape_into(s, out),
            Value::Arr(a) => {
                out.push('[');
                for (i, v) in a.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    v.write(out);
                }
                out.push(']');
            }
            Value::Obj(p) => {
                out.push('{');
                for (i, (k, v)) in p.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    escape_into(k, out);
                    out.push(':');
                    v.write(out);
                }
                out.push('}');
            }
        }
    }

    /// jq's default output: two-space indent, `"key": value`, empty
    /// containers as `{}` and `[]`; no trailing newline.
    pub fn pretty(&self) -> String {
        let mut s = String::new();
        self.write_pretty(&mut s, 0);
        s
    }

    fn write_pretty(&self, out: &mut String, depth: usize) {
        let pad = |out: &mut String, d: usize| out.extend(std::iter::repeat_n("  ", d));
        match self {
            Value::Arr(a) if !a.is_empty() => {
                out.push_str("[\n");
                for (i, v) in a.iter().enumerate() {
                    if i > 0 {
                        out.push_str(",\n");
                    }
                    pad(out, depth + 1);
                    v.write_pretty(out, depth + 1);
                }
                out.push('\n');
                pad(out, depth);
                out.push(']');
            }
            Value::Obj(p) if !p.is_empty() => {
                out.push_str("{\n");
                for (i, (k, v)) in p.iter().enumerate() {
                    if i > 0 {
                        out.push_str(",\n");
                    }
                    pad(out, depth + 1);
                    escape_into(k, out);
                    out.push_str(": ");
                    v.write_pretty(out, depth + 1);
                }
                out.push('\n');
                pad(out, depth);
                out.push('}');
            }
            v => v.write(out),
        }
    }

    /// jq string interpolation `"\(.x)"` and `-r` output: a string as it
    /// is, anything else as its JSON text.
    pub fn interp(&self) -> String {
        match self {
            Value::Str(s) => s.clone(),
            v => v.compact(),
        }
    }

    fn rank(&self) -> u8 {
        match self {
            Value::Null => 0,
            Value::Bool(false) => 1,
            Value::Bool(true) => 2,
            Value::Num(_) => 3,
            Value::Str(_) => 4,
            Value::Arr(_) => 5,
            Value::Obj(_) => 6,
        }
    }

    /// jq's order between this value and a string: null, booleans and
    /// numbers sort below every string, arrays and objects above, and two
    /// strings compare byte by byte.
    pub fn cmp_str(&self, s: &str) -> Ordering {
        match self {
            Value::Str(a) => a.as_bytes().cmp(s.as_bytes()),
            v => v.rank().cmp(&4),
        }
    }
}

/// jq's string escaping: `"` and `\`, the C0 controls (short forms for
/// \b \t \n \f \r) and DEL as `\u007f`; everything else verbatim.
pub fn escape_into(s: &str, out: &mut String) {
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{8}' => out.push_str("\\b"),
            '\t' => out.push_str("\\t"),
            '\n' => out.push_str("\\n"),
            '\u{c}' => out.push_str("\\f"),
            '\r' => out.push_str("\\r"),
            c if (c as u32) < 0x20 || c as u32 == 0x7f => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

pub fn quote(s: &str) -> String {
    let mut o = String::with_capacity(s.len() + 2);
    escape_into(s, &mut o);
    o
}

/// Parses one JSON value filling the whole text (whitespace around it is
/// allowed). The error says what was wrong, for a report.
pub fn parse(text: &str) -> Result<Value, String> {
    let mut p = Parser {
        b: text.as_bytes(),
        s: text,
        i: 0,
        depth: 0,
    };
    p.ws();
    let v = p.value()?;
    p.ws();
    if p.i != p.b.len() {
        return Err("unexpected text after the value".into());
    }
    Ok(v)
}

/// A line that is exactly one JSON object, or None.
pub fn parse_object(text: &str) -> Option<Value> {
    match parse(text) {
        Ok(v @ Value::Obj(_)) => Some(v),
        _ => None,
    }
}

struct Parser<'a> {
    b: &'a [u8],
    s: &'a str,
    i: usize,
    depth: u32,
}

impl Parser<'_> {
    fn ws(&mut self) {
        while self.i < self.b.len() && matches!(self.b[self.i], b' ' | b'\t' | b'\n' | b'\r') {
            self.i += 1;
        }
    }

    fn lit(&mut self, word: &str, v: Value) -> Result<Value, String> {
        if self.s[self.i..].starts_with(word) {
            self.i += word.len();
            Ok(v)
        } else {
            Err("invalid literal".into())
        }
    }

    fn value(&mut self) -> Result<Value, String> {
        if self.i >= self.b.len() {
            return Err("unfinished JSON term".into());
        }
        match self.b[self.i] {
            b'{' => self.object(),
            b'[' => self.array(),
            b'"' => Ok(Value::Str(self.string()?)),
            b't' => self.lit("true", Value::Bool(true)),
            b'f' => self.lit("false", Value::Bool(false)),
            b'n' => self.lit("null", Value::Null),
            b'-' | b'0'..=b'9' => self.number(),
            _ => Err("invalid character".into()),
        }
    }

    fn enter(&mut self) -> Result<(), String> {
        self.depth += 1;
        if self.depth > 256 {
            return Err("nested too deeply".into());
        }
        Ok(())
    }

    fn object(&mut self) -> Result<Value, String> {
        self.enter()?;
        self.i += 1;
        let mut v = Value::Obj(Vec::new());
        self.ws();
        if self.b.get(self.i) == Some(&b'}') {
            self.i += 1;
            self.depth -= 1;
            return Ok(v);
        }
        loop {
            self.ws();
            if self.b.get(self.i) != Some(&b'"') {
                return Err("object key is not a string".into());
            }
            let k = self.string()?;
            self.ws();
            if self.b.get(self.i) != Some(&b':') {
                return Err("expected ':'".into());
            }
            self.i += 1;
            self.ws();
            let item = self.value()?;
            v.set(&k, item);
            self.ws();
            match self.b.get(self.i) {
                Some(b',') => self.i += 1,
                Some(b'}') => {
                    self.i += 1;
                    self.depth -= 1;
                    return Ok(v);
                }
                _ => return Err("unfinished object".into()),
            }
        }
    }

    fn array(&mut self) -> Result<Value, String> {
        self.enter()?;
        self.i += 1;
        let mut a = Vec::new();
        self.ws();
        if self.b.get(self.i) == Some(&b']') {
            self.i += 1;
            self.depth -= 1;
            return Ok(Value::Arr(a));
        }
        loop {
            self.ws();
            a.push(self.value()?);
            self.ws();
            match self.b.get(self.i) {
                Some(b',') => self.i += 1,
                Some(b']') => {
                    self.i += 1;
                    self.depth -= 1;
                    return Ok(Value::Arr(a));
                }
                _ => return Err("unfinished array".into()),
            }
        }
    }

    fn number(&mut self) -> Result<Value, String> {
        let start = self.i;
        if self.b[self.i] == b'-' {
            self.i += 1;
        }
        let digits = |p: &mut Self| {
            let s = p.i;
            while p.i < p.b.len() && p.b[p.i].is_ascii_digit() {
                p.i += 1;
            }
            p.i > s
        };
        if !digits(self) {
            return Err("invalid numeric literal".into());
        }
        if self.b.get(self.i) == Some(&b'.') {
            self.i += 1;
            if !digits(self) {
                return Err("invalid numeric literal".into());
            }
        }
        if matches!(self.b.get(self.i), Some(b'e' | b'E')) {
            self.i += 1;
            if matches!(self.b.get(self.i), Some(b'+' | b'-')) {
                self.i += 1;
            }
            if !digits(self) {
                return Err("invalid numeric literal".into());
            }
        }
        Ok(Value::Num(self.s[start..self.i].to_string()))
    }

    fn hex4(&mut self) -> Result<u32, String> {
        let h = self.s.get(self.i..self.i + 4).ok_or("unfinished escape")?;
        let n = u32::from_str_radix(h, 16).map_err(|_| "invalid escape".to_string())?;
        self.i += 4;
        Ok(n)
    }

    fn string(&mut self) -> Result<String, String> {
        self.i += 1;
        let mut out = String::new();
        loop {
            let start = self.i;
            while self.i < self.b.len() && self.b[self.i] != b'"' && self.b[self.i] != b'\\' {
                self.i += 1;
            }
            out.push_str(&self.s[start..self.i]);
            match self.b.get(self.i) {
                None => return Err("unfinished string".into()),
                Some(b'"') => {
                    self.i += 1;
                    return Ok(out);
                }
                _ => {
                    self.i += 1;
                    let e = *self.b.get(self.i).ok_or("unfinished string")?;
                    self.i += 1;
                    match e {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'b' => out.push('\u{8}'),
                        b'f' => out.push('\u{c}'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        b'u' => {
                            let hi = self.hex4()?;
                            let c = if (0xD800..0xDC00).contains(&hi)
                                && self.s[self.i..].starts_with("\\u")
                            {
                                let save = self.i;
                                self.i += 2;
                                let lo = self.hex4()?;
                                if (0xDC00..0xE000).contains(&lo) {
                                    char::from_u32(0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00))
                                } else {
                                    self.i = save;
                                    None
                                }
                            } else {
                                char::from_u32(hi)
                            };
                            out.push(c.unwrap_or('\u{FFFD}'));
                        }
                        _ => return Err("invalid escape".into()),
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips_in_key_order_as_jq_prints() {
        let t = r#"{"id":"1","to":"root","n":1.0,"x":null,"a":[true,false],"o":{}}"#;
        assert_eq!(parse(t).unwrap().compact(), t);
    }

    #[test]
    fn escapes_as_jq_does() {
        let v = parse(r#""a\"b\\c\/d\u0001\u007f\t\n é""#).unwrap();
        assert_eq!(v.compact(), r#""a\"b\\c/d\u0001\u007f\t\n é""#);
    }

    #[test]
    fn duplicate_keys_keep_the_first_position_and_the_last_value() {
        assert_eq!(
            parse(r#"{"a":1,"b":2,"a":3}"#).unwrap().compact(),
            r#"{"a":3,"b":2}"#
        );
    }

    #[test]
    fn surrogate_pairs_and_lone_surrogates() {
        assert_eq!(parse(r#""\ud83d\ude00""#).unwrap(), Value::str("😀"));
        assert_eq!(parse(r#""\ud83d""#).unwrap(), Value::str("\u{FFFD}"));
    }

    #[test]
    fn rejects_what_is_not_one_value() {
        for bad in [
            "",
            "{",
            r#"{"a":1}{"b":2}"#,
            r#"{"id":"9"#,
            "[1,]",
            "tru",
            "{a:1}",
        ] {
            assert!(parse(bad).is_err(), "{bad}");
        }
        assert!(parse_object("[1]").is_none());
    }

    #[test]
    fn orders_like_jq_against_a_string() {
        assert_eq!(Value::Null.cmp_str(""), Ordering::Less);
        assert_eq!(Value::Num("9".into()).cmp_str("1"), Ordering::Less);
        assert_eq!(Value::obj::<&str>([]).cmp_str("1"), Ordering::Greater);
        assert_eq!(Value::str("2").cmp_str("10"), Ordering::Greater);
    }
}
