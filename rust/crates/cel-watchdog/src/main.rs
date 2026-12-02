//! `cel-watchdog`: root's watchdog tick (R4). In R0 it only reports its version.

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    std::process::exit(cel_format::version::main("cel-watchdog", &args));
}
