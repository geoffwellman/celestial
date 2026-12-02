//! `cel-agent`: the inbox and sessions subset of `cel`, installed as `bin/cel`
//! inside a sandbox (R3). In R0 it only reports its version.

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    std::process::exit(cel_format::version::main("cel-agent", &args));
}
