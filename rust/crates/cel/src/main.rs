//! `cel`: every user-side job, chosen by its first argument. `bin/cel` (bash)
//! hands a subcommand here only once it is listed in `lib/rt.sh`; in R0 only
//! `version` exists.

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    std::process::exit(cel_format::version::main("cel", &args));
}
