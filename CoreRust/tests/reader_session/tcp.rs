//! A decrypted TCP share server for reads and read-ahead: the server's side
//! of an authenticated TCP session as the share server serves it past the
//! TLS relay, with no network, storage or TLS underneath.
use crate::{
    big_endian::{put_u32, put_u64, u32_at, u64_at},
    core::{Options, Reader},
    hooks::Signal,
    peer::{next_request, response, tcp_session},
    verbs::{data_sum, seal},
};
use rotorfs_core::protocol;
use std::{
    io::{Read, Write},
    net::Shutdown,
    os::unix::net::UnixStream,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicU8, AtomicU64, Ordering},
    },
    thread,
};

/// The bytes every pattern draws from: a period of a prime number of bytes,
/// so a range read from the wrong offset by any power of two differs from
/// the right one, then the period's first payload's worth again, so any
/// range of up to a payload copies from one place. Each eight-byte word of
/// the period mixes its index.
const PERIOD: usize = 1_048_573;
const RUN: usize = protocol::TLSharePayloadBytes as usize;
fn table() -> &'static [u8] {
    static TABLE: OnceLock<Vec<u8>> = OnceLock::new();
    TABLE.get_or_init(|| {
        let mut table = vec![0u8; PERIOD.next_multiple_of(8)];
        for (index, word) in table.as_chunks_mut::<8>().0.iter_mut().enumerate() {
            let mut value = index as u64;
            value ^= value >> 30;
            value = value.wrapping_mul(0xbf58_476d_1ce4_e5b9);
            value ^= value >> 27;
            value = value.wrapping_mul(0x94d0_49bb_1331_11eb);
            *word = (value ^ (value >> 31)).to_le_bytes();
        }
        table.truncate(PERIOD);
        while table.len() < PERIOD + RUN {
            let count = (PERIOD + RUN - table.len()).min(PERIOD);
            table.extend_from_within(..count);
        }
        table
    })
}
/// Fills `out` with the bytes at `offset` of the pattern `seed` names: the
/// table, from a start the seed picks, repeated.
pub(crate) fn pattern(seed: u64, offset: u64, out: &mut [u8]) {
    let table = table();
    let shift = seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) % PERIOD as u64;
    let mut done = 0;
    while done < out.len() {
        let start = (offset.wrapping_add(done as u64).wrapping_add(shift) % PERIOD as u64) as usize;
        let count = (out.len() - done).min(RUN);
        out[done..done + count].copy_from_slice(&table[start..start + count]);
        done += count;
    }
}

/// How the server spoils the next read longer than a payload: a second frame
/// whose payload no longer matches its checksum, or half of that frame and
/// then the end of the channel.
#[derive(Clone, Copy)]
pub(crate) enum Refill {
    Corrupt = 1,
    Cut = 2,
}
/// The first file's size and pattern revision, the reads the server has
/// answered with the bytes it sent, the longest read asked for and the last
/// one's offset and length, the spoiled refill to come, and the server's end
/// of a channel a cut refill ended, open until the files go.
#[derive(Default)]
struct State {
    size: AtomicU64,
    reads: AtomicU64,
    bytes: AtomicU64,
    longest: AtomicU64,
    last: Mutex<(u64, u64)>,
    revision: AtomicU64,
    fault: AtomicU8,
    cut: Mutex<Option<UnixStream>>,
}
/// A reader on authenticated TCP whose server holds two files: one that
/// handles 123 and 789 open (aliases of one file), and another that handle
/// 456 opens. Each path a reader opens is its handle's decimal digits. A
/// read is answered as the share server answers it: its response, then
/// checksummed frames of the file's pattern, clamped to the file's end, and
/// counted. A one-byte write through 789 changes the first file's pattern; a
/// truncate through 789 its size; stats and closes are answered.
pub(crate) struct TcpFiles {
    pub(crate) reader: Reader,
    state: Arc<State>,
    finished: Arc<Signal>,
}
impl TcpFiles {
    pub(crate) fn new(size: u64) -> Self {
        let (reader, peer) = tcp_session(Options::tcp(true));
        let state = Arc::new(State::default());
        state.size.store(size, Ordering::SeqCst);
        let finished = Arc::new(Signal::new());
        {
            let (state, finished) = (Arc::clone(&state), Arc::clone(&finished));
            thread::spawn(move || {
                serve(peer, &state);
                finished.signal();
            });
        }
        let files = Self {
            reader,
            state,
            finished,
        };
        for handle in [123, 456, 789] {
            let opened = files.reader.open(format!("{handle}").as_bytes(), true);
            assert!(opened.failure.is_none() && opened.handle == handle);
        }
        files
    }
    pub(crate) fn reads(&self) -> u64 {
        self.state.reads.load(Ordering::SeqCst)
    }
    /// The bytes the server's reads sent.
    pub(crate) fn bytes(&self) -> u64 {
        self.state.bytes.load(Ordering::SeqCst)
    }
    /// The longest read asked for.
    pub(crate) fn longest(&self) -> u64 {
        self.state.longest.load(Ordering::SeqCst)
    }
    /// The last read's offset and the length it asked for.
    pub(crate) fn last(&self) -> (u64, u64) {
        *self.state.last.lock().unwrap()
    }
    /// The first file's size.
    pub(crate) fn size(&self) -> u64 {
        self.state.size.load(Ordering::SeqCst)
    }
    /// The next read longer than a payload is spoiled as `refill` says.
    pub(crate) fn spoil_next_refill(&self, refill: Refill) {
        self.state.fault.store(refill as u8, Ordering::SeqCst);
    }
    /// Reads `length` bytes of `handle` at `offset` into a buffer guarded on
    /// both sides, and checks them against the file's pattern.
    pub(crate) fn read_pattern(&self, handle: u64, offset: u64, length: usize) {
        let mut storage = vec![0u8; length + 2];
        storage[0] = 0x19;
        storage[length + 1] = 0x27;
        self.reader
            .read_into(handle, offset, &mut storage[1..=length])
            .expect("a read of the pattern");
        assert!(storage[0] == 0x19 && storage[length + 1] == 0x27);
        let mut expected = vec![0u8; length];
        pattern(self.seed(handle), offset, &mut expected);
        assert!(
            storage[1..=length] == expected[..],
            "handle {handle} at {offset}"
        );
    }
    fn seed(&self, handle: u64) -> u64 {
        if handle == 456 {
            456
        } else {
            123 + self.state.revision.load(Ordering::SeqCst) * 1000
        }
    }
    /// Invalidates the reader and waits for the server to see the end.
    pub(crate) fn stop(self) {
        self.reader.invalidate();
        assert!(self.finished.wait(5.0), "the server saw the end");
    }
}
/// The server's side, until the reader ends the channel or a cut ends it.
fn serve(mut peer: UnixStream, state: &State) {
    while let Some((request, paths)) = next_request(&mut peer) {
        let operation = u32_at(&request, 8);
        let handle = u64_at(&request, 24);
        let offset = u64_at(&request, 40);
        let length = u64_at(&request, 48);
        let size = state.size.load(Ordering::SeqCst);
        let mut answer = response(&request);
        answer[24..32].copy_from_slice(&request[24..32]);
        put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
        put_u64(&mut answer, 48, size);
        put_u64(&mut answer, 56, size);
        match operation {
            protocol::TLShareOperationOpen => {
                let handle: u64 = std::str::from_utf8(&paths).unwrap().parse().unwrap();
                put_u64(&mut answer, 24, handle);
                peer.write_all(&answer).unwrap();
            }
            protocol::TLShareOperationRead => {
                assert!(offset <= size);
                state.reads.fetch_add(1, Ordering::SeqCst);
                state.longest.fetch_max(length, Ordering::SeqCst);
                *state.last.lock().unwrap() = (offset, length);
                // As the share server does, clamp to the file's current end,
                // which an alias may know to be nearer than this handle does.
                let length = length.min(size - offset);
                state.bytes.fetch_add(length, Ordering::SeqCst);
                put_u64(&mut answer, 40, length);
                peer.write_all(&answer).unwrap();
                let fault = if length > protocol::TLSharePayloadBytes as u64 {
                    state.fault.swap(0, Ordering::SeqCst)
                } else {
                    0
                };
                let seed = if handle == 456 {
                    456
                } else {
                    123 + state.revision.load(Ordering::SeqCst) * 1000
                };
                let mut payload = vec![0u8; protocol::TLSharePayloadBytes as usize];
                let (mut done, mut sequence) = (0, 0);
                while done < length {
                    let amount = (length - done).min(protocol::TLSharePayloadBytes as u64) as usize;
                    let bytes = &mut payload[..amount];
                    pattern(seed, offset + done, bytes);
                    let mut header = [0u8; size_of::<protocol::TLShareDataHeader>()];
                    put_u32(&mut header, 0, protocol::TLShareDataMagic as u32);
                    put_u32(&mut header, 4, protocol::TLShareProtocolVersion as u32);
                    header[8..16].copy_from_slice(&request[16..24]);
                    put_u64(&mut header, 16, sequence);
                    put_u64(&mut header, 24, offset + done);
                    put_u32(&mut header, 32, amount as u32);
                    seal(&mut header, bytes);
                    peer.write_all(&header).unwrap();
                    if sequence == 1 && fault == Refill::Corrupt as u8 {
                        bytes[amount / 2] ^= 1;
                    }
                    if sequence == 1 && fault == Refill::Cut as u8 {
                        // Half the frame, then the end of the stream from
                        // shutdown(2), which the reader's read must see
                        // while its control watch watches the channel. The
                        // server's end stays open until the files go, so
                        // the end the reader reads is the shutdown's, not a
                        // close's.
                        peer.write_all(&bytes[..amount / 2]).unwrap();
                        peer.shutdown(Shutdown::Write).unwrap();
                        *state.cut.lock().unwrap() = Some(peer);
                        return;
                    }
                    peer.write_all(bytes).unwrap();
                    done += amount as u64;
                    sequence += 1;
                }
            }
            protocol::TLShareOperationWrite => {
                assert!(handle == 789 && length == 1);
                put_u64(&mut answer, 40, 1);
                peer.write_all(&answer).unwrap();
                let mut header = [0u8; size_of::<protocol::TLShareDataHeader>()];
                peer.read_exact(&mut header).unwrap();
                let mut byte = [0u8];
                peer.read_exact(&mut byte).unwrap();
                assert!(header[8..16] == request[16..24] && u32_at(&header, 32) == 1);
                assert_eq!(u32_at(&header, 36), data_sum(&header, &byte));
                // Another handle of the same file sees the change.
                state.revision.fetch_add(1, Ordering::SeqCst);
                peer.write_all(&answer).unwrap();
            }
            protocol::TLShareOperationTruncate => {
                assert_eq!(handle, 789);
                state.size.store(length, Ordering::SeqCst);
                put_u64(&mut answer, 48, length);
                put_u64(&mut answer, 56, length);
                peer.write_all(&answer).unwrap();
            }
            protocol::TLShareOperationStat | protocol::TLShareOperationClose => {
                peer.write_all(&answer).unwrap();
            }
            operation => panic!("an unexpected request {operation}"),
        }
    }
}
