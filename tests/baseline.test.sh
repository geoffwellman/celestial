# shellcheck shell=bash
# tools/baseline/measure.sh: the same measures before and after every phase of
# the Rust move. Run here for seconds, against a throwaway repo, into a
# throwaway folder: it must write one well-formed file and change nothing else.
source "$CEL_ROOT/lib/common.sh"

test_baseline_writes_one_file_with_every_component() {
  local T out f
  T="$(mktemp -d)"
  git init -q -b main "$T/repo"
  git -C "$T/repo" config user.email t@example.com
  git -C "$T/repo" config user.name tester
  mkdir -p "$T/repo/rust/crates/cel-gc/src"
  printf 'a\n' >"$T/repo/rust/crates/cel-gc/src/lib.rs"; git -C "$T/repo" add -A; git -C "$T/repo" commit -qm 'gc: quoting of a path with spaces'
  printf 'b\n' >>"$T/repo/rust/crates/cel-gc/src/lib.rs"; git -C "$T/repo" commit -qam 'gc: keep a reviewer whose PR is open'
  out="$("$CEL_ROOT/tools/baseline/measure.sh" --window 1 --interval 0.2 --sample-every 0.5 --repo "$T/repo" --out-dir "$T/out")" \
    || { echo "measure.sh failed: $out"; rm -rf "$T"; return 1; }
  f="$T/out/$(date +%F)-$(git -C "$T/repo" rev-parse --short=7 HEAD).json"
  assert_eq "$out" "$f" || { rm -rf "$T"; return 1; }
  jq -e '
    .schema == 1 and (.window_seconds >= 1) and (.box_forks_in_window | type == "number")
    and (.components | keys == ["disk_controller","gc","idle_mail_checker","inbox_watchers","sandbox_units","steward"])
    and all(.components[]; (.pss_kib.mean | type == "number") and (.processes_started | type == "number")
                           and (.cpu_seconds | type == "number") and .steward_steps == null)
    and .components.gc.fixes_30d.commits == 2
    and .components.gc.fixes_30d.language_bug == 1
    and .components.gc.fixes_30d.rule_change == 1' "$f" >/dev/null \
    || { cat "$f"; rm -rf "$T"; return 1; }
  assert_eq "$(ls "$T/out")" "$(basename "$f")" || { rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$T/repo" status --porcelain)" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
