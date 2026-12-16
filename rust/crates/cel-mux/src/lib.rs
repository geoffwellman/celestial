//! `cel-mux`: many TCP connections carried over one byte link (docs/sandboxes.md
//! "Model access"). Inside a sandbox, `cel-agent relay` is the [`Opener`]: each
//! connection it accepts becomes a stream. On the host, the lifecycle unit is
//! the [`Acceptor`]: each stream it is handed is joined to the model proxy.
//! The link is the stdin and stdout of one `ssh -T` (or `docker exec`) session.
//!
//! THE WIRE. Each side first sends [`MAGIC`] (it names this protocol and its
//! version: a peer that sends anything else ends the link). Then frames, each
//! a 9-byte header - stream id (u32, big-endian), kind (u8), payload length
//! (u32) - and the payload:
//!
//! | kind | name   | payload |
//! |------|--------|---------|
//! | 1    | OPEN   | none: the opener starts stream `id` (ids rise, from 1) |
//! | 2    | DATA   | 1 to [`FRAME_MAX`] bytes of the stream |
//! | 3    | END    | none: the sender's half is done (a half-close) |
//! | 4    | RESET  | none: the stream is dropped both ways |
//! | 5    | WINDOW | u32: this many more bytes may be sent on the stream |
//! | 6    | PING   | none (id 0): the host asks for a PONG |
//! | 7    | PONG   | none: the answer to a PING (id 0); with id 1, sent once right after the hello, this end's word that it answers every PING |
//!
//! FLOW CONTROL. Each stream may have at most [`WINDOW`] bytes in flight each
//! way: a sender spends credit on DATA and waits when it has none; a receiver
//! gives it back with WINDOW once the bytes are written on. So one slow
//! connection never holds up the link or the others, and no side buffers more
//! than a window per stream. A peer that sends past its window, or breaks the
//! wire in any way, ends the link.
//!
//! STREAMS. At most [`STREAMS_MAX`] are open at once. A stream is open from
//! its OPEN until END has gone each way, or a RESET either way, and each end
//! counts it so as it queues its own frames and reads the peer's: the end
//! that opens never counts fewer than the end that accepts, so it may send the
//! next OPEN right behind the frame that freed a place. An id is given and
//! its OPEN queued in one step, so OPENs reach the peer in rising order
//! however many tasks open streams at once.
//!
//! FAILURE. When the link ends (EOF, an error, a broken frame), every open
//! stream ends with it: its connection is closed at once, with nothing more
//! written. Nothing is replayed. Bytes are written on as they come, so a
//! server-sent-events response reaches the client event by event.
//!
//! LIVENESS. A link can die without an EOF (a network that drops packets).
//! The host's end ([`Acceptor::with_liveness`]) sends a PING every interval
//! and the other end answers each with a PONG. Both ends send PING and PONG
//! ahead of the frames still queued and never drop one, and say so once,
//! right after the hello (a PONG with id 1). From a peer that said so, a PONG
//! is the proof of life: the link is declared dead once the deadline's worth
//! of intervals has gone by with a PING out and no PONG back, whatever other
//! frames come meanwhile, so its requests fail and it is opened again rather
//! than left hanging. One kind of interval is not counted: one in which part
//! of a frame came and no whole frame did, since a PONG cannot pass a frame
//! on the wire and the bytes show the link moving. So one large frame
//! crawling over a slow link does not end it; a peer that drips out a frame
//! to stay up holds only its own link. A peer that never said so (a relay
//! from before this, which drops a PONG when its queue is full) keeps the
//! older rule: anything that arrives shows it alive. The intervals are
//! counted, not the clock: a host stalled for a while (starved of CPU,
//! swapped out) sent no PING meanwhile, and the stall counts as one interval
//! at most; and what has already arrived is read before the link is judged.

use std::collections::HashMap;
use std::future::Future;
use std::io;
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, AtomicU8, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::io::{
    AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader, BufWriter, ReadBuf,
};
use tokio::sync::{mpsc, watch, Notify, Semaphore};
use tokio::task::AbortHandle;

/// What each side sends first: the protocol and its version.
pub const MAGIC: &[u8; 8] = b"CELMUX1\n";
/// The protocol version in [`MAGIC`], as `cel version --json` reports it.
pub const PROTOCOL: u32 = 1;
/// The most bytes one DATA frame carries.
pub const FRAME_MAX: usize = 16 * 1024;
/// The bytes a stream may have in flight each way.
pub const WINDOW: u32 = 256 * 1024;
/// Credit is given back once this much has been written on.
const GRANT_AT: u32 = WINDOW / 4;
/// The most streams open at once.
pub const STREAMS_MAX: usize = 256;
const HEADER: usize = 9;
/// Why a link ended when its peer simply went (EOF between frames).
pub const CLOSED: &str = "relay link closed";
/// Frames queued for the link writer.
const QUEUE: usize = 64;
const LINK_BUF: usize = 64 * 1024;

const OPEN: u8 = 1;
const DATA: u8 = 2;
const END: u8 = 3;
const RESET: u8 = 4;
const CREDIT: u8 = 5;
const PING: u8 = 6;
const PONG: u8 = 7;

/// [`Shared::urgent`] bits: a PING, a PONG owed to the peer.
const OWE_PING: u8 = 1;
const OWE_PONG: u8 = 2;

#[derive(Debug, PartialEq, Eq)]
enum Frame {
    Open(u32),
    Data(u32, Vec<u8>),
    End(u32),
    Reset(u32),
    Window(u32, u32),
    Ping,
    Pong,
    /// A PONG with id 1: the sender answers every PING, never dropping one.
    Answers,
}

fn bad(msg: String) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, msg)
}

impl Frame {
    async fn write_to<W: AsyncWrite + Unpin>(&self, w: &mut W) -> io::Result<()> {
        let credit;
        let (id, kind, payload): (u32, u8, &[u8]) = match self {
            Frame::Open(id) => (*id, OPEN, &[]),
            Frame::Data(id, p) => (*id, DATA, p),
            Frame::End(id) => (*id, END, &[]),
            Frame::Reset(id) => (*id, RESET, &[]),
            Frame::Window(id, n) => {
                credit = n.to_be_bytes();
                (*id, CREDIT, &credit)
            }
            Frame::Ping => (0, PING, &[]),
            Frame::Pong => (0, PONG, &[]),
            Frame::Answers => (1, PONG, &[]),
        };
        let mut h = [0u8; HEADER];
        h[..4].copy_from_slice(&id.to_be_bytes());
        h[4] = kind;
        h[5..].copy_from_slice(&(payload.len() as u32).to_be_bytes());
        w.write_all(&h).await?;
        w.write_all(payload).await
    }

    /// The next frame; None when the link ends cleanly between frames.
    async fn read_from<R: AsyncRead + Unpin>(r: &mut R) -> io::Result<Option<Frame>> {
        let mut h = [0u8; HEADER];
        if r.read(&mut h[..1]).await? == 0 {
            return Ok(None);
        }
        r.read_exact(&mut h[1..]).await?;
        let id = u32::from_be_bytes([h[0], h[1], h[2], h[3]]);
        let kind = h[4];
        let len = u32::from_be_bytes([h[5], h[6], h[7], h[8]]) as usize;
        let fits = match kind {
            OPEN | END | RESET | PING | PONG => len == 0,
            DATA => (1..=FRAME_MAX).contains(&len),
            CREDIT => len == 4,
            _ => return Err(bad(format!("unknown frame kind {kind}"))),
        };
        if !fits {
            return Err(bad(format!("a kind {kind} frame of {len} bytes")));
        }
        let mut p = vec![0; len];
        r.read_exact(&mut p).await?;
        Ok(Some(match kind {
            OPEN => Frame::Open(id),
            DATA => Frame::Data(id, p),
            END => Frame::End(id),
            RESET => Frame::Reset(id),
            PING => Frame::Ping,
            PONG if id == 1 => Frame::Answers,
            PONG => Frame::Pong,
            _ => match u32::from_be_bytes([p[0], p[1], p[2], p[3]]) {
                0 => return Err(bad(format!("stream {id} was granted nothing"))),
                n => Frame::Window(id, n),
            },
        }))
    }
}

enum Chunk {
    Data(Vec<u8>),
    End,
}

/// One open stream, as the link reader sees it.
struct Stream {
    /// What the peer sent, for the stream's task to write on.
    tx: mpsc::UnboundedSender<Chunk>,
    /// This side's credit to send.
    credit: Arc<Semaphore>,
    /// Bytes the peer may still send.
    window: u32,
    /// The peer's END came.
    ended: bool,
    /// This side's END is queued.
    done: bool,
    task: Option<AbortHandle>,
}

impl Stream {
    /// Whether it holds one of the [`STREAMS_MAX`] places: until END has gone
    /// each way.
    fn holds(&self) -> bool {
        !(self.ended && self.done)
    }

    fn stop(self) {
        self.credit.close();
        if let Some(t) = self.task {
            t.abort();
        }
    }
}

struct Inner {
    streams: HashMap<u32, Stream>,
    /// The streams holding a place (see [`Stream::holds`]).
    open: usize,
    /// Every id below this was opened (by this side, or by the peer).
    next: u32,
    accept: Option<mpsc::UnboundedSender<Incoming>>,
    link: Vec<AbortHandle>,
    dead: bool,
    /// Streams opened by the peer and not yet taken by `accept`.
    queued: usize,
}

impl Inner {
    /// Takes stream `id` out, freeing its place if it held one.
    fn remove(&mut self, id: u32) -> Option<Stream> {
        let s = self.streams.remove(&id)?;
        if s.holds() {
            self.open -= 1;
        }
        Some(s)
    }
}

struct Shared {
    accepts: bool,
    out: mpsc::Sender<Frame>,
    inner: Mutex<Inner>,
    dead: watch::Sender<Option<String>>,
    /// PING and PONG owed to the peer (`OWE_*` bits): the link writer sends
    /// them ahead of the frames queued and never drops one; `nudge` wakes it.
    urgent: AtomicU8,
    nudge: Notify,
    /// Bytes read off the link.
    got: AtomicU64,
    /// Set once the peer's hello (the magic) has been read.
    said: watch::Sender<bool>,
}

/// Why a stream's task stopped early.
enum Fault {
    /// Its own connection failed: the peer is sent a RESET.
    Local,
    /// The stream or the link is gone already.
    Gone,
}

impl Shared {
    fn start<R, W>(
        read: R,
        write: W,
        accepts: bool,
        live: Option<Liveness>,
    ) -> (Arc<Shared>, Option<mpsc::UnboundedReceiver<Incoming>>)
    where
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
    {
        let (out, out_rx) = mpsc::channel(QUEUE);
        let (atx, arx) = if accepts {
            let (t, r) = mpsc::unbounded_channel();
            (Some(t), Some(r))
        } else {
            (None, None)
        };
        let s = Arc::new(Shared {
            accepts,
            out,
            inner: Mutex::new(Inner {
                streams: HashMap::new(),
                open: 0,
                next: 1,
                accept: atx,
                link: Vec::new(),
                dead: false,
                queued: 0,
            }),
            dead: watch::channel(None).0,
            urgent: AtomicU8::new(0),
            nudge: Notify::new(),
            got: AtomicU64::new(0),
            said: watch::channel(false).0,
        });
        let w = tokio::spawn(write_link(write, out_rx, s.clone()));
        let r = tokio::spawn(read_link(read, s.clone(), live));
        let mut g = s.lock();
        if g.dead {
            w.abort();
            r.abort();
        } else {
            g.link = vec![w.abort_handle(), r.abort_handle()];
        }
        drop(g);
        (s, arx)
    }

    fn lock(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Ends the link and every stream on it, once.
    fn fail(&self, why: String) {
        let (streams, link) = {
            let mut g = self.lock();
            if g.dead {
                return;
            }
            g.dead = true;
            g.accept = None;
            g.open = 0;
            (std::mem::take(&mut g.streams), std::mem::take(&mut g.link))
        };
        for s in streams.into_values() {
            s.stop();
        }
        for t in link {
            t.abort();
        }
        self.dead.send_replace(Some(why));
    }

    fn gone(&self) -> io::Error {
        let why = self.dead.borrow().clone().unwrap_or_else(|| CLOSED.into());
        io::Error::new(io::ErrorKind::ConnectionAborted, why)
    }

    async fn closed(&self) -> String {
        let mut rx = self.dead.subscribe();
        let why = match rx.wait_for(Option::is_some).await {
            Ok(v) => v.clone().unwrap_or_default(),
            Err(_) => CLOSED.into(),
        };
        why
    }

    /// Waits until the peer's hello has been read (true), or the link ends first (false).
    async fn said_hello(&self) -> bool {
        let mut said = self.said.subscribe();
        let mut dead = self.dead.subscribe();
        loop {
            if *said.borrow() {
                return true;
            }
            if dead.borrow().is_some() {
                return false;
            }
            tokio::select! {
                r = said.changed() => {
                    if r.is_err() {
                        return false;
                    }
                }
                r = dead.changed() => {
                    if r.is_err() {
                        return false;
                    }
                }
            }
        }
    }

    async fn send(&self, f: Frame) -> Result<(), Fault> {
        self.out.send(f).await.map_err(|_| Fault::Gone)
    }

    /// Changes the streams and queues the frame that tells the peer, in one
    /// step: `step` gives the frame and what it took, or None to send
    /// nothing. So frames reach the peer in the order the streams changed:
    /// an END or RESET that frees a place before any OPEN that takes it.
    async fn queue<T>(
        &self,
        step: impl FnOnce(&mut Inner) -> Option<(Frame, T)>,
    ) -> Result<Option<T>, Fault> {
        let room = self.out.reserve().await.map_err(|_| Fault::Gone)?;
        Ok(step(&mut self.lock()).map(|(f, t)| {
            room.send(f);
            t
        }))
    }

    /// A frame from the peer; Err ends the link with that reason.
    fn on_frame(self: &Arc<Self>, f: Frame) -> Result<(), String> {
        let mut g = self.lock();
        let known = |g: &Inner, id: u32| {
            if id != 0 && id < g.next {
                Ok(())
            } else {
                Err(format!("a frame for stream {id}, which was never opened"))
            }
        };
        match f {
            Frame::Open(id) => {
                if !self.accepts {
                    return Err(format!(
                        "the peer opened stream {id}, but streams open only from this end"
                    ));
                }
                if id < g.next {
                    return Err(format!("stream {id} opened twice or out of order"));
                }
                if g.open >= STREAMS_MAX {
                    return Err(format!("the peer opened more than {STREAMS_MAX} streams"));
                }
                // Opened and reset at once, over and over: still bounded.
                if g.queued >= STREAMS_MAX {
                    return Err(format!(
                        "the peer opened streams faster than they were taken ({STREAMS_MAX} waiting)"
                    ));
                }
                g.next = id.saturating_add(1);
                let (tx, rx) = mpsc::unbounded_channel();
                let credit = Arc::new(Semaphore::new(WINDOW as usize));
                g.streams.insert(
                    id,
                    Stream {
                        tx,
                        credit: credit.clone(),
                        window: WINDOW,
                        ended: false,
                        done: false,
                        task: None,
                    },
                );
                g.open += 1;
                g.queued += 1;
                let accept = g.accept.clone();
                drop(g);
                let inc = Incoming {
                    id,
                    rx: Some(rx),
                    credit,
                    shared: self.clone(),
                };
                if let Some(a) = accept {
                    // Refused (nobody accepts any more): dropped, so reset.
                    let _ = a.send(inc);
                }
            }
            Frame::Data(id, p) => {
                let Some(s) = g.streams.get_mut(&id) else {
                    return known(&g, id);
                };
                if s.ended {
                    return Err(format!("stream {id} sent data after its end"));
                }
                let n = p.len() as u32;
                if n > s.window {
                    return Err(format!("stream {id} overran its window"));
                }
                s.window -= n;
                let _ = s.tx.send(Chunk::Data(p));
            }
            Frame::End(id) => {
                let Some(s) = g.streams.get_mut(&id) else {
                    return known(&g, id);
                };
                if s.ended {
                    return Err(format!("stream {id} ended twice"));
                }
                s.ended = true;
                let _ = s.tx.send(Chunk::End);
                if s.done {
                    g.open -= 1;
                }
            }
            Frame::Reset(id) => match g.remove(id) {
                Some(s) => {
                    drop(g);
                    s.stop();
                }
                None => return known(&g, id),
            },
            Frame::Window(id, n) => {
                let Some(s) = g.streams.get(&id) else {
                    return known(&g, id);
                };
                if s.credit.available_permits() + n as usize > WINDOW as usize {
                    return Err(format!("stream {id} was granted more than its window"));
                }
                s.credit.add_permits(n as usize);
            }
            // Always answered, ahead of what is queued: a PONG is the host's
            // proof of life.
            Frame::Ping => self.urge(OWE_PONG),
            Frame::Pong | Frame::Answers => {}
        }
        Ok(())
    }

    /// Has the link writer send a PING or a PONG (an `OWE_*` bit) ahead of
    /// the frames queued.
    fn urge(&self, bit: u8) {
        self.urgent.fetch_or(bit, Ordering::Relaxed);
        self.nudge.notify_one();
    }

    /// Drops a stream that is not yet carried, telling the peer.
    async fn reset(&self, id: u32) {
        let taken = self
            .queue(|g| g.remove(id).map(|s| (Frame::Reset(id), s)))
            .await;
        if let Ok(Some(s)) = taken {
            s.stop();
        }
    }

    /// Carries `conn` as stream `id`: its bytes up the link, the stream's
    /// down it, each half ended on its own.
    fn carry<C>(
        self: &Arc<Self>,
        id: u32,
        conn: C,
        rx: mpsc::UnboundedReceiver<Chunk>,
        credit: Arc<Semaphore>,
    ) where
        C: AsyncRead + AsyncWrite + Send + 'static,
    {
        let s = self.clone();
        let task = tokio::spawn(async move {
            let (rd, wr) = tokio::io::split(conn);
            match tokio::try_join!(s.up(id, rd, &credit), s.down(id, wr, rx)) {
                // Its place is freed as the RESET is queued, not before.
                Err(Fault::Local) => {
                    let _ = s
                        .queue(|g| g.remove(id).map(|_| (Frame::Reset(id), ())))
                        .await;
                }
                _ => {
                    s.lock().remove(id);
                }
            }
        });
        let mut g = self.lock();
        match g.streams.get_mut(&id) {
            Some(st) => st.task = Some(task.abort_handle()),
            None => task.abort(),
        }
    }

    async fn up<R: AsyncRead + Unpin>(
        &self,
        id: u32,
        mut rd: R,
        credit: &Semaphore,
    ) -> Result<(), Fault> {
        loop {
            let mut buf = Vec::with_capacity(FRAME_MAX);
            // Never more than a frame, whatever the buffer's capacity.
            let n = (&mut rd)
                .take(FRAME_MAX as u64)
                .read_buf(&mut buf)
                .await
                .map_err(|_| Fault::Local)?;
            if n == 0 {
                // This half is done; the stream's place goes with it if the
                // peer's half is done too.
                let queued = self.queue(|g| {
                    let st = g.streams.get_mut(&id)?;
                    st.done = true;
                    if st.ended {
                        g.open -= 1;
                    }
                    Some((Frame::End(id), ()))
                });
                return match queued.await? {
                    Some(()) => Ok(()),
                    None => Err(Fault::Gone),
                };
            }
            credit
                .acquire_many(n as u32)
                .await
                .map_err(|_| Fault::Gone)?
                .forget();
            self.send(Frame::Data(id, buf)).await?;
        }
    }

    async fn down<W: AsyncWrite + Unpin>(
        &self,
        id: u32,
        mut wr: W,
        mut rx: mpsc::UnboundedReceiver<Chunk>,
    ) -> Result<(), Fault> {
        let mut unacked = 0u32;
        while let Some(c) = rx.recv().await {
            match c {
                Chunk::Data(p) => {
                    wr.write_all(&p).await.map_err(|_| Fault::Local)?;
                    wr.flush().await.map_err(|_| Fault::Local)?;
                    unacked += p.len() as u32;
                    if unacked >= GRANT_AT {
                        if let Some(st) = self.lock().streams.get_mut(&id) {
                            st.window += unacked;
                        }
                        self.send(Frame::Window(id, unacked)).await?;
                        unacked = 0;
                    }
                }
                Chunk::End => {
                    return wr.shutdown().await.map_err(|_| Fault::Local);
                }
            }
        }
        Err(Fault::Gone)
    }
}

async fn write_link<W: AsyncWrite + Unpin>(w: W, mut rx: mpsc::Receiver<Frame>, s: Arc<Shared>) {
    let mut w = BufWriter::with_capacity(LINK_BUF, w);
    let r: io::Result<()> = async {
        w.write_all(MAGIC).await?;
        Frame::Answers.write_to(&mut w).await?;
        w.flush().await?;
        loop {
            let owed = s.urgent.swap(0, Ordering::Relaxed);
            if owed & OWE_PING != 0 {
                Frame::Ping.write_to(&mut w).await?;
            }
            if owed & OWE_PONG != 0 {
                Frame::Pong.write_to(&mut w).await?;
            }
            if owed != 0 {
                w.flush().await?;
            }
            let f = match rx.try_recv() {
                Ok(f) => f,
                Err(mpsc::error::TryRecvError::Disconnected) => return Ok(()),
                Err(mpsc::error::TryRecvError::Empty) => {
                    // Nothing waits behind what is written: out it goes now.
                    w.flush().await?;
                    tokio::select! {
                        biased;
                        () = s.nudge.notified() => continue,
                        f = rx.recv() => match f {
                            Some(f) => f,
                            None => return Ok(()),
                        },
                    }
                }
            };
            f.write_to(&mut w).await?;
        }
    }
    .await;
    s.fail(match r {
        Err(e) => format!("relay link write failed: {e}"),
        Ok(()) => CLOSED.into(),
    });
}

/// The link's read half, counting what comes in ([`Shared::got`]): part of a
/// frame arriving shows the link moving.
struct Counted<R> {
    inner: R,
    s: Arc<Shared>,
}

impl<R: AsyncRead + Unpin> AsyncRead for Counted<R> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let had = buf.filled().len();
        let r = Pin::new(&mut self.inner).poll_read(cx, buf);
        let n = (buf.filled().len() - had) as u64;
        self.s.got.fetch_add(n, Ordering::Relaxed);
        r
    }
}

/// The host's watch on a link ([`Acceptor::with_liveness`]), kept by the
/// link reader (see LIVENESS). Missed ticks are not made up, so a stall of
/// this process counts as one interval.
struct Liveness {
    tick: tokio::time::Interval,
    every: Duration,
    dead: Duration,
    /// Intervals gone by with a PING out and no PONG back, as time.
    owed: Duration,
    /// A PING has gone out.
    pinged: bool,
    /// A PONG came since the last tick.
    answered: bool,
    /// The peer said it answers every PING ([`Frame::Answers`]), so a PONG is
    /// its proof of life. One that did not (a relay from before that) may
    /// drop a PONG on a busy link, so anything that arrives keeps it.
    strict: bool,
    /// Whole reads done: the hello, then frames.
    reads: u64,
    /// `reads` and the link's bytes at the last tick.
    seen: (u64, u64),
}

impl Liveness {
    fn new(every: Duration, dead: Duration) -> Liveness {
        let mut tick = tokio::time::interval(every);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        Liveness {
            tick,
            every,
            dead,
            owed: Duration::ZERO,
            pinged: false,
            answered: false,
            strict: false,
            reads: 0,
            seen: (0, 0),
        }
    }
}

/// `read` to its end, the link's liveness kept meanwhile; Err when the link
/// is declared dead.
async fn listen<F: Future>(
    live: &mut Option<Liveness>,
    s: &Shared,
    read: F,
) -> Result<F::Output, String> {
    let Some(l) = live else {
        return Ok(read.await);
    };
    tokio::pin!(read);
    loop {
        tokio::select! {
            // What has arrived is read before the link is judged.
            biased;
            v = &mut read => {
                l.reads += 1;
                return Ok(v);
            }
            _ = l.tick.tick() => {
                let now = (l.reads, s.got.load(Ordering::Relaxed));
                let moved = now.1 != l.seen.1;
                // Part of a frame came and no whole one: a PONG cannot pass
                // a frame on the wire, and the link is moving.
                let crawling = moved && now.0 == l.seen.0;
                l.seen = now;
                let answered = std::mem::take(&mut l.answered);
                let alive = if l.strict { answered } else { moved };
                if alive {
                    l.owed = Duration::ZERO;
                } else if l.pinged && !crawling {
                    l.owed += l.every;
                }
                if l.owed >= l.dead {
                    let what = if l.strict { "answered no PING" } else { "heard nothing" };
                    return Err(format!(
                        "relay link {what} for {}s: declared dead",
                        l.dead.as_secs_f64()
                    ));
                }
                s.urge(OWE_PING);
                l.pinged = true;
            }
        }
    }
}

async fn read_link<R: AsyncRead + Unpin>(r: R, s: Arc<Shared>, mut live: Option<Liveness>) {
    let counted = Counted {
        inner: r,
        s: s.clone(),
    };
    let mut r = BufReader::with_capacity(LINK_BUF, counted);
    let why = async {
        let mut m = [0u8; MAGIC.len()];
        match listen(&mut live, &s, r.read_exact(&mut m)).await {
            Err(why) => return why,
            Ok(Err(e)) if e.kind() == io::ErrorKind::UnexpectedEof => {
                return "relay link closed before the other end said hello".to_string();
            }
            Ok(Err(e)) => return format!("relay link read failed: {e}"),
            Ok(Ok(_)) => {}
        }
        if &m != MAGIC {
            return "the other end of the relay link is not a cel-mux relay of this version"
                .to_string();
        }
        s.said.send_replace(true);
        loop {
            match listen(&mut live, &s, Frame::read_from(&mut r)).await {
                Err(why) => return why,
                Ok(Ok(None)) => return CLOSED.to_string(),
                Ok(Ok(Some(f))) => {
                    if let Some(l) = &mut live {
                        match f {
                            Frame::Pong => l.answered = true,
                            Frame::Answers => l.strict = true,
                            _ => {}
                        }
                    }
                    if let Err(why) = s.on_frame(f) {
                        return format!("relay link broken: {why}");
                    }
                }
                Ok(Err(e)) => return format!("relay link read failed: {e}"),
            }
        }
    }
    .await;
    s.fail(why);
}

/// The end that opens streams: inside the sandbox.
#[derive(Clone)]
pub struct Opener(Arc<Shared>);

impl Opener {
    /// Starts the link on `read` and `write` (tasks on the current runtime).
    pub fn new<R, W>(read: R, write: W) -> Opener
    where
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
    {
        Opener(Shared::start(read, write, false, None).0)
    }

    /// Carries `conn` as a new stream. Refused, with `conn` closed, once the
    /// link is down or STREAMS_MAX are open.
    pub async fn open<C>(&self, conn: C) -> io::Result<()>
    where
        C: AsyncRead + AsyncWrite + Send + 'static,
    {
        let s = &self.0;
        // Room in the queue first, then the id and its OPEN in one step: an
        // open kept waiting never sends its OPEN after a later one's.
        let Ok(room) = s.out.reserve().await else {
            return Err(s.gone());
        };
        let (id, rx, credit) = {
            let mut g = s.lock();
            if g.dead {
                drop(g);
                return Err(s.gone());
            }
            if g.open >= STREAMS_MAX {
                return Err(io::Error::other(format!(
                    "{STREAMS_MAX} streams are open on the relay link"
                )));
            }
            let id = g.next;
            g.next = id
                .checked_add(1)
                .ok_or_else(|| io::Error::other("the relay link has run out of stream ids"))?;
            let (tx, rx) = mpsc::unbounded_channel();
            let credit = Arc::new(Semaphore::new(WINDOW as usize));
            g.streams.insert(
                id,
                Stream {
                    tx,
                    credit: credit.clone(),
                    window: WINDOW,
                    ended: false,
                    done: false,
                    task: None,
                },
            );
            g.open += 1;
            room.send(Frame::Open(id));
            (id, rx, credit)
        };
        s.carry(id, conn, rx, credit);
        Ok(())
    }

    /// Waits for the link to end; why it did.
    pub async fn closed(&self) -> String {
        self.0.closed().await
    }
}

/// The end that is handed streams: on the host.
#[derive(Clone)]
pub struct Acceptor {
    shared: Arc<Shared>,
    rx: Arc<tokio::sync::Mutex<mpsc::UnboundedReceiver<Incoming>>>,
}

impl Acceptor {
    /// Starts the link on `read` and `write` (tasks on the current runtime).
    pub fn new<R, W>(read: R, write: W) -> Acceptor
    where
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
    {
        Acceptor::start(read, write, None)
    }

    /// As [`new`](Acceptor::new), and PINGs the peer every `every`; a link
    /// that hears nothing back across `dead` of PINGs is declared dead (see
    /// LIVENESS in the crate's docs).
    pub fn with_liveness<R, W>(read: R, write: W, every: Duration, dead: Duration) -> Acceptor
    where
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
    {
        Acceptor::start(read, write, Some(Liveness::new(every, dead)))
    }

    fn start<R, W>(read: R, write: W, live: Option<Liveness>) -> Acceptor
    where
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
    {
        let (shared, rx) = Shared::start(read, write, true, live);
        Acceptor {
            shared,
            rx: Arc::new(tokio::sync::Mutex::new(
                rx.unwrap_or_else(|| mpsc::unbounded_channel().1),
            )),
        }
    }

    /// The next stream the peer opened; None once the link is down.
    pub async fn accept(&self) -> Option<Incoming> {
        let inc = self.rx.lock().await.recv().await;
        if inc.is_some() {
            let mut g = self.shared.lock();
            g.queued = g.queued.saturating_sub(1);
        }
        inc
    }

    /// Waits for the link to end; why it did.
    pub async fn closed(&self) -> String {
        self.shared.closed().await
    }

    /// Waits until the peer's hello has been read (true), or the link ends
    /// before it (false): a link that only opened is not yet a relay.
    pub async fn said_hello(&self) -> bool {
        self.shared.said_hello().await
    }
}

/// A stream the peer opened: [`pipe`](Incoming::pipe) it to a connection or
/// [`reset`](Incoming::reset) it. Dropped unanswered, it is reset.
pub struct Incoming {
    id: u32,
    rx: Option<mpsc::UnboundedReceiver<Chunk>>,
    credit: Arc<Semaphore>,
    shared: Arc<Shared>,
}

impl Incoming {
    /// Carries the stream on `conn`, both ways, until both halves end.
    pub fn pipe<C>(mut self, conn: C)
    where
        C: AsyncRead + AsyncWrite + Send + 'static,
    {
        if let Some(rx) = self.rx.take() {
            self.shared.carry(self.id, conn, rx, self.credit.clone());
        }
    }

    /// Whether the peer still has the stream open: false once it reset it
    /// (or the link went), so no connection is made for it.
    pub fn is_open(&self) -> bool {
        self.shared.lock().streams.contains_key(&self.id)
    }

    /// Refuses the stream: the peer closes its connection.
    pub async fn reset(mut self) {
        self.rx = None;
        self.shared.reset(self.id).await;
    }
}

impl Drop for Incoming {
    fn drop(&mut self) {
        if self.rx.take().is_some() {
            if let Ok(h) = tokio::runtime::Handle::try_current() {
                let (s, id) = (self.shared.clone(), self.id);
                h.spawn(async move { s.reset(id).await });
            }
        }
    }
}

#[cfg(test)]
mod tests;
