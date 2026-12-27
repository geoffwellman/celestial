//! The readers of a workspace's `workspace.yaml` that the solo look asks: its
//! products, each product's mode and repos, and whether its review policy names
//! any extra reviewer. The file is read ONCE per pass as JSON (`_yqr -c .`, the
//! cache lib/yaml.sh keeps by the file's text), and each answer is a function of
//! that JSON, written here as the jq programs of lib/workspace.sh
//! (`ws_product_names`, `ws_product_repos`, `ws_build_mode`) and lib/review-policy.sh
//! (`_review_extra_entries_read`) are.
//!
//! EVERY READER ANSWERS `None` (A DOUBT) FOR A SHAPE IT DOES NOT KNOW: a root that
//! is not a map, a list that is not a list, an entry that is not a map or has no
//! text name, a name with a character the shell would word-split or glob, a mode
//! that is not text, two repos of one name, a review block with a key Celestial
//! does not know. A doubt asks the bridge's own bash reader, as it did before this
//! module existed, so the answer stays the shell's. A plain shape never doubts.

use super::Step;
use crate::{died, End, Tick};
use cel_format::json::{self, Value};
use std::rc::Rc;

/// The `review:` keys Celestial knows, workspace-wide (lib/review-policy.sh
/// `_REVIEW_KEYS_WS`). A test reads the shell's list and goes red when they differ.
pub(crate) const REVIEW_KEYS_WS: &[&str] = &[
    "runtime", "model", "thinking", "post", "extra", "pool", "overflow",
];
/// The `review:` keys a repo may have (lib/review-policy.sh `_REVIEW_KEYS_REPO`).
pub(crate) const REVIEW_KEYS_REPO: &[&str] = &["extra"];

impl Tick {
    /// `_yqr -c . <wsdir>/workspace.yaml`: the file as JSON. Asked once per pass: an
    /// answer is kept while the file reads the same bytes before and after the
    /// call (as [`Tick::ask`] keeps the workspace readers). A failed call, an empty
    /// answer, an answer that does not parse, or a file that changed while it was
    /// read, is never kept, and is a doubt (None).
    pub(crate) fn workspace_json(&mut self, wsdir: &str) -> Step<Option<Rc<Value>>> {
        self.file_json(&format!("{wsdir}/workspace.yaml"))
    }

    /// `_yqr -c . $CEL_REGISTRY`: the registry as JSON, read once per pass as the
    /// workspace files are (the same rules: a doubt is None).
    pub(crate) fn registry_json(&mut self) -> Step<Option<Rc<Value>>> {
        let file = self.b.get("CEL_REGISTRY").map_err(|e| End::Fail(died(e)))?;
        self.file_json(&file)
    }

    fn file_json(&mut self, file: &str) -> Step<Option<Rc<Value>>> {
        let file = file.to_string();
        let Ok(before) = std::fs::read(&file) else {
            return Ok(None);
        };
        if let Some((bytes, v)) = self.ws_json.get(&file) {
            if *bytes == before {
                return Ok(Some(v.clone()));
            }
        }
        let r = self
            .b
            .call(&["_yqr", "-c", ".", &file])
            .map_err(|e| End::Fail(died(e)))?;
        let same = std::fs::read(&file).ok().as_deref() == Some(before.as_slice());
        if !r.ok() || r.out.is_empty() || !same {
            return Ok(None);
        }
        let Ok(v) = json::parse(&r.out) else {
            return Ok(None);
        };
        let v = Rc::new(v);
        self.ws_json.insert(file, (before, v.clone()));
        Ok(Some(v))
    }
}

/// A text the shell words and globs as it is: non-empty, and only characters that
/// are neither a separator nor a glob, so `for x in $(...)` yields it whole.
fn plain(s: &str) -> bool {
    !s.is_empty()
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// `.k // []` of a list: null, absent and false are the empty list; a list is
/// its items; anything else is a doubt.
fn list_of<'a>(v: &'a Value, k: &str) -> Option<&'a [Value]> {
    match v.get(k) {
        None | Some(Value::Null) | Some(Value::Bool(false)) => Some(&[]),
        Some(Value::Arr(a)) => Some(a),
        Some(_) => None,
    }
}

/// The root (a map) and its `repos` entries, each a map with a plain name.
fn repos_of(root: &Value) -> Option<&[Value]> {
    let Value::Obj(_) = root else {
        return None;
    };
    let repos = list_of(root, "repos")?;
    repos
        .iter()
        .all(|r| matches!(r, Value::Obj(_)) && r.get_str("name").is_some_and(plain))
        .then_some(repos)
}

/// `.products // []`, each product a map with a plain name, and its `repos` (if any)
/// a list of plain names.
fn products_of(root: &Value) -> Option<&[Value]> {
    let Value::Obj(_) = root else {
        return None;
    };
    let products = list_of(root, "products")?;
    for p in products {
        if !matches!(p, Value::Obj(_)) || !p.get_str("name").is_some_and(plain) {
            return None;
        }
        for r in list_of(p, "repos")? {
            if !r.as_str().is_some_and(plain) {
                return None;
            }
        }
    }
    Some(products)
}

/// `ws_product_names`: the declared products in file order, then the top-level
/// repos no declared product lists as their implicit products, each name once.
pub(crate) fn product_names(root: &Value) -> Option<Vec<String>> {
    let products = products_of(root)?;
    let repos = repos_of(root)?;
    let used: Vec<&str> = products
        .iter()
        .flat_map(|p| list_of(p, "repos").unwrap_or(&[]))
        .filter_map(Value::as_str)
        .collect();
    let mut names: Vec<String> = Vec::new();
    let declared = products.iter().filter_map(|p| p.get_str("name"));
    let implicit = repos
        .iter()
        .filter_map(|r| r.get_str("name"))
        .filter(|n| !used.contains(n));
    for n in declared.chain(implicit) {
        if !names.iter().any(|x| x == n) {
            names.push(n.to_string());
        }
    }
    Some(names)
}

/// `ws_product_repos`: the repos the first declared product of that name lists, in
/// order (duplicates kept); a product that lists none, or is not declared, is its
/// own one repo.
pub(crate) fn product_repos(root: &Value, product: &str) -> Option<Vec<String>> {
    let products = products_of(root)?;
    let listed: Vec<String> = match products.iter().find(|p| p.get_str("name") == Some(product)) {
        Some(p) => list_of(p, "repos")?
            .iter()
            .filter_map(Value::as_str)
            .map(str::to_string)
            .collect(),
        None => Vec::new(),
    };
    if listed.is_empty() {
        Some(vec![product.to_string()])
    } else {
        Some(listed)
    }
}

/// `ws_repo_names`: the repos in file order, each name as `ws_repo_names` writes it (a
/// plain name, every repo of the file, a duplicate kept). A doubt for any odd shape.
pub(crate) fn repo_names(root: &Value) -> Option<Vec<String>> {
    Some(
        repos_of(root)?
            .iter()
            .filter_map(|r| r.get_str("name"))
            .map(str::to_string)
            .collect(),
    )
}

/// The text `.k // ""` gives, as `tostring` writes it for the values these fields hold:
/// absent, null and false are the empty text, text is itself; anything else is a doubt.
fn text_of(v: Option<&Value>) -> Option<String> {
    match v {
        None | Some(Value::Null) | Some(Value::Bool(false)) => Some(String::new()),
        Some(Value::Str(s)) => Some(s.clone()),
        Some(_) => None,
    }
}

/// `ws_repo_get <wsdir> <repo> <key>`: the first repo of that name's key as text, "" when
/// there is no such repo or no such key. A doubt for an odd shape.
pub(crate) fn repo_text(root: &Value, repo: &str, key: &str) -> Option<String> {
    let repos = repos_of(root)?;
    let mine = repos.iter().find(|r| r.get_str("name") == Some(repo));
    text_of(mine.and_then(|r| r.get(key)))
}

/// `ws_github_user` and `ws_github_ssh_host`: the workspace's `github.<key>` as text. The
/// `github` block absent or null is no account; any other shape of it is a doubt.
pub(crate) fn github_text(root: &Value, key: &str) -> Option<String> {
    let Value::Obj(_) = root else {
        return None;
    };
    match root.get("github") {
        None | Some(Value::Null) => Some(String::new()),
        Some(g @ Value::Obj(_)) => text_of(g.get(key)),
        Some(_) => None,
    }
}

/// `ws_repo_pr_authors <wsdir> <repo>`: each login the repo's `pr_authors` lists that the
/// forge reports (`app/<name>` or a plain login), in order. A list that is not a list names
/// nobody, as the shell's `if type == "array"` does. A login with a newline is a doubt: the
/// shell's regex reads its end of line differently.
pub(crate) fn pr_authors(root: &Value, repo: &str) -> Option<Vec<String>> {
    let repos = repos_of(root)?;
    let mine = repos.iter().find(|r| r.get_str("name") == Some(repo));
    let Some(Value::Arr(list)) = mine.and_then(|r| r.get("pr_authors")) else {
        return Some(Vec::new());
    };
    let mut out = Vec::new();
    for v in list {
        let Value::Str(s) = v else {
            continue;
        };
        if s.contains('\n') {
            return None;
        }
        if login_ok(s) {
            out.push(s.clone());
        }
    }
    Some(out)
}

/// `_WS_LOGIN_RE`: `^(app/)?[A-Za-z0-9][A-Za-z0-9._-]{0,38}$`.
fn login_ok(s: &str) -> bool {
    let b = s.strip_prefix("app/").unwrap_or(s).as_bytes();
    let [first, rest @ ..] = b else {
        return false;
    };
    first.is_ascii_alphanumeric()
        && rest.len() <= 38
        && rest
            .iter()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b'-'))
}

/// `ws_product_declared <wsdir> <product>`: whether `.products` has an entry named
/// `product` (`(.products // []) | map(select(.name == $p)) | length`); None where
/// `products_of` doubts the file.
pub(crate) fn product_declared(root: &Value, product: &str) -> Option<bool> {
    let products = products_of(root)?;
    Some(products.iter().any(|p| p.get_str("name") == Some(product)))
}

/// `registry_names` (lib/registry.sh): the keys of `.workspaces`, one a line, in file
/// order, when every entry is a map with a text path of some length. A doubt where
/// the shell's own check errors.
pub(crate) fn registry_names(root: &Value) -> Option<String> {
    let Value::Obj(_) = root else {
        return None;
    };
    let Some(Value::Obj(ws)) = root.get("workspaces") else {
        return None;
    };
    let whole = ws.iter().all(|(_, e)| {
        matches!(e, Value::Obj(_)) && e.get_str("path").is_some_and(|p| !p.is_empty())
    });
    whole.then(|| {
        ws.iter()
            .map(|(k, _)| k.as_str())
            .collect::<Vec<_>>()
            .join("\n")
    })
}

/// `registry_path <name>` (lib/registry.sh): the entry's path with a leading `~`
/// expanded (`expand`); "" when it has none, or the name is not registered. A doubt
/// where the shell errors: a `.workspaces` that is not a map, an entry that is neither
/// a map nor null, a path that is not text, or no HOME to expand into.
pub(crate) fn registry_path(root: &Value, name: &str, home: Option<&str>) -> Option<String> {
    let Some(Value::Obj(ws)) = root.get("workspaces") else {
        return None;
    };
    let Some((_, entry)) = ws.iter().find(|(k, _)| k == name) else {
        return Some(String::new());
    };
    let p = match entry {
        Value::Obj(_) => match entry.get("path") {
            None | Some(Value::Null | Value::Bool(false)) => return Some(String::new()),
            Some(v) => v.as_str()?,
        },
        Value::Null => return Some(String::new()),
        _ => return None,
    };
    if p.is_empty() {
        return Some(String::new());
    }
    match (p, home.filter(|h| !h.is_empty())) {
        ("~", Some(h)) => Some(h.to_string()),
        (p, Some(h)) if p.starts_with("~/") => Some(format!("{h}/{}", &p[2..])),
        (p, _) if p == "~" || p.starts_with("~/") => None,
        (p, _) => Some(p.to_string()),
    }
}

/// `.mode` of a product or repo as `ws_build_mode` reads it through `// ""`: absent,
/// null and false are the empty text; text is itself; anything else is a doubt.
fn mode_of(v: &Value) -> Option<&str> {
    match v.get("mode") {
        None | Some(Value::Null) | Some(Value::Bool(false)) => Some(""),
        Some(Value::Str(s)) if !s.contains('\n') => Some(s),
        Some(_) => None,
    }
}

/// `ws_build_mode`: the first declared product of that name's mode; an undeclared
/// name reads the first repo of that name's mode; nothing set is `solo`.
pub(crate) fn build_mode(root: &Value, product: &str) -> Option<String> {
    let products = products_of(root)?;
    let text = match products.iter().find(|p| p.get_str("name") == Some(product)) {
        Some(p) => mode_of(p)?,
        None => match repos_of(root)?
            .iter()
            .find(|r| r.get_str("name") == Some(product))
        {
            Some(r) => mode_of(r)?,
            None => "",
        },
    };
    Some(if text.is_empty() {
        "solo".to_string()
    } else {
        text.to_string()
    })
}

/// One `review:` block's word for the extras: no extra reviewer, extras declared, or
/// a shape the shell's read decides (a doubt).
enum Block {
    None,
    Extras,
}

fn review_block(v: Option<&Value>, known: &[&str]) -> Option<Block> {
    let Some(v) = v else {
        return Some(Block::None);
    };
    match v {
        Value::Null => Some(Block::None),
        Value::Obj(kvs) => {
            if kvs.iter().any(|(k, _)| !known.contains(&k.as_str())) {
                return None;
            }
            match v.get("extra") {
                None | Some(Value::Null) => Some(Block::None),
                Some(Value::Arr(a)) if a.is_empty() => Some(Block::None),
                Some(Value::Arr(_)) => Some(Block::Extras),
                Some(_) => None,
            }
        }
        _ => None,
    }
}

/// `review_extra_entries <wsdir> <repo>` is `[]` (the policy names no extra reviewer
/// for the repo): Some(true). Declared extras, workspace-wide or on the repo, are
/// Some(false) - the shell's answer is not `[]` for them. A duplicated repo name, or
/// any odd shape, is a doubt (None), and the bridge's reader answers.
pub(crate) fn extra_reviewers_quiet(root: &Value, repo: &str) -> Option<bool> {
    let repos = repos_of(root)?;
    let mine: Vec<&Value> = repos
        .iter()
        .filter(|r| r.get_str("name") == Some(repo))
        .collect();
    if mine.len() > 1 {
        return None;
    }
    let ws = review_block(root.get("review"), REVIEW_KEYS_WS)?;
    let own = review_block(mine.first().and_then(|r| r.get("review")), REVIEW_KEYS_REPO)?;
    Some(matches!(ws, Block::None) && matches!(own, Block::None))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn j(text: &str) -> Value {
        json::parse(text).unwrap()
    }

    // `ws_product_declared`: a product listed under `products` is declared; a repo that no
    // product names is implicit, not declared. Red when the top-level repos count as declared.
    #[test]
    fn a_declared_product_is_told_from_an_implicit_one() {
        let root = j(
            r#"{"products":[{"name":"bundle","repos":["core"]}],"repos":[{"name":"core"},{"name":"loose"}]}"#,
        );
        assert_eq!(product_declared(&root, "bundle"), Some(true));
        assert_eq!(product_declared(&root, "loose"), Some(false));
        assert_eq!(product_declared(&j(r#"{"products":5}"#), "bundle"), None);
    }

    // The registry as lib/registry.sh reads it: the names in file order; a path with a
    // leading `~` expanded; "" for an unregistered name. Red when an entry the shell
    // errors on is skipped rather than left to the shell (a doubt is None).
    #[test]
    fn the_registry_names_and_paths_as_the_shell_reads_them() {
        let reg = j(r#"{"workspaces":{"plane":{"path":"~/ws/plane"},"other":{"path":"/srv/o"}}}"#);
        assert_eq!(registry_names(&reg).as_deref(), Some("plane\nother"));
        assert_eq!(
            registry_path(&reg, "plane", Some("/home/u")).as_deref(),
            Some("/home/u/ws/plane")
        );
        assert_eq!(
            registry_path(&reg, "missing", Some("/home/u")).as_deref(),
            Some("")
        );
        assert_eq!(registry_path(&reg, "plane", None), None);
        let bad = j(r#"{"workspaces":{"plane":{"path":"~/ws"},"x":{"path":""}}}"#);
        assert_eq!(registry_names(&bad), None);
        assert_eq!(
            registry_path(&bad, "plane", Some("/h")).as_deref(),
            Some("/h/ws")
        );
    }

    /// The plain shapes answer, and never a doubt.
    #[test]
    fn plain_shapes_answer_without_a_doubt() {
        let root = j(
            r#"{"products":[{"name":"bundle","repos":["widget","gadget"],"mode":"solo"},
            {"name":"other","mode":"manual"}],"repos":[{"name":"widget"},{"name":"gadget"},{"name":"lone"}]}"#,
        );
        assert_eq!(product_names(&root).unwrap(), ["bundle", "other", "lone"]);
        assert_eq!(
            product_repos(&root, "bundle").unwrap(),
            ["widget", "gadget"]
        );
        assert_eq!(product_repos(&root, "lone").unwrap(), ["lone"]);
        assert_eq!(build_mode(&root, "bundle").unwrap(), "solo");
        assert_eq!(build_mode(&root, "other").unwrap(), "manual");
        assert_eq!(build_mode(&root, "lone").unwrap(), "solo");
        assert_eq!(extra_reviewers_quiet(&root, "widget"), Some(true));
    }

    #[test]
    fn declared_extras_are_not_quiet_workspace_wide_or_on_the_repo() {
        let ws = j(
            r#"{"review":{"extra":[{"kind":"review","focus":"security","paths":["src/**"]}]},"repos":[{"name":"widget"}]}"#,
        );
        assert_eq!(extra_reviewers_quiet(&ws, "widget"), Some(false));
        let own = j(
            r#"{"repos":[{"name":"widget","review":{"extra":[{"focus":"db","paths":["m/**"]}]}}]}"#,
        );
        assert_eq!(extra_reviewers_quiet(&own, "widget"), Some(false));
        assert_eq!(
            extra_reviewers_quiet(&own, "gadget"),
            Some(true),
            "gadget has no repo block and no workspace-wide extra"
        );
    }

    #[test]
    fn odd_shapes_are_doubts() {
        for text in [
            "[]",
            "null",
            r#"{"repos":"widget"}"#,
            r#"{"repos":[{"name":"widget"},{"name":"widget"}]}"#,
            r#"{"review":{"bogus":1}}"#,
            r#"{"review":{"extra":"security"}}"#,
            r#"{"review":false}"#,
            r#"{"repos":[{"name":"widget","review":{"extra":{"x":1}}}]}"#,
            r#"{"repos":[{"name":7}]}"#,
            r#"{"products":[{"repos":["a"]}]}"#,
            r#"{"products":[{"name":"bu ndle"}]}"#,
            r#"{"products":[{"name":"b","repos":"x"}]}"#,
        ] {
            let root = j(text);
            assert!(
                product_names(&root).is_none() || extra_reviewers_quiet(&root, "widget").is_none(),
                "{text} must be a doubt somewhere"
            );
        }
        assert!(extra_reviewers_quiet(&j(r#"{"review":{"bogus":1}}"#), "w").is_none());
        assert!(extra_reviewers_quiet(&j(r#"{"review":{"extra":"x"}}"#), "w").is_none());
        assert!(
            extra_reviewers_quiet(&j(r#"{"repos":[{"name":"w"},{"name":"w"}]}"#), "w").is_none()
        );
        assert!(build_mode(&j(r#"{"products":[{"name":"p","mode":["solo"]}]}"#), "p").is_none());
        assert!(build_mode(&j(r#"{"products":[{"name":"p","mode":true}]}"#), "p").is_none());
    }

    /// The known keys are the shell's: a test that goes red when either list differs.
    #[test]
    fn known_review_keys_are_the_shells() {
        let shell = std::fs::read_to_string(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../lib/review-policy.sh"
        ))
        .unwrap();
        let line = |name: &str| {
            let prefix = format!("{name}='");
            let start = shell
                .lines()
                .find_map(|l| l.strip_prefix(&prefix))
                .expect(name);
            json::parse(start.trim_end_matches('\'')).unwrap()
        };
        let as_strs = |v: Value| -> Vec<String> {
            match v {
                Value::Arr(a) => a
                    .iter()
                    .filter_map(|x| x.as_str().map(str::to_string))
                    .collect(),
                _ => panic!("not a list"),
            }
        };
        let rust = |k: &[&str]| k.iter().map(|s| s.to_string()).collect::<Vec<String>>();
        assert_eq!(as_strs(line("_REVIEW_KEYS_WS")), rust(REVIEW_KEYS_WS));
        assert_eq!(as_strs(line("_REVIEW_KEYS_REPO")), rust(REVIEW_KEYS_REPO));
    }

    /// A tick on a stub root: `lib/steward.sh` holds `stubs` and a `_yqr` that answers its
    /// file's text and logs one `y` a call; `CEL_REGISTRY` is `<root>/registry.yaml`. Each
    /// stub that logs writes one letter to `<root>/log`.
    pub(crate) fn stub_tick(tag: &str, stubs: &str) -> (Tick, std::path::PathBuf) {
        cel_format::mailboxes::keep_files_for_tests();
        let root = std::env::temp_dir().join(format!(
            "cel-steward-solo-{tag}-{}-{}",
            std::process::id(),
            0
        ));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("lib")).unwrap();
        std::fs::write(
            root.join("lib/common.sh"),
            format!("CEL_REGISTRY={}\n", root.join("registry.yaml").display()),
        )
        .unwrap();
        std::fs::write(
            root.join("lib/bridge.sh"),
            include_str!("../../../../../lib/bridge.sh"),
        )
        .unwrap();
        std::fs::write(
            root.join("lib/steward.sh"),
            format!(
                "L={}\n_yqr() {{ echo y >> \"$L\"; cat \"${{@: -1}}\"; }}\n{stubs}\n",
                root.join("log").display()
            ),
        )
        .unwrap();
        let t = Tick::new(
            cel_proc::bridge::Bridge::spawn(&root, &["steward"]).unwrap(),
            false,
        );
        (t, root)
    }

    /// The letters a stub logged, by count.
    pub(crate) fn logged(root: &std::path::Path, letter: char) -> usize {
        std::fs::read_to_string(root.join("log"))
            .map_or(0, |s| s.chars().filter(|c| *c == letter).count())
    }

    fn answered<T>(r: Step<T>) -> T {
        match r {
            Ok(v) => v,
            Err(_) => panic!("the bridge ended"),
        }
    }

    /// The workspace file is asked once per pass; an edit is seen by the next ask.
    #[test]
    fn the_workspace_file_is_read_once_and_again_when_its_bytes_change() {
        let (mut t, root) = stub_tick("wsy-once", "");
        let ws = root.join("ws");
        std::fs::create_dir_all(&ws).unwrap();
        std::fs::write(ws.join("workspace.yaml"), r#"{"name":"a"}"#).unwrap();
        let d = ws.display().to_string();
        assert_eq!(
            answered(t.workspace_json(&d)).unwrap().get_str("name"),
            Some("a")
        );
        assert_eq!(
            answered(t.workspace_json(&d)).unwrap().get_str("name"),
            Some("a")
        );
        assert_eq!(logged(&root, 'y'), 1, "the second answer is kept");
        std::fs::write(ws.join("workspace.yaml"), r#"{"name":"b"}"#).unwrap();
        assert_eq!(
            answered(t.workspace_json(&d)).unwrap().get_str("name"),
            Some("b")
        );
        assert_eq!(logged(&root, 'y'), 2, "an edit is asked again");
        t.b.close();
        std::fs::remove_dir_all(root).unwrap();
    }

    /// An answer that does not parse is a doubt, and is never kept.
    #[test]
    fn an_answer_that_does_not_parse_is_asked_again() {
        let (mut t, root) = stub_tick("wsy-bad", "");
        let ws = root.join("ws");
        std::fs::create_dir_all(&ws).unwrap();
        std::fs::write(ws.join("workspace.yaml"), "not json").unwrap();
        let d = ws.display().to_string();
        assert!(answered(t.workspace_json(&d)).is_none());
        assert!(answered(t.workspace_json(&d)).is_none());
        assert_eq!(logged(&root, 'y'), 2, "a doubt is never kept");
        t.b.close();
        std::fs::remove_dir_all(root).unwrap();
    }

    /// The registry is asked once per pass while its file reads the same bytes.
    #[test]
    fn the_registry_is_asked_once_per_pass_and_again_when_it_changes() {
        let (mut t, root) = stub_tick(
            "wsy-reg",
            "registry_names() { echo r >> \"$L\"; echo alpha; }",
        );
        std::fs::write(root.join("registry.yaml"), "a").unwrap();
        assert_eq!(answered(t.registry_names()), vec!["alpha".to_string()]);
        assert_eq!(answered(t.registry_names()), vec!["alpha".to_string()]);
        assert_eq!(logged(&root, 'r'), 1);
        std::fs::write(root.join("registry.yaml"), "bb").unwrap();
        assert_eq!(answered(t.registry_names()), vec!["alpha".to_string()]);
        assert_eq!(logged(&root, 'r'), 2, "a changed registry is asked again");
        t.b.close();
        std::fs::remove_dir_all(root).unwrap();
    }

    /// Each fixture: its name, whether its shape is plain (no reader may doubt), and its text.
    /// Plain shapes answer; the odd ones may doubt, and a doubt must not be a wrong answer.
    const FIXTURES: &[(&str, bool, &str)] = &[
        ("bundle", true, "name: a\nproducts:\n  - name: bundle\n    repos: [widget, gadget]\n    mode: solo\n  - name: other\n    mode: manual\nrepos:\n  - name: widget\n  - name: gadget\n  - name: lone\n"),
        ("implicit_only", true, "name: a\nrepos:\n  - name: widget\n  - name: lone\n    mode: manual\n"),
        ("products_no_repos_key", true, "name: a\nproducts:\n  - name: bundle\n    mode: solo\n"),
        ("products_empty_list", true, "name: a\nproducts: []\nrepos:\n  - name: widget\n"),
        ("repos_null", true, "name: a\nproducts:\n  - name: bundle\nrepos:\n"),
        ("mode_false", true, "name: a\nproducts:\n  - name: bundle\n    mode: false\n"),
        ("repo_named_like_product", true, "name: a\nproducts:\n  - name: bundle\n    repos: [widget]\nrepos:\n  - name: bundle\n    mode: manual\n  - name: widget\n"),
        ("extras_workspace_wide", true, "name: a\nrepos:\n  - name: widget\nreview:\n  extra:\n    - kind: review\n      focus: security\n      paths: [\"src/**\"]\n"),
        ("extras_on_repo", true, "name: a\nrepos:\n  - name: widget\n    review:\n      extra:\n        - focus: db\n          paths: [\"m/**\"]\n"),
        ("known_keys_no_extras", true, "name: a\nrepos:\n  - name: widget\nreview:\n  model: x\n  extra: []\n"),
        ("review_null", true, "name: a\nreview:\nrepos:\n  - name: widget\n"),
        ("duplicate_repo_name", false, "name: a\nrepos:\n  - name: widget\n  - name: widget\n"),
        ("review_unknown_key", false, "name: a\nrepos:\n  - name: widget\nreview:\n  bogus: 1\n"),
        ("extra_not_a_list", false, "name: a\nrepos:\n  - name: widget\nreview:\n  extra: security\n"),
        ("mode_not_text", false, "name: a\nproducts:\n  - name: bundle\n    mode: 1\n"),
        ("name_with_a_space", false, "name: a\nproducts:\n  - name: bu ndle\n"),
        ("products_not_a_list", false, "name: a\nproducts: widget\n"),
        ("empty_file", false, ""),
        ("not_a_map", false, "- widget\n- gadget\n"),
        ("repo_review_not_a_map", false, "name: a\nrepos:\n  - name: widget\n    review: [1]\n"),
        ("two_products_one_name", true, "name: a\nproducts:\n  - name: bundle\n    repos: [widget]\n    mode: manual\n  - name: bundle\n    repos: [gadget]\n    mode: solo\nrepos:\n  - name: widget\n  - name: gadget\n"),
        ("two_products_first_lists_no_repos", true, "name: a\nproducts:\n  - name: bundle\n    mode: manual\n  - name: bundle\n    repos: [widget]\nrepos:\n  - name: widget\n"),
        ("second_document", false, "name: a\nrepos:\n  - name: widget\n---\nname: b\nrepos:\n  - name: gadget\n"),
        ("mode_block_text", false, "name: a\nproducts:\n  - name: bundle\n    mode: |\n      manual\n"),
        ("mode_block_empty", false, "name: a\nproducts:\n  - name: bundle\n    mode: |\n"),
    ];

    /// The names, modes, repos and extra-reviewer answers the shell's readers give over each fixture, one
    /// line each, as the probe script prints them (`N`, `M`, `R`, `X`, and `J` for the file's JSON).
    const PROBE: &str = r#"CEL_ROOT="$1"; ws="$2"; shift 2
. "$CEL_ROOT/lib/review-policy.sh" || exit 3
printf 'J\t%s\n' "$(_yqr -c . "$ws/workspace.yaml" 2>/dev/null)"
while IFS= read -r n; do printf 'N\t%s\n' "$n"; done < <(ws_product_names "$ws" 2>/dev/null)
for p in "$@"; do
  printf 'M\t%s\t%s\n' "$p" "$(ws_build_mode "$ws" "$p" 2>/dev/null)"
  while IFS= read -r r; do printf 'R\t%s\t%s\n' "$p" "$r"; done < <(ws_product_repos "$ws" "$p" 2>/dev/null)
  if out="$(review_extra_entries "$ws" "$p" 2>/dev/null)" && [ "$out" = '[]' ]; then printf 'X\t%s\tquiet\n' "$p"
  else printf 'X\t%s\towed\n' "$p"; fi
done
"#;

    /// The JSON text of the probe's `J` block: its first line, and each line after it until a probe line (`N`, `M`, `R`,
    /// `X`). The shell's own read gives one JSON document per line, and a file with two documents is two lines here.
    fn json_block(lines: &[String]) -> String {
        let mut out = String::new();
        let mut inside = false;
        for l in lines {
            if let Some(rest) = l.strip_prefix("J\t") {
                inside = true;
                out.push_str(rest);
                out.push('\n');
            } else if inside
                && !["N\t", "M\t", "R\t", "X\t"]
                    .iter()
                    .any(|t| l.starts_with(t))
            {
                out.push_str(l);
                out.push('\n');
            } else {
                inside = false;
            }
        }
        out.trim().to_string()
    }

    /// The shell's answers for one fixture, as PROBE prints them.
    fn shell_lines(dir: &std::path::Path, probes: &[&str]) -> Vec<String> {
        let root = concat!(env!("CARGO_MANIFEST_DIR"), "/../../../");
        let out = std::process::Command::new("/bin/bash")
            .arg("-c")
            .arg(PROBE)
            .arg("probe")
            .arg(root)
            .arg(dir)
            .args(probes)
            .output()
            .unwrap();
        assert!(
            out.status.code() != Some(3),
            "the shell libraries did not source"
        );
        String::from_utf8_lossy(&out.stdout)
            .lines()
            .map(str::to_string)
            .collect()
    }

    /// The comparison: for each fixture, each Rust reader's answer equals the shell's, or is a doubt; and a
    /// plain fixture has no doubt at all.
    #[test]
    fn the_readers_answer_what_the_shell_answers_or_doubt() {
        let probes = ["bundle", "other", "lone", "widget", "gadget", "zzz"];
        let base =
            std::env::temp_dir().join(format!("cel-steward-solo-cmp-{}-{}", std::process::id(), 0));
        let _ = std::fs::remove_dir_all(&base);
        let mut bad = Vec::new();
        for (name, plain, text) in FIXTURES {
            let dir = base.join(name);
            std::fs::create_dir_all(&dir).unwrap();
            std::fs::write(dir.join("workspace.yaml"), text).unwrap();
            let lines = shell_lines(&dir, &probes);
            // the file's JSON is every line from `J` to the first probe line: a second document is a second line of it
            let json = json_block(&lines);
            let root = if json.is_empty() {
                None
            } else {
                json::parse(&json).ok()
            };
            let shell_names: Vec<String> = lines
                .iter()
                .filter_map(|l| l.strip_prefix("N\t"))
                .map(str::to_string)
                .collect();
            let Some(root) = root else {
                if *plain {
                    bad.push(format!("{name}: a plain shape doubted: the file's JSON"));
                }
                continue;
            };
            let mut doubt = Vec::new();
            match product_names(&root) {
                Some(names) if names != shell_names => {
                    bad.push(format!("{name}: names {names:?} vs shell {shell_names:?}"))
                }
                Some(_) => {}
                None => doubt.push("product names".to_string()),
            }
            for p in probes {
                let shell_mode = lines
                    .iter()
                    .find_map(|l| l.strip_prefix(&format!("M\t{p}\t")))
                    .unwrap_or("");
                match build_mode(&root, p) {
                    Some(m) if m != shell_mode => {
                        bad.push(format!("{name}: mode of {p} {m:?} vs shell {shell_mode:?}"))
                    }
                    Some(_) => {}
                    None => doubt.push(format!("mode of {p}")),
                }
                let shell_repos: Vec<String> = lines
                    .iter()
                    .filter_map(|l| l.strip_prefix(&format!("R\t{p}\t")).map(str::to_string))
                    .collect();
                match product_repos(&root, p) {
                    Some(r) if r != shell_repos => bad.push(format!(
                        "{name}: repos of {p} {r:?} vs shell {shell_repos:?}"
                    )),
                    Some(_) => {}
                    None => doubt.push(format!("repos of {p}")),
                }
                let shell_quiet = lines.iter().any(|l| *l == format!("X\t{p}\tquiet"));
                match extra_reviewers_quiet(&root, p) {
                    Some(q) if q != shell_quiet => bad.push(format!(
                        "{name}: extras of {p} quiet={q} vs shell {shell_quiet}"
                    )),
                    Some(_) => {}
                    None => doubt.push(format!("extras of {p}")),
                }
            }
            if *plain && !doubt.is_empty() {
                bad.push(format!(
                    "{name}: a plain shape doubted: {}",
                    doubt.join(", ")
                ));
            }
        }
        let _ = std::fs::remove_dir_all(&base);
        assert!(bad.is_empty(), "{}", bad.join("\n"));
    }

    /// Each fixture of the repo readers: its name, whether its shape is plain (no reader may doubt), and its text.
    const REPO_FIXTURES: &[(&str, bool, &str)] = &[
        ("plain", true, "name: a\ngithub:\n  user: acct-a\n  ssh_host: gh-alias\nrepos:\n  - name: widget\n    url: \"git@github.com:someone/widget.git\"\n    pr_authors: [\"app/helper-bot\", \"someone-else\"]\n  - name: gadget\n    url: \"https://github.com/someone/gadget\"\n    forge: github\n  - name: lone\n    url: \"ssh://git@github.com/someone/lone.git\"\n    host: github.com\n"),
        ("no_repos", true, "name: a\n"),
        ("repos_null", true, "name: a\nrepos:\n"),
        ("pr_authors_not_a_list", true, "repos:\n  - name: widget\n    url: \"git@github.com:someone/widget.git\"\n    pr_authors: someone\n"),
        ("pr_authors_odd_logins", true, "repos:\n  - name: widget\n    pr_authors: [\"bad name\", \"Good-1\", 7, \"app/x\", \"-leading\", \"ok.dot_under\", \"a012345678901234567890123456789123456789\", \"a01234567890123456789012345678912345678\"]\n"),
        ("declared_false", true, "repos:\n  - name: widget\n    url: \"git@github.com:someone/widget.git\"\n    forge: false\n    host: false\ngithub:\n  user: false\n"),
        ("duplicate_repo_name", false, "repos:\n  - name: widget\n    url: a\n  - name: widget\n    url: b\n"),
        ("url_is_a_number", false, "repos:\n  - name: widget\n    url: 7\n"),
        ("github_is_text", false, "github: acct\nrepos:\n  - name: widget\n"),
        ("user_is_a_number", false, "github:\n  user: 42\n"),
        ("author_with_newline", false, "repos:\n  - name: widget\n    pr_authors: [\"a\\nb\"]\n"),
        ("not_a_map", false, "- widget\n"),
        ("empty_file", false, ""),
    ];

    /// The repo readers' probe: each shell reader over the file, one answer a line (`J` the file as
    /// JSON, `N` a repo name, `U` the account, `H` the ssh alias, `G` a repo's url, forge or host, and
    /// `A` each PR author a repo lists), for the repos named.
    const REPO_PROBE: &str = r#"CEL_ROOT="$1"; ws="$2"; shift 2
. "$CEL_ROOT/lib/review-policy.sh" || exit 3
printf 'J\t%s\n' "$(_yqr -c . "$ws/workspace.yaml" 2>/dev/null)"
while IFS= read -r n; do printf 'N\t%s\n' "$n"; done < <(ws_repo_names "$ws" 2>/dev/null)
printf 'U\t%s\n' "$(ws_github_user "$ws" 2>/dev/null)"
printf 'H\t%s\n' "$(ws_github_ssh_host "$ws" 2>/dev/null)"
for r in "$@"; do
  for k in url forge host; do printf 'G\t%s\t%s\t%s\n' "$r" "$k" "$(ws_repo_get "$ws" "$r" "$k" 2>/dev/null)"; done
  while IFS= read -r a; do printf 'A\t%s\t%s\n' "$r" "$a"; done < <(ws_repo_pr_authors "$ws" "$r" 2>/dev/null)
done
"#;

    /// The repo readers answer what the shell's readers answer, or doubt - never another answer - and a
    /// plain file never doubts.
    #[test]
    fn the_repo_readers_answer_what_the_shell_answers_or_doubt() {
        let probes = ["widget", "gadget", "lone", "zzz"];
        let base =
            std::env::temp_dir().join(format!("cel-steward-repo-cmp-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let root_dir = concat!(env!("CARGO_MANIFEST_DIR"), "/../../../");
        let mut bad = Vec::new();
        for (name, plain, text) in REPO_FIXTURES {
            let dir = base.join(name);
            std::fs::create_dir_all(&dir).unwrap();
            std::fs::write(dir.join("workspace.yaml"), text).unwrap();
            let out = std::process::Command::new("/bin/bash")
                .arg("-c")
                .arg(REPO_PROBE)
                .arg("probe")
                .arg(root_dir)
                .arg(&dir)
                .args(probes)
                .output()
                .unwrap();
            assert!(
                out.status.code() != Some(3),
                "the shell libraries did not source"
            );
            let lines: Vec<String> = String::from_utf8_lossy(&out.stdout)
                .lines()
                .map(str::to_string)
                .collect();
            let shell_rows = |tag: &str| -> Vec<String> {
                lines
                    .iter()
                    .filter_map(|l| l.strip_prefix(tag).map(str::to_string))
                    .collect()
            };
            let shell_one = |tag: &str| shell_rows(tag).into_iter().next().unwrap_or_default();
            let Some(root) = lines
                .iter()
                .find_map(|l| l.strip_prefix("J\t"))
                .and_then(|j| json::parse(j).ok())
            else {
                if *plain {
                    bad.push(format!("{name}: a plain file has no JSON"));
                }
                continue;
            };
            let mut doubt = Vec::new();
            match repo_names(&root) {
                Some(names) if names != shell_rows("N\t") => bad.push(format!(
                    "{name}: names {names:?} vs shell {:?}",
                    shell_rows("N\t")
                )),
                Some(_) => {}
                None => doubt.push("names".to_string()),
            }
            for (key, tag) in [("user", "U\t"), ("ssh_host", "H\t")] {
                match github_text(&root, key) {
                    Some(v) if v != shell_one(tag) => bad.push(format!(
                        "{name}: github {key} {v:?} vs shell {:?}",
                        shell_one(tag)
                    )),
                    Some(_) => {}
                    None => doubt.push(format!("github {key}")),
                }
            }
            for r in probes {
                for k in ["url", "forge", "host"] {
                    let shell = shell_rows(&format!("G\t{r}\t{k}\t"))
                        .into_iter()
                        .next()
                        .unwrap_or_default();
                    match repo_text(&root, r, k) {
                        Some(v) if v != shell => {
                            bad.push(format!("{name}: {r} {k} {v:?} vs shell {shell:?}"))
                        }
                        Some(_) => {}
                        None => doubt.push(format!("{r} {k}")),
                    }
                }
                let shell = shell_rows(&format!("A\t{r}\t"));
                match pr_authors(&root, r) {
                    Some(a) if a != shell => {
                        bad.push(format!("{name}: authors of {r} {a:?} vs shell {shell:?}"))
                    }
                    Some(_) => {}
                    None => doubt.push(format!("authors of {r}")),
                }
            }
            if *plain && !doubt.is_empty() {
                bad.push(format!(
                    "{name}: a plain file doubted: {}",
                    doubt.join(", ")
                ));
            }
        }
        let _ = std::fs::remove_dir_all(&base);
        assert!(bad.is_empty(), "{}", bad.join("\n"));
    }

    /// A plain policy asks the bridge nothing: the solo look's extra-reviewer answer comes from the JSON.
    #[test]
    fn a_plain_policy_is_not_asked_of_the_bridge() {
        let (mut t, root) = stub_tick(
            "wsy-extras",
            "review_extra_entries() { echo e >> \"$L\"; echo '[]'; }",
        );
        let ws = root.join("ws");
        std::fs::create_dir_all(&ws).unwrap();
        std::fs::write(
            ws.join("workspace.yaml"),
            r#"{"repos":[{"name":"widget"}]}"#,
        )
        .unwrap();
        let d = ws.display().to_string();
        assert!(answered(crate::steps::solo::extras_empty(
            &mut t, &d, "widget"
        )));
        assert_eq!(logged(&root, 'e'), 0);
        std::fs::write(ws.join("workspace.yaml"), r#"{"review":{"bogus":1}}"#).unwrap();
        assert!(
            answered(crate::steps::solo::extras_empty(&mut t, &d, "widget")),
            "the bridge's own answer"
        );
        assert_eq!(
            logged(&root, 'e'),
            1,
            "an odd policy is asked of the bridge"
        );
        t.b.close();
        std::fs::remove_dir_all(root).unwrap();
    }
}
