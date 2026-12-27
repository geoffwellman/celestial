//! `quota` (was lib/steward.sh `_steward_quota` and `_steward_provider_used`).
//!
//! PROVIDER CREDIT, checked every tick and named when it is gone. Delegation
//! vetoes an exhausted provider; this makes the balance visible before
//! someone attempts another delegation. Keys come from each workspace's env,
//! so a provider is checked once per workspace that can reach it; the
//! balance is cached (lib/quota.sh), so this is cheap.
//!
//! Through the bridge, because the rules live in other bash: the registry,
//! the manifest's providers (`_yqr`, `provider_balance`, `provider_get`), the
//! balance and the veto (`quota_remaining`, `quota_vetoed`), the account key
//! (`_quota_key`), the workspace's effective profiles (`_ws_effective_json`)
//! and which provider a model routes to (`profile_provider`).

use super::{split_words, Step};
use crate::say::{err, warn};
use crate::state::{num, window};
use crate::{End, Tick};
use cel_format::json::{self, Value};
use sha2::{Digest, Sha256};

pub(crate) fn run(t: &mut Tick) -> End {
    match sweep(t) {
        Ok(()) | Err(End::Ok) => End::Ok,
        Err(e) => e,
    }
}

/// `printf '%.2f' "$r"`.
fn money(r: &str) -> String {
    format!("{:.2}", num(r))
}

fn sweep(t: &mut Tick) -> Step<()> {
    let manifest =
        t.b.get("CEL_MANIFEST")
            .map_err(|e| End::Fail(crate::died(e)))?;
    let mut seen: Vec<String> = Vec::new();
    // The manifest's providers are the same for every workspace: asked once a pass, at the first workspace that has a path.
    let mut providers: Option<Vec<String>> = None;
    for ws in t.registry_names()? {
        let Some(wsdir) = t.registry_path(&ws)? else {
            continue;
        };
        let names = match &providers {
            Some(kept) => kept.clone(),
            None => {
                let listed = t.ask_quiet(&[
                    "_yqr",
                    "-r",
                    ".providers | to_entries[] | select(.value.balance != null) | .key",
                    &manifest,
                ])?;
                // a read that failed is asked again at the next workspace, never kept
                let names = split_words(&listed.out);
                if listed.ok() {
                    providers = Some(names.clone());
                }
                names
            }
        };
        for p in names {
            // r="$(quota_remaining "$p" "$wsdir" 2>/dev/null || printf unknown)"
            let q = t.ask_quiet(&["quota_remaining", &p, &wsdir])?;
            let r = if q.ok() {
                q.out
            } else {
                format!("{}unknown", q.out)
            };
            if r == "unknown" {
                continue;
            }
            // A dry account nobody routes to vetoes nothing: having its key in
            // the environment is not a route.
            if !provider_used(t, &wsdir, &p)? {
                t.inbox.clear(
                    &ws,
                    &format!("quota-dry-{p}"),
                    &format!("{p} is dry but no profile in {ws} routes to it - nothing is vetoed"),
                    "root",
                );
                continue;
            }
            // two workspaces on the same key are one account: said once a tick
            let key = t.ask(&["_quota_key", &p, &wsdir])?;
            if !key.ok() {
                return Err(End::Fail(key.status));
            }
            let fp: String = hex(&Sha256::digest(key.out.as_bytes()))[..12].to_string();
            let tag = format!("{p}.{fp}");
            if seen.contains(&tag) {
                continue;
            }
            seen.push(tag);
            let floor = t.ask(&["provider_balance", &p, "floor"])?;
            if !floor.ok() {
                return Err(End::Fail(floor.status));
            }
            let floor = floor.out;
            if t.ok(&["quota_vetoed", &p, &r])? {
                let unit = t.ask(&["provider_balance", &p, "unit"])?.out;
                let console = t.ask(&["provider_get", &p, "console"])?.out;
                err(&format!(
                    "{ws}: {p} has {} {unit} left (floor {floor}) - workers routed there are VETOED until it is topped up: {console}",
                    money(&r)
                ));
                if t.state.due(&format!("quota-dry-{ws}-{p}"), window()) {
                    t.inbox.raise(
                        &ws,
                        &format!("quota-dry-{p}"),
                        "blocked",
                        &format!(
                            "steward: {p} credit is {} (floor {floor}). Profiles routed there are vetoed; delegations on them will refuse. Top up or repoint the profile.",
                            money(&r)
                        ),
                    );
                }
            } else {
                // Back above the floor: the blocker the steward raised is no
                // longer true, so it comes down.
                t.inbox.clear(
                    &ws,
                    &format!("quota-dry-{p}"),
                    &format!(
                        "{p} credit is {} (floor {floor}) - back above the floor, routes to it are live again",
                        money(&r)
                    ),
                    "root",
                );
                if num(&r) < 3.0 * num(&floor) {
                    let unit = t.ask(&["provider_balance", &p, "unit"])?.out;
                    warn(&format!(
                        "{ws}: {p} is down to {} {unit} (floor {floor}) - running low",
                        money(&r)
                    ));
                }
            }
        }
    }
    Ok(())
}

/// Does any profile in the workspace route to this provider? profiles (and
/// the old worker_profiles key, read for one release) and the review profile
/// are the routes; role_profiles only name them.
fn provider_used(t: &mut Tick, wsdir: &str, p: &str) -> Step<bool> {
    let Some(path) = t.get(&["_ws_effective_json", wsdir])? else {
        return Ok(false);
    };
    // jq -r '[(((.worker_profiles // {}) + (.profiles // {})) | .[]? | .model // empty),
    //         (.review.model // empty)] | .[]', word-split
    let Some(doc) = std::fs::read_to_string(&path)
        .ok()
        .and_then(|s| json::parse(&s).ok())
    else {
        return Ok(false);
    };
    let mut models: Vec<Value> = Vec::new();
    for key in ["worker_profiles", "profiles"] {
        match doc.get(key).filter(|v| v.truthy()) {
            Some(Value::Obj(o)) => models.extend(o.iter().filter_map(|(_, v)| model_of(v))),
            Some(Value::Arr(a)) => models.extend(a.iter().filter_map(model_of)),
            _ => {}
        }
    }
    // `.review.model` on a review that is not an object fails the whole jq
    match doc.get("review") {
        None | Some(Value::Null) => {}
        Some(r @ Value::Obj(_)) => models.extend(model_of(r)),
        Some(_) => return Ok(false),
    }
    for m in models.iter().flat_map(|m| split_words(&m.interp())) {
        let r = t.ask_quiet(&["profile_provider", &m])?;
        if r.out == p {
            return Ok(true);
        }
    }
    Ok(false)
}

/// `.model // empty`.
fn model_of(v: &Value) -> Option<Value> {
    v.get("model").filter(|m| m.truthy()).cloned()
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}
