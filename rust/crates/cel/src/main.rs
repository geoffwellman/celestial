//! `cel`: every user-side job, chosen by its first argument. `bin/cel` (bash)
//! hands a subcommand here only once it is listed in `lib/rt.sh`; the units
//! run their jobs (`sandbox-proxy`, `sandbox-lifecycle`, `disk <mode>`)
//! directly.

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let code = match args.first().map(String::as_str) {
        Some("sandbox") => cel_sandbox::cli::main(&args[1..]),
        Some("sandbox-lifecycle") => cel_sandbox::lifecycle::main(&args[1..]),
        Some("sandbox-proxy") => cel_proxy::main(&args[1..]),
        Some("disk") => cel_disk::main(&args[1..]),
        _ => cel_format::version::main("cel", &args),
    };
    std::process::exit(code);
}
