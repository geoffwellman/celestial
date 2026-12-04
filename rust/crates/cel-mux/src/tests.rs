use super::*;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;
use tokio::io::{duplex, split, DuplexStream};

const PIPE: usize = 64 * 1024;
const SOON: Duration = Duration::from_secs(5);

/// An opener and an acceptor joined by a cable; aborting the cable drops
/// the link under both.
fn pair() -> (Opener, Acceptor, tokio::task::JoinHandle<()>) {
    joined(None)
}

/// [`pair`], the acceptor watching liveness (`every`, `dead`) when given.
fn joined(live: Option<(Duration, Duration)>) -> (Opener, Acceptor, tokio::task::JoinHandle<()>) {
    let (o_link, c1) = duplex(PIPE);
    let (a_link, c2) = duplex(PIPE);
    let (r, w) = split(o_link);
    let opener = Opener::new(r, w);
    let (r, w) = split(a_link);
    let acceptor = match live {
        Some((every, dead)) => Acceptor::with_liveness(r, w, every, dead),
        None => Acceptor::new(r, w),
    };
    let cable = tokio::spawn(async move {
        let (mut a, mut b) = (c1, c2);
        let _ = tokio::io::copy_bidirectional(&mut a, &mut b).await;
    });
    (opener, acceptor, cable)
}

/// A connection through the opener: the client's end.
async fn connect(o: &Opener) -> DuplexStream {
    let (client, ours) = duplex(PIPE);
    o.open(ours).await.unwrap();
    client
}

/// The next stream at the acceptor, piped to a connection: the server's end.
async fn serve(a: &Acceptor) -> DuplexStream {
    let inc = tokio::time::timeout(SOON, a.accept())
        .await
        .unwrap()
        .unwrap();
    let (server, ours) = duplex(PIPE);
    inc.pipe(ours);
    server
}

/// Every stream the acceptor gets echoed back, then half-closed.
fn echo(a: Acceptor) {
    tokio::spawn(async move {
        while let Some(inc) = a.accept().await {
            let (server, ours) = duplex(PIPE);
            inc.pipe(ours);
            tokio::spawn(async move {
                let (mut r, mut w) = split(server);
                let _ = tokio::io::copy(&mut r, &mut w).await;
                let _ = w.shutdown().await;
            });
        }
    });
}

fn body(len: usize, seed: u32) -> Vec<u8> {
    // xorshift: different bytes per stream, every byte value present
    let mut x = seed.wrapping_mul(2_654_435_761) | 1;
    (0..len)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            x as u8
        })
        .collect()
}

async fn read_all(c: &mut DuplexStream) -> Vec<u8> {
    let mut v = Vec::new();
    tokio::time::timeout(SOON, c.read_to_end(&mut v))
        .await
        .unwrap()
        .unwrap();
    v
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_streams_each_carry_their_own_bytes() {
    let (o, a, _cable) = pair();
    echo(a);
    let mut jobs = Vec::new();
    for i in 0..12u32 {
        let o = o.clone();
        jobs.push(tokio::spawn(async move {
            let sent = body(1000 + 37_000 * i as usize, i);
            let (mut r, mut w) = split(connect(&o).await);
            let up = sent.clone();
            let writer = tokio::spawn(async move {
                w.write_all(&up).await.unwrap();
                w.shutdown().await.unwrap();
            });
            let mut got = Vec::new();
            r.read_to_end(&mut got).await.unwrap();
            writer.await.unwrap();
            assert_eq!(got.len(), sent.len(), "stream {i}");
            assert!(got == sent, "stream {i} came back changed");
        }));
    }
    for j in jobs {
        tokio::time::timeout(SOON, j).await.unwrap().unwrap();
    }
}

#[tokio::test]
async fn the_client_half_closes_first_and_still_gets_the_reply() {
    let (o, a, _cable) = pair();
    let mut client = connect(&o).await;
    let mut server = serve(&a).await;
    client.write_all(b"request").await.unwrap();
    client.shutdown().await.unwrap();
    assert_eq!(read_all(&mut server).await, b"request");
    server.write_all(b"reply").await.unwrap();
    server.shutdown().await.unwrap();
    assert_eq!(read_all(&mut client).await, b"reply");
}

#[tokio::test]
async fn the_server_half_closes_first_and_still_gets_the_rest() {
    let (o, a, _cable) = pair();
    let mut client = connect(&o).await;
    let mut server = serve(&a).await;
    server.write_all(b"early").await.unwrap();
    server.shutdown().await.unwrap();
    assert_eq!(read_all(&mut client).await, b"early");
    client.write_all(b"late").await.unwrap();
    client.shutdown().await.unwrap();
    assert_eq!(read_all(&mut server).await, b"late");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_large_body_waits_for_credit_and_arrives_whole() {
    const LEN: usize = 8 << 20;
    let (o, a, _cable) = pair();
    let sent = Arc::new(body(LEN, 7));
    let written = Arc::new(AtomicUsize::new(0));
    let (mut r, mut w) = split(connect(&o).await);
    let writer = {
        let (sent, written) = (sent.clone(), written.clone());
        tokio::spawn(async move {
            for piece in sent.chunks(4096) {
                w.write_all(piece).await.unwrap();
                written.fetch_add(piece.len(), Ordering::SeqCst);
            }
            w.shutdown().await.unwrap();
        })
    };
    let mut server = serve(&a).await;
    // Nobody reads at the far end: the writer stalls once the window, the
    // frame in hand and the pipes either side are full.
    tokio::time::sleep(Duration::from_millis(300)).await;
    let stalled = written.load(Ordering::SeqCst);
    let bound = WINDOW as usize + 2 * FRAME_MAX + 2 * PIPE + 4096;
    assert!(stalled > 0, "nothing was written");
    assert!(
        stalled <= bound,
        "{stalled} bytes buffered past the window (bound {bound})"
    );
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(
        written.load(Ordering::SeqCst),
        stalled,
        "the writer moved with no credit"
    );
    let got = read_all(&mut server).await;
    tokio::time::timeout(SOON, writer).await.unwrap().unwrap();
    assert_eq!(got.len(), LEN);
    assert!(got == *sent, "the body came through changed");
    // and the other way, read as it is written
    let reader = tokio::spawn(async move {
        let mut back = Vec::new();
        r.read_to_end(&mut back).await.map(|_| back)
    });
    tokio::time::timeout(SOON, async {
        server.write_all(&sent[..LEN / 2]).await.unwrap();
        server.shutdown().await.unwrap();
    })
    .await
    .expect("the reply stalled");
    let back = tokio::time::timeout(SOON, reader)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert!(back == sent[..LEN / 2], "the reply came through changed");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_trickle_arrives_chunk_by_chunk() {
    let (o, a, _cable) = pair();
    let mut client = connect(&o).await;
    let mut server = serve(&a).await;
    // Each event must reach the client before the next one is written:
    // anything held back for a fuller buffer times out here.
    for i in 0..20 {
        let ev = format!("data: {i}\n\n");
        server.write_all(ev.as_bytes()).await.unwrap();
        let mut got = vec![0; ev.len()];
        tokio::time::timeout(Duration::from_secs(2), client.read_exact(&mut got))
            .await
            .unwrap_or_else(|_| panic!("event {i} was held back"))
            .unwrap();
        assert_eq!(got, ev.as_bytes());
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_dropped_link_fails_every_open_stream() {
    let (o, a, cable) = pair();
    echo(a.clone());
    let mut open = Vec::new();
    for i in 0..3u8 {
        let mut c = connect(&o).await;
        c.write_all(&[i]).await.unwrap();
        let mut b = [0];
        tokio::time::timeout(SOON, c.read_exact(&mut b))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(b, [i]);
        open.push(c);
    }
    // one more in the middle of a body nobody reads back
    let (mut big_r, mut big_w) = split(connect(&o).await);
    let big = tokio::spawn(async move { big_w.write_all(&body(4 << 20, 9)).await });
    tokio::time::sleep(Duration::from_millis(100)).await;
    cable.abort();
    for (i, c) in open.iter_mut().enumerate() {
        let mut v = Vec::new();
        let r = tokio::time::timeout(SOON, c.read_to_end(&mut v))
            .await
            .unwrap_or_else(|_| panic!("stream {i} hung after the link dropped"));
        assert!(r.is_err() || v.is_empty(), "stream {i} got {v:?}");
    }
    let r = tokio::time::timeout(SOON, big)
        .await
        .expect("the writer hung after the link dropped")
        .unwrap();
    assert!(r.is_err(), "the body was taken whole by a dead link");
    let mut v = Vec::new();
    let _ = tokio::time::timeout(SOON, big_r.read_to_end(&mut v))
        .await
        .unwrap();
    let why = tokio::time::timeout(SOON, o.closed()).await.unwrap();
    assert!(why.contains("relay link"), "{why}");
    tokio::time::timeout(SOON, a.closed()).await.unwrap();
    let (_c, ours) = duplex(PIPE);
    let e = o.open(ours).await.unwrap_err();
    assert_eq!(e.kind(), io::ErrorKind::ConnectionAborted);
    assert!(tokio::time::timeout(SOON, a.accept())
        .await
        .unwrap()
        .is_none());
}

#[tokio::test]
async fn a_refused_stream_is_reset_and_its_client_closed() {
    let (o, a, _cable) = pair();
    let mut client = connect(&o).await;
    let inc = a.accept().await.unwrap();
    inc.reset().await;
    let mut v = Vec::new();
    let r = tokio::time::timeout(SOON, client.read_to_end(&mut v))
        .await
        .unwrap();
    assert!(r.is_err() || v.is_empty());
    // the link itself goes on
    let mut c2 = connect(&o).await;
    let mut s2 = serve(&a).await;
    c2.write_all(b"still here").await.unwrap();
    c2.shutdown().await.unwrap();
    assert_eq!(read_all(&mut s2).await, b"still here");
}

#[tokio::test]
async fn an_unanswered_incoming_dropped_is_reset() {
    let (o, a, _cable) = pair();
    let mut client = connect(&o).await;
    drop(a.accept().await.unwrap());
    let mut v = Vec::new();
    let r = tokio::time::timeout(SOON, client.read_to_end(&mut v))
        .await
        .unwrap();
    assert!(r.is_err() || v.is_empty());
}

// The wire, by hand.

async fn frames(fs: &[Frame]) -> Vec<u8> {
    let mut v = Vec::new();
    for f in fs {
        f.write_to(&mut v).await.unwrap();
    }
    v
}

#[tokio::test]
async fn frames_round_trip_and_end_cleanly_only_between_frames() {
    let fs = [
        Frame::Open(1),
        Frame::Data(1, vec![0, 13, 10, 255]),
        Frame::Window(1, 4),
        Frame::End(1),
        Frame::Reset(u32::MAX),
    ];
    let wire = frames(&fs).await;
    let mut r = &wire[..];
    for f in &fs {
        assert_eq!(Frame::read_from(&mut r).await.unwrap().as_ref(), Some(f));
    }
    assert_eq!(Frame::read_from(&mut r).await.unwrap(), None);
    let mut cut = &wire[..wire.len() - 3];
    for _ in 0..4 {
        Frame::read_from(&mut cut).await.unwrap();
    }
    assert!(Frame::read_from(&mut cut).await.is_err());
}

#[tokio::test]
async fn a_bad_frame_header_is_refused() {
    let head = |id: u32, kind: u8, len: u32| {
        let mut h = id.to_be_bytes().to_vec();
        h.push(kind);
        h.extend(len.to_be_bytes());
        h.extend(vec![1; len.min(1 << 20) as usize]);
        h
    };
    for (bad, what) in [
        (head(1, 9, 0), "kind"),
        (head(1, 2, FRAME_MAX as u32 + 1), "bytes"),
        (head(1, 2, 0), "bytes"),
        (head(1, 1, 1), "bytes"),
        (head(1, 5, 3), "bytes"),
        (
            head(1, 5, 4).into_iter().take(9).chain([0; 4]).collect(),
            "nothing",
        ),
    ] {
        let e = Frame::read_from(&mut &bad[..]).await.unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::InvalidData);
        assert!(e.to_string().contains(what), "{e}");
    }
}

/// An acceptor whose peer is this test, writing raw bytes.
fn raw_peer() -> (Acceptor, DuplexStream) {
    let (ours, theirs) = duplex(PIPE);
    let (r, w) = split(ours);
    (Acceptor::new(r, w), theirs)
}

async fn link_fails_with(wire: Vec<u8>, want: &str) {
    let (a, mut peer) = raw_peer();
    peer.write_all(&wire).await.unwrap();
    let why = tokio::time::timeout(SOON, a.closed()).await.unwrap();
    assert!(why.contains(want), "{why}");
}

#[tokio::test]
async fn a_peer_that_is_not_a_relay_is_refused() {
    link_fails_with(b"HTTP/1.1 200 OK\r\n\r\n".to_vec(), "not a cel-mux").await;
}

#[tokio::test]
async fn a_peer_overrunning_its_window_fails_the_link() {
    let mut wire = MAGIC.to_vec();
    let mut fs = vec![Frame::Open(1)];
    for _ in 0..=(WINDOW as usize / FRAME_MAX) {
        fs.push(Frame::Data(1, vec![0; FRAME_MAX]));
    }
    wire.extend(frames(&fs).await);
    link_fails_with(wire, "overran its window").await;
}

#[tokio::test]
async fn frames_for_streams_never_opened_or_out_of_order_fail_the_link() {
    for (fs, want) in [
        (vec![Frame::Data(1, vec![1])], "never opened"),
        (vec![Frame::Open(2), Frame::Open(2)], "out of order"),
        (
            vec![Frame::Open(1), Frame::End(1), Frame::End(1)],
            "ended twice",
        ),
        (
            vec![Frame::Open(1), Frame::End(1), Frame::Data(1, vec![1])],
            "after its end",
        ),
        (
            vec![Frame::Open(1), Frame::Window(1, 1)],
            "more than its window",
        ),
    ] {
        let mut wire = MAGIC.to_vec();
        wire.extend(frames(&fs).await);
        link_fails_with(wire, want).await;
    }
}

#[tokio::test]
async fn an_opener_refuses_streams_opened_by_its_peer() {
    let (ours, mut peer) = duplex(PIPE);
    let (r, w) = split(ours);
    let o = Opener::new(r, w);
    let mut wire = MAGIC.to_vec();
    wire.extend(frames(&[Frame::Open(1)]).await);
    peer.write_all(&wire).await.unwrap();
    let why = tokio::time::timeout(SOON, o.closed()).await.unwrap();
    assert!(why.contains("open only from this end"), "{why}");
}

// Liveness, the frame cap and resets seen before a connect.

#[tokio::test]
async fn a_silent_peer_is_declared_dead() {
    // The pipe stays open, the peer said hello, then nothing.
    let (ours, mut peer) = duplex(PIPE);
    let (r, w) = split(ours);
    let a = Acceptor::with_liveness(r, w, Duration::from_millis(50), Duration::from_millis(300));
    peer.write_all(MAGIC).await.unwrap();
    let why = tokio::time::timeout(SOON, a.closed())
        .await
        .expect("a silent link was never declared dead");
    assert!(why.contains("silent"), "{why}");
    drop(peer);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_live_peer_answers_pings_and_stays_up() {
    let (o_link, a_link) = duplex(PIPE);
    let (r, w) = split(o_link);
    let o = Opener::new(r, w);
    let (r, w) = split(a_link);
    let a = Acceptor::with_liveness(r, w, Duration::from_millis(50), Duration::from_millis(300));
    // An idle second, several deadlines long: the pongs keep it up.
    assert!(tokio::time::timeout(Duration::from_secs(1), a.closed())
        .await
        .is_err());
    let mut client = connect(&o).await;
    let mut server = serve(&a).await;
    client.write_all(b"still up").await.unwrap();
    client.shutdown().await.unwrap();
    assert_eq!(read_all(&mut server).await, b"still up");
}

#[tokio::test]
async fn data_frames_never_exceed_frame_max() {
    // A connection that hands over far more than a frame per read.
    let body: &'static [u8] = Box::leak(vec![7u8; 200_000].into_boxed_slice());
    let (ours, mut peer) = duplex(1 << 20);
    let (r, w) = split(ours);
    let o = Opener::new(r, w);
    peer.write_all(MAGIC).await.unwrap();
    o.open(tokio::io::join(body, tokio::io::sink()))
        .await
        .unwrap();
    let mut m = [0u8; 8];
    peer.read_exact(&mut m).await.unwrap();
    let mut got = 0;
    while got < body.len() {
        let f = tokio::time::timeout(SOON, Frame::read_from(&mut peer))
            .await
            .unwrap()
            .expect("a frame over FRAME_MAX, or a broken one")
            .unwrap();
        if let Frame::Data(_, p) = f {
            assert!(p.len() <= FRAME_MAX);
            got += p.len();
        }
    }
    assert_eq!(got, body.len());
}

#[tokio::test]
async fn a_stream_reset_before_it_is_taken_is_not_open() {
    let (a, mut peer) = raw_peer();
    let mut wire = MAGIC.to_vec();
    wire.extend(frames(&[Frame::Open(1), Frame::Reset(1), Frame::Open(2)]).await);
    peer.write_all(&wire).await.unwrap();
    let first = a.accept().await.unwrap();
    let second = a.accept().await.unwrap();
    assert!(!first.is_open(), "a reset stream still looked open");
    assert!(second.is_open());
}

#[tokio::test]
async fn opens_reset_at_once_and_never_taken_stay_bounded() {
    // Each stream is reset as it opens, so none stays open; the ones not
    // yet taken by accept are what is bounded.
    let mut fs = Vec::new();
    for id in 1..=(STREAMS_MAX as u32 + 10) {
        fs.push(Frame::Open(id));
        fs.push(Frame::Reset(id));
    }
    let mut wire = MAGIC.to_vec();
    wire.extend(frames(&fs).await);
    link_fails_with(wire, "faster than they were taken").await;
}

// Concurrency: opens from many tasks, streams at the limit, a stalled host.

#[tokio::test]
async fn an_open_kept_waiting_still_reaches_the_peer_before_later_ones() {
    // Two opens at once, the first made to wait at the link's queue, as a
    // busy runtime can make it (here its task's budget is spent, so tokio has
    // it yield there). Its OPEN must still reach the peer before the second
    // one's, whose id is higher: a peer whose ids go backwards ends the link.
    let (o, a, _cable) = pair();
    echo(a);
    let first = {
        let o = o.clone();
        tokio::spawn(async move {
            while tokio::task::coop::has_budget_remaining() {
                tokio::task::coop::consume_budget().await;
            }
            connect(&o).await
        })
    };
    let second = {
        let o = o.clone();
        tokio::spawn(async move { connect(&o).await })
    };
    for (i, c) in [first, second].into_iter().enumerate() {
        let mut c = c.await.unwrap();
        let _ = c.write_all(b"both").await;
        let _ = c.shutdown().await;
        let mut v = Vec::new();
        let _ = tokio::time::timeout(SOON, c.read_to_end(&mut v))
            .await
            .unwrap();
        assert_eq!(v, b"both", "stream {i}: {:?}", o.0.dead.borrow().clone());
    }
}

#[tokio::test]
async fn a_stream_ended_both_ways_frees_its_place_before_the_next_open() {
    // At the limit, the opener frees a stream's place once END has gone both
    // ways, and may send the next OPEN right behind its END. The acceptor must
    // count the place free then too, not only once its own task for the
    // stream has finished writing.
    let (a, mut peer) = raw_peer();
    let max = STREAMS_MAX as u32;
    let mut wire = MAGIC.to_vec();
    wire.extend(frames(&(1..=max).map(Frame::Open).collect::<Vec<_>>()).await);
    peer.write_all(&wire).await.unwrap();
    let mut servers = Vec::new();
    for _ in 0..max {
        let inc = tokio::time::timeout(SOON, a.accept())
            .await
            .unwrap()
            .unwrap();
        let (mut server, ours) = duplex(PIPE);
        inc.pipe(ours);
        // Answered: the server's half ends first, as an HTTP server's does.
        server.shutdown().await.unwrap();
        servers.push(server);
    }
    let mut m = [0u8; MAGIC.len()];
    peer.read_exact(&mut m).await.unwrap();
    loop {
        match tokio::time::timeout(SOON, Frame::read_from(&mut peer))
            .await
            .unwrap()
            .unwrap()
        {
            Some(Frame::End(1)) => break,
            Some(_) => {}
            None => panic!("the link closed: {}", a.closed().await),
        }
    }
    peer.write_all(&frames(&[Frame::End(1), Frame::Open(max + 1)]).await)
        .await
        .unwrap();
    match tokio::time::timeout(SOON, a.accept()).await.unwrap() {
        Some(inc) => assert!(inc.is_open()),
        None => panic!("the link closed: {}", a.closed().await),
    }
}

#[tokio::test]
async fn a_host_stalled_past_the_deadline_keeps_a_link_whose_peer_answers() {
    // The host's process stops for longer than the deadline (starved of CPU,
    // swapped out). It sent no PING meanwhile, so the peer owed no answer and
    // its quiet is not silence: once running again the host pings, the peer
    // answers, and the link stays up.
    let (o, a, _cable) = joined(Some((
        Duration::from_millis(100),
        Duration::from_millis(300),
    )));
    // The first PING is answered...
    tokio::time::sleep(Duration::from_millis(30)).await;
    // ...then the whole runtime stops: no task runs, no PING goes out.
    std::thread::sleep(Duration::from_millis(500));
    if let Ok(why) = tokio::time::timeout(Duration::from_secs(1), a.closed()).await {
        panic!("the link was ended: {why}");
    }
    let mut client = connect(&o).await;
    let mut server = serve(&a).await;
    client.write_all(b"still up").await.unwrap();
    client.shutdown().await.unwrap();
    assert_eq!(read_all(&mut server).await, b"still up");
}

// Stress: more streams and larger bodies than above, either end of a stream
// closing first, on several threads, on one, and on starved ones, the host
// end watching liveness. Each is meant to pass hundreds of runs in a row on
// a loaded machine.

const EVERY: Duration = Duration::from_millis(10);
/// The deadline on one thread, where the hog's stalls overrun it: the
/// whole runtime stops, as a stalled host does.
const DEAD: Duration = Duration::from_millis(50);
/// The deadline on several threads. There a thread the OS has put aside, or
/// a hog holds, stops the peer (in this same process) while the reader goes
/// on, as a silent network would, so these stay clear of such delays; a
/// stall of the whole host is the one-thread runs' to prove.
const DEAD_THREADS: Duration = Duration::from_secs(2);
/// The longest a hog blocks its thread: three one-thread deadlines.
const STALL: Duration = Duration::from_millis(150);
const LONG: Duration = Duration::from_secs(60);
const SIZES: &[usize] = &[0, 1, 5_000, 70_000, 300_000, 1_200_000];

/// Every stream the acceptor gets, answered as a server does. A request is a
/// mode byte, a length and that many bytes, echoed as they come; the server
/// then ends its half after the client's (mode 0) or first (mode 1, as an
/// HTTP server does once it has answered).
fn answer(a: Acceptor) {
    tokio::spawn(async move {
        while let Some(inc) = a.accept().await {
            let (server, ours) = duplex(PIPE);
            inc.pipe(ours);
            tokio::spawn(async move {
                let (mut r, mut w) = split(server);
                let mut head = [0u8; 5];
                r.read_exact(&mut head).await?;
                let mut left = u32::from_be_bytes([head[1], head[2], head[3], head[4]]) as usize;
                let mut buf = vec![0u8; FRAME_MAX];
                while left > 0 {
                    let n = r.read(&mut buf[..left.min(FRAME_MAX)]).await?;
                    if n == 0 {
                        return Err(io::ErrorKind::UnexpectedEof.into());
                    }
                    w.write_all(&buf[..n]).await?;
                    left -= n;
                }
                if head[0] == 1 {
                    w.shutdown().await?;
                }
                while r.read(&mut buf).await? > 0 {}
                w.shutdown().await?;
                Ok::<(), io::Error>(())
            });
        }
    });
}

/// One request of `len` bytes through the opener, the server ending its half
/// first when `server_first`; what comes back must be what went. A stream
/// refused because all STREAMS_MAX are in use is asked again, as a client
/// would.
async fn ask(o: &Opener, len: usize, seed: u32, server_first: bool) {
    let client = loop {
        let (client, ours) = duplex(PIPE);
        match o.open(ours).await {
            Ok(()) => break client,
            Err(e) if e.kind() == io::ErrorKind::Other => tokio::task::yield_now().await,
            Err(e) => panic!("request {seed}: {e}"),
        }
    };
    let sent = Arc::new(body(len, seed));
    let (mut r, mut w) = split(client);
    let up = sent.clone();
    let writer = tokio::spawn(async move {
        w.write_all(&[u8::from(server_first)]).await?;
        w.write_all(&(len as u32).to_be_bytes()).await?;
        w.write_all(&up).await?;
        if !server_first {
            w.shutdown().await?;
        }
        Ok::<_, io::Error>(w)
    });
    let mut got = Vec::with_capacity(len);
    let read = r.read_to_end(&mut got).await;
    let wrote = writer.await.unwrap();
    let why = o.0.dead.borrow().clone();
    assert!(
        read.is_ok() && wrote.is_ok(),
        "request {seed}: {read:?} {:?} ({why:?})",
        wrote.err()
    );
    assert_eq!(got.len(), len, "request {seed} ({why:?})");
    assert!(got == *sent, "request {seed} came back changed");
}

/// `clients` at once, each asking `rounds` times, the sizes taken in turn,
/// the host declaring the link dead after `dead`; it must stay up
/// throughout.
async fn stress(clients: usize, rounds: usize, sizes: &'static [usize], dead: Duration) {
    let (o, a, _cable) = joined(Some((EVERY, dead)));
    answer(a.clone());
    let jobs: Vec<_> = (0..clients)
        .map(|c| {
            let o = o.clone();
            tokio::spawn(async move {
                for r in 0..rounds {
                    let k = c * rounds + r;
                    ask(&o, sizes[k % sizes.len()], k as u32, k % 2 == 1).await;
                }
            })
        })
        .collect();
    for j in jobs {
        tokio::time::timeout(LONG, j)
            .await
            .expect("a client hung")
            .unwrap();
    }
    assert_eq!(*o.0.dead.borrow(), None);
    assert_eq!(*a.shared.dead.borrow(), None);
}

/// Starves the runtime it runs on, as a loaded host does: blocks its thread
/// for up to STALL at a time, again and again.
fn hog() -> tokio::task::JoinHandle<()> {
    tokio::spawn(async {
        let mut x = 0x9e37_79b9u32;
        loop {
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            std::thread::sleep(STALL * (x % 16) / 15);
            tokio::time::sleep(EVERY * (1 + (x >> 8) % 2)).await;
        }
    })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn stress_many_threads() {
    stress(48, 3, SIZES, DEAD_THREADS).await;
}

#[tokio::test]
async fn stress_one_thread() {
    stress(48, 3, SIZES, DEAD).await;
}

#[tokio::test]
async fn stress_starved_thread() {
    let h = hog();
    stress(16, 4, &SIZES[..5], DEAD).await;
    h.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stress_starved_threads() {
    let h = [hog(), hog()];
    stress(16, 4, &SIZES[..5], DEAD_THREADS).await;
    h.iter().for_each(|h| h.abort());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn stress_at_the_stream_limit() {
    stress(STREAMS_MAX, 4, &[0, 1, 700, 9_000], DEAD_THREADS).await;
}
