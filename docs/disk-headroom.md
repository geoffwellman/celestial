# Recurring disk headroom controller

`~/.local/share/cel/bin/current/cel disk <monitor|release-drain|drain|retire>` (the Rust controller, `rust/crates/cel-disk`) runs existing owner-approved handlers in order: producer release drain, ordinary manifest drain, preservation retirement, then the safe Docker-only sweep. It orchestrates existing deletion handlers; it does not infer new cleanup grants. The target is **20 GiB available to this user on `/`**, measured with `statvfs.f_bavail * f_frsize`, not root-reserved free blocks.

The controller is not a capacity promise. A full recovery/monitor pass stops before the next handler once available space reaches 20 GiB. If the target cannot be reached, durable status reports the remaining byte deficit. The explicit daily preservation-retirement trigger is preventive maintenance: it may run while the floor is already met so the helper has room to archive safely. Sessions, media, evidence, databases, unpublished gate runs, tracing files and rollback prerequisites never become eligible merely because the disk is low.

## Bounds and serialization

- A nonblocking `flock` at `~/.local/state/cel-disk-headroom/lock` spans each pass, including diagnostics and confirmed message enqueue. Competing invocations exit **75**, not threshold success. Handler subprocesses inherit the descriptor; the parent closes rather than explicitly unlocking it.
- A pass has a 2,400-second monotonic command deadline. **The last 120 seconds are reserved before every handler child dispatch**, including Docker capability lookup and mutation. Individual handlers receive at most 650 seconds, capped by that earlier work deadline. Timed-out process groups are killed; reaping gets at most five additional seconds, inside the control-plane reserve. Diagnostics need at most two 15-second commands; each notification has a 30-second bound. Installed `TimeoutStartSec=2460` and `KillMode=control-group` provide an independent outer service bound.
- Work that cannot be dispatched before the work deadline gets an explicit `skipped` producer status and next retry. A timeout is incomplete work, not proof that approved reclaim was exhausted. The remaining control-plane time stays available for diagnostics, lane messages and emergency escalation.
- `cel-disk-monitor.service` becomes the controller entry point through a drop-in. Its existing timer remains the recurring scheduler; no new timer is created. Existing release/ordinary/retire service entry points use the same controller lock. Release, ordinary and Docker single-handler triggers skip dispatch when already at the floor. The explicit `handler preservation-retire` daily trigger still dispatches above the floor through the same reviewed adapter, timeout and helper guards. Healthy full monitor passes never dispatch reclaim. Standalone scripts and timers remain intact.
- Managed services set `SuccessExitStatus=75`: expected overlap does not mark systemd failed, but the controller still prints the contention reason and returns 75. This means **another pass owns the lock**, not that the floor was reached. Read `status.json` for the owning pass's actual result. Other failure/deficit exit codes remain non-successful.
- Direct standalone-script invocation bypasses the controller lock. Use the services, or `~/.local/share/cel/bin/current/cel disk <mode>`, not the original binaries directly. `~/.local/share/cel/bin/current/cel disk` is run by path: `bin/cel` does not hand it over (it is not in `lib/rt.sh`).
- Serialization is not global: the six-hour steward Docker sweep and this controller's Docker-only consumer share the separate Docker image lock; steward cache/“ours” sweeps remain independent. Deltas therefore remain observed windows, not exclusive reclaim attribution.

## Explicit reviewed adapter gates

The owner-controlled regular file `~/.config/cel/disk-headroom.json` has schema version 1. Group/world-writable files and unknown configuration keys/versions are refused. The configuration holds explicitly supplied review pins; nothing treats current installed bytes as automatic approval.

```json
{
  "version": 1,
  "cel": "<HOME>/.local/lib/cel-disk-headroom/approved-runtime/<digest>/bin/cel",
  "cel_sha256": "<reviewed executable SHA256>",
  "docker_runtime_sha256": "<reviewed maintenance CLI runtime digest>",
  "release_queue_issuer": "<exact reviewed producer identity>",
  "follow_main_issuer": "<optional exact reviewed follow-main identity>",
  "handler_sha256": {
    "release-drain": "<reviewed SHA256>",
    "ordinary-drain": "<reviewed SHA256>",
    "preservation-retire": "<reviewed SHA256>"
  },
  "retire_notification_version": 1,
  "docker_opt_in": false
}
```

`release_queue_issuer` is required, nonempty operator configuration. Parent supplies the exact existing producer identity privately in the configuration; no producer name is embedded in public source or fixtures, and the identity is never inferred from the queue itself. Missing configuration is a real failure. A queue whose issuer differs from the configured string (including case differences) is rejected, preserving exact issuer acceptance rather than widening it.

`follow_main_issuer` is optional and independent of the release queue identity. Without it, old version-1 configurations continue working and follow-main remains `missing-adapter`. The owner may add the reviewed private identity to the configuration; no private identity is embedded in source or fixtures, and the manifest cannot select its own trust identity. A present null, empty, whitespace-only, non-string, control-character-containing or over-256-character value fails configuration loading before handlers dispatch. Omit the option when not configured; nothing infers it from the producer.

The follow-main observer reads only `~/.cache/slot-builder-iso/follow-main-manifest.json` (at most 64 KiB), through owner-owned nonsymlink directories and a nonsymlink regular file. Producer authority files, including this manifest and controller configuration, still refuse every group/world-write bit. Read-only Git pointer/HEAD metadata may be group-writable only when its UID is the current user and its GID is that user's primary group; world-write, foreign ownership, other group-writable metadata and symlinks remain blocked. Ordinary owner-owned group-writable source directories remain compatible. Every bounded file read checks stable inode/device, owner/group, mode, link count, size and modification/change timestamps before/after reading and against the final directory entry; concurrent replacement or mutation blocks observation. Git permissions are never changed to make observation succeed. Exact namespaces and detached-HEAD bindings remain mandatory, and observed metadata grants nothing: any separate preservation consumer must recheck its own eligibility/authority. It accepts integer schema version 1, the exact configured issuer, and an explicit UTC ISO timestamp no older than 600 seconds (at most 60 seconds of future clock skew). Duplicate JSON keys, unknown/missing fields, duplicate retained refs/candidates and malformed/stale facts are `blocked`, never successful observations. A configured but absent manifest is also `blocked`; omission of the configuration remains `missing-adapter`.

Live and optional rollback refs pair a direct `~/code/slot-studio-wt/local-<12-or-40-lowercase-hex>` worktree with its matching `slot-studio-local/media-executor:<hex>` image. Base retention requires `slot-studio-media-executor-base:local` and `cel.keep=true`. Up to 256 unique candidate entries must carry matching full 40-character lowercase hexadecimal HEADs. Each candidate's small `.git` pointer must name linked-worktree metadata directly beneath `~/code/slot-studio/.git/worktrees`; its detached `HEAD` must match. These bounded file reads never invoke Git or repair/acquire its metadata locks. Missing, symbolic, mismatched or unsafe metadata blocks the observation; it is not interpreted as producer closure. The optional legacy `retired_this_pass` field is accepted only as an empty list.

Successful status records `live`, `rollback`, `base`, `candidate_count`, `generated_at` and `publication_age_seconds`, explicitly with `authorization=none` and `source_controlled_deletion_disabled=true`. The latter describes this read-only integration of the nondeleting producer, not an independently verified producer-code capability or a deletion instruction. Candidate paths never become a drain manifest, retention override or cleanup grant. This observer does not replace the producer, private handler, existing Docker pins/protections or a preservation eligibility check.

An optional `tracing_policy` object has exactly `mode`, `uncapped_opt_in` and `source_sha`. Accepted modes are `disabled`, `enabled`, `unknown`; opt-in values are `rejected`, `allowed`, `unknown`; the source revision must be 40 lowercase hexadecimal characters and match a fresh bounded read of the detached Git HEAD of `live.worktree` (including its hexadecimal worktree/image suffix). Missing, mismatched or unsafe live metadata blocks the publication. Only `{"mode":"disabled","uncapped_opt_in":"rejected","source_sha":"<actual live detached HEAD>"}` produces Miniflare status `disabled-by-source-policy`. The producer must publish that assertion only after proving the rejection guard on its running source revision, not merely because a PR merged. Default-off tracing that still allows an uncapped opt-in must not claim `rejected`. The controller verifies revision identity and reports the issuer's policy assertion; it does not inspect running processes, probe the kernel or execute producer code to independently prove runtime prevention.

Absent policy remains `missing-adapter`. Enabled/unknown tracing, allowed/unknown uncapped opt-in, or an untrusted/stale publication is `blocked`, never capped or bounded-enabled. Malformed policy metadata invalidates the follow-main publication. Trusted tracing status includes the exact policy, revision, publication time/age and observation timestamp, with `authorization=none`, `database_deletion_authorized=false` and `bounded_enabled_tracing=false`. Source-disabled tracing is prevention, **not** an enabled mode with bounded storage and **not** permission to delete any existing database or tracing file. No stale policy survives a later missing/invalid publication.

The existing handlers are fixed at `~/.local/bin/cel-disk-{release-drain,drain,retire}`. Missing or changed pins/executables are real failed statuses, never no-op success. Standalone smoke hooks, including a lowered retirement free-space reserve or after-copy shell command, are stripped from production adapter environments. Handler eligibility, observer, manifest and preservation guards remain authoritative. Exceptions such as a missing `cel` configuration finish the phase as failed instead of leaving durable `running` intent behind.

Retirement additionally requires notification protocol version 1. The pinned handler must honor `CEL_RETIRE_NOTIFY_RECIPIENT=celestial-disk-cleanup`, preserve original-recipient delivery debt, and confirm enqueue. Setting the flag attests to the reviewed pinned capability, not guessed feature support. Its minimum post-copy 20 GiB reserve remains unchanged and can keep candidates while space is low. The daily single-handler preservation trigger therefore runs proactively even when the floor is met; this permits independent-copy/archive work only when the helper's reserve and other eligibility guards allow it. It does not lower that reserve, widen eligibility, bypass reviewed pins or enable root notifications. As with other single-handler triggers, no Docker/producer diagnostic probes are duplicated.

Docker requires both explicit `docker_opt_in=true` and live `cel box docker-safety` capability JSON with integer `version=1`, `keep_label=cel.keep=true`, and an absolute `lock_file`. The **callee** acquires that lock; the controller validates the declared protocol but does not double-acquire it. Only `cel box sweep-docker` follows; there is no fallback to general box sweep, image/container/volume prune or a sourced internal function.

With `docker_opt_in=false`, the Docker phase is deliberately blocked/unattempted: the pass exits 1 and reports routine work to the lane. Consequently **normal root capacity escalation is deferred while available space is at least 1 GiB but below 20 GiB**, because not every configured handler completed. Emergency escalation below 1 GiB remains independent. Parent deployment enables Docker only after verifying safety-v1 and its reviewed runtime pin.

The approved-runtime packet is an independent copy of the reviewed `bin/cel` and sorted `lib/*.sh` dependency packet into a digest-addressed `approved-runtime` directory owned by this maintenance application. Its configuration points to that packet, not the mutable general CLI checkout. Both executable and runtime review pins are required even with Docker opted out, because notifications also need the reviewed libraries. The existing `--docker-runtime-sha256` option supplies this complete packet digest. An existing packet with different bytes, ownership or modes is refused; unchanged packets are reused rather than copied into every transaction backup.

Snapshot capability and mutation calls explicitly set `CEL_ROOT` to their private disposable copy; notification calls bind it to the installed approved packet. An inherited `CEL_ROOT` cannot redirect either operation. A routine `cel update`, including an unrelated shell-library change, cannot invalidate or substitute this maintenance dependency. Intentionally upgrading maintenance code requires another reviewed installer transaction. The packet is a limited-purpose dependency for the tested box/inbox operations, not a second general-purpose CLI installation.

Before Docker actions, the controller verifies the packet digest and independently copies it into a private disposable runtime. Capability and mutation execute from that same snapshot, so even a concurrent application redeployment cannot swap the callee between those steps. The digest binds relative paths, lengths and content; temporary copies are removed after the phase. Missing dependencies fail closed. This does not replace the separate producer image-publication lock or authorize a global Docker prune.

## Durable observability and notifications

`~/.local/state/cel-disk-headroom/status.json` is atomically replaced with fsync; `receipts.jsonl` is append-only with fsync. Running intent precedes dispatch. Each attempted handler records available bytes immediately before/after, bounded output, exit/status, blocker age and next retry. Deltas are **observed filesystem-window changes**, not exclusive reclaimed bytes: concurrent writers, hardlinks and receipt/state writes also affect availability. Exit zero while preserving every candidate does not imply recovery.

Every full monitor pass refreshes known producer facts and bounded `docker system df --format '{{json .}}'` / `docker ps -a --size --format '{{json .}}'` observations once, including already-healthy and recovered passes. Observation runs after handler dispatches, inside the reserved control-plane budget and before any deficit notifications. Each Docker command gets at most 15 seconds and retains 64 KiB output. Single-handler timer triggers do not duplicate these probes. No `du` traversal is performed. Missing/blocked producer adapters and failed/timed-out Docker commands remain explicit, timestamped observations, not estimated zero totals or successful telemetry. A healthy pass sends no notifications; observation failures do not change measured headroom or imply cleanup failure/success.

| Producer/class | Interface and limit |
| --- | --- |
| Gate runs | Queue issuer/version/timestamp/age, entry and held counts plus release-drain result. Only published dependency targets, not whole-run closure. Missing/invalid/stale queues remain explicit blockers. |
| Ordinary runs | Existing manifest handler; no expansion to run-owned roots. |
| Stale worktrees/previews | Preservation-retire handler result; age, observer, independent-copy and minimum-free guards remain authoritative. |
| Follow-main/executor images | Optional exact-issuer, owned, bounded, fresh version-1 manifest observation with live/rollback/base retention refs and metadata-checked candidate count. Status only; source-controlled deletion disabled, no candidate grants. Missing configuration or invalid publications remain explicit blockers. |
| Miniflare tracing | Optional fresh issuer-bound source policy can report `disabled-by-source-policy` only for disabled tracing with uncapped opt-in rejected at the named running source revision. Missing policy remains missing; enabled/unknown/untrusted policy is blocked. Metadata only, never bounded-enabled tracing or a database deletion grant. |

Routine maintenance and failures go to `celestial-disk-cleanup` using the native inbox `status` category; owner-required root decisions use `escalation`. The controller does not invent an `info` inbox category. There is a 30-minute confirmed-enqueue dedupe. Failed/ambiguous enqueue creates durable debt with `next_retry`; **no resend occurs before that time**, even if another timer invokes a pass sooner. At or after the due boundary, a later controller pass retries. Exit zero plus `queued for RECIPIENT in plane` is required. Enqueue acknowledgment is not an owner answer or a new cleanup grant.

Normal root capacity decisions are emitted only after all configured approved handlers complete successfully and the floor remains unmet. Failed, blocked, deadline-skipped or timed-out work is reported to the lane and deferred, never presented to root as exhausted reclaim; `root_capacity_decision_deferred` makes this explicit. One normal decision is acknowledged/deduplicated per below-target episode. An emergency below 1 GiB is an independent explicit decision even during an incomplete pass; its message says maintenance is incomplete, rather than claiming exhaustion, and is reminded at most daily. Recovery clears the episode. Routine disk-level warnings and no-change reports are not duplicated to root.

Exit codes: 0 target reached or successful serialized single-handler trigger; 1 handler/deadline/config failure; 2 measurable deficit after completed handlers; 3 notification debt; 75 contention. The systemd overlap exception above does not change these controller meanings.

## The timers and their drop-ins

The four timers keep their names and schedules; only what their services run changes. `cel setup` (`install_disk_units` in `lib/install.sh`, after the runtime is built) writes one drop-in per service, `~/.config/systemd/user/cel-disk-<name>.service.d/50-headroom.conf`:

| Timer | `ExecStart` |
| --- | --- |
| `cel-disk-monitor` | `%h/.local/share/cel/bin/current/cel disk monitor` (the full pass) |
| `cel-disk-release-drain` | `%h/.local/share/cel/bin/current/cel disk release-drain` |
| `cel-disk-drain` | `%h/.local/share/cel/bin/current/cel disk drain` (handler `ordinary-drain`) |
| `cel-disk-retire` | `%h/.local/share/cel/bin/current/cel disk retire` (handler `preservation-retire`) |

Each drop-in also sets `TimeoutStartSec=2460`, `KillMode=control-group`, `SuccessExitStatus=75`, `UMask=0077` and PATH. Nothing is started, stopped, enabled or disabled; the next tick runs the new command. A box without the units, or without a built runtime, is left alone. The writer refuses, changing nothing, while a pass holds the controller lock, when a `50-headroom.conf` is not one it (or the retired Python installer) wrote, or when a later local or manager-loaded drop-in sets `ExecStart`. A failed write or `daemon-reload` restores every replaced drop-in, modes included, and reloads again; if that rollback fails it names the backup folder and the timers should be stopped until restored.

Rollback to the Python controller: remove the four `50-headroom.conf` drop-ins and daemon-reload (the standalone scripts return), or restore the old ones. A runtime rolled back to a commit before `~/.local/share/cel/bin/current/cel disk` existed cannot run the timers; rerun `cel setup` after rolling forward.

## Configuration and the approved runtime packet

The configuration file and the approved-runtime packet are unchanged and read exactly as before; the Python installer that wrote them is retired. Re-pinning is an owner step: copy the reviewed `bin/cel` and `lib/*.sh` into a new `~/.local/lib/cel-disk-headroom/approved-runtime/<digest>/` (`bin/cel` 0700, libraries 0600), print its digests with `~/.local/share/cel/bin/current/cel disk describe-cel <that bin/cel>` (read only; prints `cel`, `cel_sha256`, `docker_runtime_sha256`), and edit `~/.config/cel/disk-headroom.json` (owner-only, mode 0600) to the reviewed values.

## Isolated verification

`cargo test -p cel-disk` (part of `bash tests/run.sh`) runs the controller against real fixture children in a private fake HOME: thresholds, partial failures, per-handler and whole-pass bounds, last-phase notification reserve, skipped-phase root deferral, emergency routing, lock overlap, idempotence, exact retry boundaries, missing/changed adapters, frozen CLI execution, sourced-library drift, follow-main and tracing-policy validation, and delivery through this checkout's real inbox and box libraries. `tests/disk.test.sh` drives the built `~/.local/share/cel/bin/current/cel disk` from outside and the drop-in writer against a stub `systemctl`.
