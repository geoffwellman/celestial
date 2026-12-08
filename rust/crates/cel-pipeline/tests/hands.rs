//! The host's hands ([`cel_pipeline::Host`]) and the tick's time: whether
//! a one-time agent is gone is asked every tick of every running one-time
//! step, through a listing (the roster, a sandbox provider) that can be
//! slow - so it is read for a few seconds at most, never past what is left
//! of the tick, and not at all once the tick's time is spent. Against a
//! stand-in `lib/pipeline.sh` whose listing is as slow as the test says.

use std::path::Path;
use std::time::{Duration, Instant};

use cel_pipeline::steps::{Hands, StepKey};
use cel_pipeline::Host;

/// A stand-in `lib/pipeline.sh`: each ask is noted in `asked`, and the
/// answer - gone - comes after half a minute while `slow` is there.
const LIB: &str = r#"pipeline_agent_gone() {
  echo asked >>"$CEL_ROOT/asked"
  [ ! -e "$CEL_ROOT/slow" ] || sleep 30
  echo "it has no sandbox any more"
}
"#;

fn asked(root: &Path) -> usize {
    std::fs::read_to_string(root.join("asked")).map_or(0, |t| t.lines().count())
}

#[test]
fn whether_an_agent_is_gone_is_read_inside_the_ticks_time_however_slow_the_listing() {
    let root = std::env::temp_dir().join(format!("cel-hands-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join("lib")).unwrap();
    std::fs::write(root.join("lib/pipeline.sh"), LIB).unwrap();
    // the one test of this file: nothing else reads the environment
    std::env::set_var("CEL_ROOT", &root);
    let k = StepKey {
        product: "widget".into(),
        run: "a1b2c3d4".into(),
        step: "build".into(),
        round: 1,
        agent: "widget-a1b2-build-r1".into(),
        sandbox: Some("fake".into()),
    };
    let tick = |left: Duration| Host::new(&root).until(Instant::now() + left);

    // a listing that answers is taken
    let mut hands = tick(Duration::from_secs(20));
    assert_eq!(
        hands.gone(&k).as_deref(),
        Some("it has no sandbox any more")
    );
    assert_eq!(asked(&root), 1);

    // one that hangs is stopped well inside the tick's 20 seconds, and
    // says nothing: the step stays running, and it is read again next tick
    std::fs::write(root.join("slow"), "").unwrap();
    let began = Instant::now();
    assert_eq!(hands.gone(&k), None);
    let took = began.elapsed();
    assert!(
        took >= Duration::from_secs(4) && took < Duration::from_secs(12),
        "a slow listing held the tick {took:?}"
    );
    assert_eq!(asked(&root), 2);

    // with less of the tick left, it is stopped inside what is left
    let mut hands = tick(Duration::from_millis(2500));
    let began = Instant::now();
    assert_eq!(hands.gone(&k), None);
    let took = began.elapsed();
    assert!(
        took < Duration::from_secs(4),
        "it ran {took:?} past the tick's time"
    );
    assert_eq!(asked(&root), 3);

    // and once the tick's time is spent it is not asked at all, whatever
    // it would have said
    std::fs::remove_file(root.join("slow")).unwrap();
    let mut hands = tick(Duration::ZERO);
    assert_eq!(hands.gone(&k), None);
    assert_eq!(asked(&root), 3, "asked with the tick's time spent");

    let _ = std::fs::remove_dir_all(&root);
}
