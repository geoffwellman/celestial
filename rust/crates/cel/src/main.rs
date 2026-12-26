//! `cel`: every user-side job, chosen by its first argument. `bin/cel` (bash)
//! hands a subcommand here only once it is listed in `lib/rt.sh`; the units
//! run their jobs (`sandbox-proxy`, `sandbox-lifecycle`, `a2a-serve`,
//! `disk <mode>`) directly.

fn main() {
    // lossy, as jq's --arg reads a byte string that is not UTF-8
    let args: Vec<String> = std::env::args_os()
        .skip(1)
        .map(|a| a.to_string_lossy().into_owned())
        .collect();
    // mail is kept where each workspace's holder says: the store once a switch
    // has put it in charge, the files until then (cel-store's holder)
    cel_format::mailboxes::keep(cel_store::mixed::open);
    let code = match args.first().map(String::as_str) {
        Some("inbox") => cel_inbox::main(&args[1..]),
        Some("a2a") => cel_a2a::main(&args[1..]),
        Some("a2a-serve") => cel_a2a::serve_main(&args[1..]),
        Some("pipeline") => cel_pipeline::cli::main(&args[1..]),
        Some("shared") => cel_pipeline::shared::main(&args[1..]),
        Some("sandbox") => cel_sandbox::cli::main(&args[1..]),
        Some("sandbox-lifecycle") => cel_sandbox::lifecycle::main(&args[1..]),
        Some("sandbox-proxy") => cel_proxy::main(&args[1..]),
        Some("disk") => cel_disk::main(&args[1..]),
        Some("gc") => cel_gc::main(&args[1..]),
        Some("steward") => cel_steward::main(&args[1..]),
        Some("gateway-door") => cel_gateway_door::main(&args[1..]),
        Some("processes-started") => cel_proc::started::main(&args[1..]),
        Some("process-owner") => cel_proc::started::owner_cmd(&args[1..]),
        Some("store") => cel_store::main(&args[1..]),
        _ => cel_format::version::main("cel", &args),
    };
    std::process::exit(code);
}
