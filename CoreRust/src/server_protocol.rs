//! Server handshake validation, alongside the data-plane request parser.
use crate::{big_endian, protocol};
#[derive(Clone)]
pub(crate) struct Hello(pub(crate) [u8; size_of::<protocol::TLShareHelloWire>()]);
impl Hello {
    pub(crate) fn flags(&self) -> u32 {
        self.word(8)
    }
    pub(crate) fn reserved(&self) -> u32 {
        self.word(12)
    }
    pub(crate) fn trust(&self) -> [u8; 16] {
        self.0[32..48].try_into().unwrap()
    }
    pub(crate) fn identifier(&self) -> [u8; 16] {
        self.0[48..64].try_into().unwrap()
    }
    pub(crate) fn secret(&self) -> [u8; 32] {
        self.0[64..96].try_into().unwrap()
    }
    pub(crate) fn client_gid(&self) -> [u8; 16] {
        self.0[96..112].try_into().unwrap()
    }
    pub(crate) fn server_gid(&self) -> [u8; 16] {
        self.0[112..128].try_into().unwrap()
    }
    /// The ID of the link an attaching hello names; zero in any other.
    pub(crate) fn link(&self) -> [u8; 16] {
        self.0[128..144].try_into().unwrap()
    }
    /// Whether the hello opens a channel on a link that is up
    /// (`TLShareFlagAttach`), as every RDMA lane's does.
    pub(crate) fn attach(&self) -> bool {
        self.flags() as u64 & protocol::TLShareFlagAttach as u64 != 0
    }
    /// Whether the hello is a link hello (`TLShareFlagLink`): it makes a
    /// link, a proved queue pair with no channel, and asks for no session.
    pub(crate) fn linking(&self) -> bool {
        self.flags() as u64 & protocol::TLShareFlagLink as u64 != 0
    }
    /// The flags that say what session the hello asks for: all but
    /// `TLShareFlagAttach`, which an RDMA lane's hello carries beside them.
    /// A session's lanes carry the same ones.
    pub(crate) fn session_flags(&self) -> u32 {
        self.flags() & !(protocol::TLShareFlagAttach as u32)
    }
    pub(crate) fn metadata_only(&self) -> bool {
        self.flags() as u64 & protocol::TLShareFlagMetadataOnly as u64 != 0
    }
    pub(crate) fn striped(&self) -> bool {
        self.flags() as u64 & protocol::TLShareFlagStripedRead as u64 != 0
    }
    /// Whether the hello is a write lane's (`TLShareFlagWriteLane`): `lane`
    /// is then the read lane whose link it is on, and `lanes` the session's
    /// write lanes.
    pub(crate) fn write_lane(&self) -> bool {
        self.flags() as u64 & protocol::TLShareFlagWriteLane as u64 != 0
    }
    pub(crate) fn lane(&self) -> u32 {
        self.reserved() & 0xffff
    }
    pub(crate) fn lanes(&self) -> u32 {
        self.reserved() >> 16
    }
    pub(crate) fn writable(&self) -> bool {
        self.flags() as u64 & protocol::TLShareFlagReadWrite as u64 != 0
    }
    fn word(&self, at: usize) -> u32 {
        big_endian::u32_at(&self.0, at)
    }
    /// Whether the hello has one of the shapes a client sends: a metadata
    /// sibling, a write lane, a striped lane, or a plain session or query.
    /// A write lane is WriteLane with ReadWrite and no other flag but
    /// Attach, one of 1 to `TLShareMaximumReadLanes` lanes, with its
    /// session's ID and secret. Attach is not
    /// part of the shape: an RDMA lane's hello, one that is neither over
    /// TCP nor a query, carries it, with the ID of the link the lane
    /// attaches to, which is not zero. No other hello carries Attach, and
    /// each of them carries a zero link ID.
    ///
    /// A link hello is a shape of its own: Link with AccessQuery and
    /// RequireRDMA and no other flag, Attach included. So it has what a
    /// query that requires RDMA has, two valid GIDs, no lane, no session ID
    /// and no secret, and its link ID is zero. Link is taken on no other
    /// hello.
    pub(crate) fn valid(&self, share: &[u8; 16]) -> bool {
        let attach = self.attach();
        let linking = self.linking();
        let flags = (self.session_flags() & !(protocol::TLShareFlagLink as u32)) as u64;
        let reserved = self.word(12);
        let lanes = reserved >> 16;
        let lane = reserved & 0xffff;
        let striped = flags & protocol::TLShareFlagStripedRead as u64 != 0;
        let session = self.0[48..64].iter().any(|v| *v != 0);
        let secret = self.0[64..96].iter().any(|v| *v != 0);
        let metadata = flags & protocol::TLShareFlagMetadataOnly as u64 != 0;
        let write_lane = flags & protocol::TLShareFlagWriteLane as u64 != 0;
        let stripe_valid = if metadata {
            (flags == (protocol::TLShareFlagMetadataOnly | protocol::TLShareFlagBulkTCP) as u64
                || flags
                    == (protocol::TLShareFlagMetadataOnly
                        | protocol::TLShareFlagBulkTCP
                        | protocol::TLShareFlagReadWrite) as u64)
                && reserved == 0
                && session
                && secret
        } else if write_lane {
            flags == (protocol::TLShareFlagWriteLane | protocol::TLShareFlagReadWrite) as u64
                && (1..=protocol::TLShareMaximumReadLanes as u32).contains(&lanes)
                && lane < lanes
                && session
                && secret
        } else if striped {
            (flags == protocol::TLShareFlagStripedRead as u64
                || flags
                    == (protocol::TLShareFlagStripedRead | protocol::TLShareFlagReadWrite) as u64)
                && (2..=protocol::TLShareMaximumReadLanes as u32).contains(&lanes)
                && lane < lanes
                && if lane == 0 {
                    !session && !secret
                } else {
                    session && secret
                }
        } else {
            reserved == 0
        };
        let required = flags & protocol::TLShareFlagRequireRDMA as u64 != 0;
        let query = flags & protocol::TLShareFlagAccessQuery as u64 != 0;
        let tcp = flags & protocol::TLShareFlagBulkTCP as u64 != 0;
        let routes = flags & protocol::TLShareFlagRouteList as u64 != 0;
        let allowed = (protocol::TLShareFlagReadWrite
            | protocol::TLShareFlagResume
            | protocol::TLShareFlagBulkTCP
            | protocol::TLShareFlagAccessQuery
            | protocol::TLShareFlagRequireRDMA
            | protocol::TLShareFlagRouteList
            | protocol::TLShareFlagStripedRead
            | protocol::TLShareFlagMetadataOnly
            | protocol::TLShareFlagWriteLane) as u64;
        let gids = if !tcp && (!query || required) {
            protocol::gid_valid(&self.0[96..112]) && protocol::gid_valid(&self.0[112..128])
        } else {
            self.0[96..128].iter().all(|v| *v == 0)
        };
        self.word(0) as u64 == protocol::TLShareHelloMagic as u64
            && self.word(4) as u64 == protocol::TLShareProtocolVersion as u64
            && stripe_valid
            && flags & !allowed == 0
            && (!required || (query && !tcp))
            && (!routes
                || flags
                    == (protocol::TLShareFlagAccessQuery | protocol::TLShareFlagRouteList) as u64)
            && (!query
                || (flags & (protocol::TLShareFlagReadWrite | protocol::TLShareFlagResume) as u64
                    == 0
                    && !session
                    && !secret))
            && gids
            && attach == (!tcp && !query)
            && (!linking
                || (!attach
                    && flags
                        == (protocol::TLShareFlagAccessQuery | protocol::TLShareFlagRequireRDMA)
                            as u64))
            && attach == self.0[128..144].iter().any(|v| *v != 0)
            && self.0[32..48].iter().any(|v| *v != 0)
            && self.0[16..32] == *share
    }
}
impl Drop for Hello {
    fn drop(&mut self) {
        for byte in &mut self.0 {
            // SAFETY: exclusively owned complete hello; erase retained resume credentials.
            unsafe { std::ptr::write_volatile(byte, 0) };
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    fn hello(flags: u64) -> Hello {
        let mut wire = [0; size_of::<protocol::TLShareHelloWire>()];
        wire[0..4].copy_from_slice(&(protocol::TLShareHelloMagic as u32).to_be_bytes());
        wire[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
        wire[8..12].copy_from_slice(&(flags as u32).to_be_bytes());
        wire[16] = 1;
        wire[32] = 2;
        if flags & (protocol::TLShareFlagBulkTCP as u64 | protocol::TLShareFlagRouteList as u64)
            == 0
        {
            wire[96] = 1;
            wire[112] = 2;
        }
        Hello(wire)
    }
    #[test]
    fn hello_binds_route_mode_credentials_and_lane_geometry() {
        let mut share = [0; 16];
        share[0] = 1;
        let route =
            hello(protocol::TLShareFlagAccessQuery as u64 | protocol::TLShareFlagRouteList as u64);
        assert!(route.valid(&share));
        let mut bad = route.clone();
        bad.0[96] = 1;
        assert!(!bad.valid(&share));
        let query = hello(
            protocol::TLShareFlagAccessQuery as u64 | protocol::TLShareFlagRequireRDMA as u64,
        );
        assert!(query.valid(&share));
        let mut bad = query.clone();
        bad.0[112..128].fill(0);
        assert!(!bad.valid(&share));
        let mut bad = query.clone();
        bad.0[96] = 255;
        assert!(!bad.valid(&share));
        for flags in [protocol::TLShareFlagBulkTCP, protocol::TLShareFlagRouteList] {
            let mut bad = query.clone();
            let flags = query.word(8) | flags as u32;
            bad.0[8..12].copy_from_slice(&flags.to_be_bytes());
            assert!(!bad.valid(&share));
        }
        let mut bad = query;
        // The prior product protocol without metadata siblings fails before setup.
        bad.0[4..8].copy_from_slice(&19u32.to_be_bytes());
        assert!(!bad.valid(&share));
        let tcp = hello(protocol::TLShareFlagBulkTCP as u64);
        assert!(tcp.valid(&share));
        let mut bad = tcp;
        bad.0[112] = 1;
        assert!(!bad.valid(&share));
        for writable in [0, protocol::TLShareFlagReadWrite] {
            // A striped lane is an RDMA lane: it attaches to a link.
            let mut striped = hello(
                (protocol::TLShareFlagStripedRead | protocol::TLShareFlagAttach | writable) as u64,
            );
            striped.0[128] = 1;
            striped.0[12..16].copy_from_slice(&(2u32 << 16).to_be_bytes());
            assert!(striped.valid(&share));
            for flag in [protocol::TLShareFlagResume, protocol::TLShareFlagBulkTCP] {
                let mut bad = striped.clone();
                let flags = bad.word(8) | flag as u32;
                bad.0[8..12].copy_from_slice(&flags.to_be_bytes());
                assert!(!bad.valid(&share));
            }
            let mut bad = striped.clone();
            bad.0[12..16].copy_from_slice(&(5u32 << 16).to_be_bytes());
            assert!(!bad.valid(&share));
            striped.0[12..16].copy_from_slice(&((2u32 << 16) | 1).to_be_bytes());
            assert!(!striped.valid(&share));
            striped.0[48] = 1;
            striped.0[64] = 1;
            assert!(striped.valid(&share));
            striped.0[12..16].copy_from_slice(&((2u32 << 16) | 2).to_be_bytes());
            assert!(!striped.valid(&share));
        }
    }
    /// Attach is taken on an RDMA lane's hello, plain or striped, with a
    /// link ID that is not zero, and on no other hello: not over TCP, not
    /// on a query, and not on a metadata sibling. A link ID without Attach
    /// is refused, and so is Attach without one. An RDMA lane's hello
    /// without Attach is refused too: no lane brings a queue pair of its
    /// own.
    #[test]
    fn attach_names_a_link_on_an_rdma_lane_only() {
        const ATTACH: u64 = protocol::TLShareFlagAttach as u64;
        let mut share = [0; 16];
        share[0] = 1;
        let with = |flags: u64, link: Option<usize>| {
            let mut hello = hello(flags);
            if let Some(at) = link {
                hello.0[128 + at] = 1;
            }
            hello
        };
        let write = protocol::TLShareFlagReadWrite as u64;
        for flags in [0, write] {
            let attached = with(flags | ATTACH, Some(15));
            assert!(attached.valid(&share));
            assert!(attached.attach());
            assert_eq!(attached.session_flags() as u64, flags);
            let mut link = [0; 16];
            link[15] = 1;
            assert_eq!(attached.link(), link);
            assert!(with(flags | ATTACH, Some(0)).valid(&share));
            assert!(!with(flags | ATTACH, None).valid(&share));
            assert!(!with(flags, Some(15)).valid(&share));
            let plain = with(flags, None);
            assert!(!plain.valid(&share) && !plain.attach());
            assert_eq!(plain.link(), [0; 16]);
        }
        // A striped lane without Attach, whichever lane it is.
        for (lane, credentials) in [(0, false), (1, true)] {
            let mut striped = with(protocol::TLShareFlagStripedRead as u64, None);
            striped.0[12..16].copy_from_slice(&((2u32 << 16) | lane).to_be_bytes());
            if credentials {
                striped.0[48] = 1;
                striped.0[64] = 1;
            }
            assert!(!striped.valid(&share));
        }
        // Each lane of a striped session, with its own link or the same.
        for (lane, credentials) in [(0, false), (1, true)] {
            let stripe = protocol::TLShareFlagStripedRead as u64;
            let mut striped = with(stripe | ATTACH, Some(3));
            striped.0[12..16].copy_from_slice(&((2u32 << 16) | lane).to_be_bytes());
            if credentials {
                striped.0[48] = 1;
                striped.0[64] = 1;
            }
            assert!(striped.valid(&share));
            assert_eq!(striped.session_flags() as u64, stripe);
            striped.0[128..144].fill(0);
            assert!(!striped.valid(&share));
        }
        let tcp = protocol::TLShareFlagBulkTCP as u64;
        let query = protocol::TLShareFlagAccessQuery as u64;
        // The fixture's hello carries GIDs unless it is over TCP or asks
        // for the routes, as each of these shapes wants.
        for flags in [
            tcp,
            query | tcp,
            query | protocol::TLShareFlagRequireRDMA as u64,
            query | protocol::TLShareFlagRouteList as u64,
        ] {
            assert!(with(flags, None).valid(&share), "flags {flags:#x}");
            for link in [None, Some(7)] {
                assert!(
                    !with(flags | ATTACH, link).valid(&share),
                    "flags {flags:#x}"
                );
            }
            assert!(!with(flags, Some(7)).valid(&share), "flags {flags:#x}");
        }
        let sibling = protocol::TLShareFlagMetadataOnly as u64 | tcp;
        for (flags, link) in [
            (sibling, None),
            (sibling | ATTACH, Some(7)),
            (sibling, Some(7)),
        ] {
            let mut hello = with(flags, link);
            hello.0[48] = 3;
            hello.0[64] = 4;
            assert_eq!(hello.valid(&share), flags == sibling && link.is_none());
        }
    }
    /// A link hello is Link with AccessQuery and RequireRDMA, two valid
    /// GIDs and nothing else: no other flag, no link ID, no lane, no
    /// session ID and no secret. Link without both of the other two is
    /// refused.
    #[test]
    fn a_link_hello_is_a_query_that_requires_rdma_and_nothing_else() {
        const LINK: u64 = protocol::TLShareFlagLink as u64;
        let mut share = [0; 16];
        share[0] = 1;
        let query = protocol::TLShareFlagAccessQuery as u64;
        let require = protocol::TLShareFlagRequireRDMA as u64;
        let link = hello(query | require | LINK);
        assert!(link.valid(&share));
        assert!(link.linking() && !link.attach());
        assert_eq!(link.link(), [0; 16]);
        assert!(!hello(query | require).linking());
        for flags in [LINK, LINK | query, LINK | require] {
            assert!(!hello(flags).valid(&share), "flags {flags:#x}");
        }
        for flag in [
            protocol::TLShareFlagReadWrite,
            protocol::TLShareFlagResume,
            protocol::TLShareFlagBulkTCP,
            protocol::TLShareFlagRouteList,
            protocol::TLShareFlagStripedRead,
            protocol::TLShareFlagMetadataOnly,
            protocol::TLShareFlagAttach,
            protocol::TLShareFlagWriteLane,
            1 << 11,
        ] {
            let mut bad = hello(query | require | LINK | flag as u64);
            // Whatever the fixture leaves out for the flag, the GIDs are
            // there, and Attach has its link ID.
            bad.0[96] = 1;
            bad.0[112] = 2;
            assert!(!bad.valid(&share), "flag {flag:#x}");
            bad.0[128] = 1;
            assert!(!bad.valid(&share), "flag {flag:#x}");
        }
        // A link ID, a lane, a session ID, a secret, or a GID that is none.
        for at in [128, 143, 12, 15, 48, 64] {
            let mut bad = link.clone();
            bad.0[at] = 1;
            assert!(!bad.valid(&share), "byte {at}");
        }
        for range in [96..112, 112..128] {
            let mut bad = link.clone();
            bad.0[range].fill(0);
            assert!(!bad.valid(&share));
        }
    }
    /// A write lane's hello is WriteLane with ReadWrite and Attach and no
    /// other flag, one of 1 to four lanes, with its session's ID and secret,
    /// two valid GIDs and its link's ID. A session with one read lane has
    /// one write lane, which a striped lane's count of at least two does
    /// not allow.
    #[test]
    fn a_write_lane_hello_is_writable_attached_and_carries_its_session() {
        const ATTACH: u64 = protocol::TLShareFlagAttach as u64;
        const WRITE_LANE: u64 = protocol::TLShareFlagWriteLane as u64;
        let write = protocol::TLShareFlagReadWrite as u64;
        let mut share = [0; 16];
        share[0] = 1;
        let lane = |flags: u64, lanes: u32, lane: u32| {
            let mut hello = hello(flags);
            hello.0[12..16].copy_from_slice(&(lanes << 16 | lane).to_be_bytes());
            hello.0[48] = 3;
            hello.0[64] = 4;
            hello.0[128] = 1;
            hello
        };
        let flags = WRITE_LANE | write | ATTACH;
        for lanes in 1..=protocol::TLShareMaximumReadLanes as u32 {
            for index in 0..lanes {
                let taken = lane(flags, lanes, index);
                assert!(taken.valid(&share), "lane {index} of {lanes}");
                assert!(taken.write_lane() && taken.writable() && taken.attach());
                assert_eq!((taken.lanes(), taken.lane()), (lanes, index));
            }
            assert!(
                !lane(flags, lanes, lanes).valid(&share),
                "lane {lanes} of {lanes}"
            );
        }
        assert!(!lane(flags, 0, 0).valid(&share), "no lanes");
        assert!(!lane(flags, protocol::TLShareMaximumReadLanes as u32 + 1, 0).valid(&share));
        // Not read-only, not without Attach, and with no other flag.
        assert!(!lane(WRITE_LANE | ATTACH, 1, 0).valid(&share));
        assert!(!lane(WRITE_LANE | write, 1, 0).valid(&share));
        for flag in [
            protocol::TLShareFlagResume,
            protocol::TLShareFlagBulkTCP,
            protocol::TLShareFlagAccessQuery,
            protocol::TLShareFlagRequireRDMA,
            protocol::TLShareFlagRouteList,
            protocol::TLShareFlagStripedRead,
            protocol::TLShareFlagMetadataOnly,
            protocol::TLShareFlagLink,
            1 << 11,
        ] {
            let mut bad = lane(flags | flag as u64, 1, 0);
            // Whatever the fixture leaves out for the flag, the GIDs are
            // there.
            bad.0[96] = 1;
            bad.0[112] = 2;
            assert!(!bad.valid(&share), "flag {flag:#x}");
        }
        // No session ID, no secret, no link ID, or a GID that is none.
        for range in [48..64, 64..96, 128..144, 96..112, 112..128] {
            let mut bad = lane(flags, 2, 1);
            bad.0[range].fill(0);
            assert!(!bad.valid(&share));
        }
        // A plain or striped hello is no write lane.
        assert!(!lane(write | ATTACH, 0, 0).write_lane());
    }
    #[test]
    fn metadata_hello_requires_exact_attached_tls_role() {
        let mut share = [0; 16];
        share[0] = 1;
        for writable in [0, protocol::TLShareFlagReadWrite] {
            let mut h = hello(
                (protocol::TLShareFlagMetadataOnly | protocol::TLShareFlagBulkTCP | writable)
                    as u64,
            );
            h.0[48] = 3;
            h.0[64] = 4;
            assert!(h.valid(&share));
            for flag in [
                protocol::TLShareFlagResume,
                protocol::TLShareFlagAccessQuery,
                protocol::TLShareFlagRequireRDMA,
                protocol::TLShareFlagRouteList,
                protocol::TLShareFlagStripedRead,
            ] {
                let mut bad = h.clone();
                bad.0[8..12]
                    .copy_from_slice(&((h.flags() as u64 | flag as u64) as u32).to_be_bytes());
                assert!(!bad.valid(&share));
            }
            for range in [48..64, 64..96] {
                let mut bad = h.clone();
                bad.0[range].fill(0);
                assert!(!bad.valid(&share));
            }
            for at in [12, 96, 112] {
                let mut bad = h.clone();
                bad.0[at] = 1;
                assert!(!bad.valid(&share));
            }
            let mut bad = h.clone();
            bad.0[8..12].copy_from_slice(
                &((protocol::TLShareFlagMetadataOnly | writable) as u32).to_be_bytes(),
            );
            assert!(!bad.valid(&share));
        }
    }
    const READ_WRITE: u32 = protocol::TLShareFlagReadWrite as u32;
    const RESUME: u32 = protocol::TLShareFlagResume as u32;
    const TCP: u32 = protocol::TLShareFlagBulkTCP as u32;
    const QUERY: u32 = protocol::TLShareFlagAccessQuery as u32;
    const REQUIRE: u32 = protocol::TLShareFlagRequireRDMA as u32;
    const ROUTES: u32 = protocol::TLShareFlagRouteList as u32;
    const STRIPED: u32 = protocol::TLShareFlagStripedRead as u32;
    const METADATA: u32 = protocol::TLShareFlagMetadataOnly as u32;
    const ATTACH: u32 = protocol::TLShareFlagAttach as u32;
    const LINK: u32 = protocol::TLShareFlagLink as u32;
    const WRITE_LANE: u32 = protocol::TLShareFlagWriteLane as u32;
    /// A hello's two GIDs: both valid, both zero, or not valid and not both
    /// zero.
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Gids {
        Valid,
        Zero,
        ClientBroadcast,
        ServerZero,
        /// Both zero but for one byte anywhere in them.
        Stray,
    }
    /// The bytes a hello is made of: the share's ID, where a wrong one
    /// differs from it, a trust ID, a session ID and secret, two valid GIDs,
    /// a stray GID byte and a link ID. Each identifier, secret and GID is
    /// nonzero, with all its bytes drawn or with one, anywhere in it.
    #[derive(Clone, Copy, Debug)]
    struct Bytes {
        share: [u8; 16],
        other: (usize, u8),
        trust: [u8; 16],
        session: [u8; 16],
        secret: [u8; 32],
        client: [u8; 16],
        server: [u8; 16],
        stray: (usize, u8),
        link: [u8; 16],
    }
    /// `N` bytes that are not all zero: any bytes, or one byte anywhere.
    fn nonzero<const N: usize>() -> impl Strategy<Value = [u8; N]> {
        let place = || (0..N, 1..=u8::MAX);
        prop_oneof![
            (prop::array::uniform::<_, N>(any::<u8>()), place()).prop_map(
                |(mut bytes, (at, value))| {
                    bytes[at] = value;
                    bytes
                }
            ),
            place().prop_map(|(at, value)| {
                let mut bytes = [0; N];
                bytes[at] = value;
                bytes
            }),
        ]
    }
    /// A GID gid_valid takes: not all zero and not starting with 0xff.
    fn gid() -> impl Strategy<Value = [u8; 16]> {
        nonzero::<16>().prop_map(|mut gid| {
            gid[0] = gid[0].min(0xfe);
            gid
        })
    }
    fn bytes() -> impl Strategy<Value = Bytes> {
        (
            (nonzero::<16>(), (0..16_usize, 1..=u8::MAX)),
            (nonzero::<16>(), nonzero::<16>(), nonzero::<32>()),
            (gid(), gid(), (0..32_usize, 1..=u8::MAX), nonzero::<16>()),
        )
            .prop_map(
                |((share, other), (trust, session, secret), (client, server, stray, link))| Bytes {
                    share,
                    other,
                    trust,
                    session,
                    secret,
                    client,
                    server,
                    stray,
                    link,
                },
            )
    }
    /// The parts of a hello the server's rules read.
    #[derive(Clone, Copy, Debug)]
    struct Fields {
        magic: bool,
        version: bool,
        flags: u32,
        reserved: u32,
        session: bool,
        secret: bool,
        gids: Gids,
        trust: bool,
        share: bool,
        /// The hello carries a link ID.
        link: bool,
    }
    impl Fields {
        fn hello(&self, bytes: &Bytes) -> Hello {
            let mut wire = [0; size_of::<protocol::TLShareHelloWire>()];
            let magic = protocol::TLShareHelloMagic as u32 ^ u32::from(!self.magic);
            let version = protocol::TLShareProtocolVersion as u32 + u32::from(!self.version);
            for (at, value) in [
                (0, magic),
                (4, version),
                (8, self.flags),
                (12, self.reserved),
            ] {
                wire[at..at + 4].copy_from_slice(&value.to_be_bytes());
            }
            wire[16..32].copy_from_slice(&bytes.share);
            if !self.share {
                wire[16 + bytes.other.0] ^= bytes.other.1;
            }
            for (on, range, value) in [
                (self.trust, 32..48, &bytes.trust[..]),
                (self.session, 48..64, &bytes.session[..]),
                (self.secret, 64..96, &bytes.secret[..]),
            ] {
                if on {
                    wire[range].copy_from_slice(value);
                }
            }
            let (client, server) = match self.gids {
                Gids::Valid => (bytes.client, bytes.server),
                Gids::Zero | Gids::Stray => ([0; 16], [0; 16]),
                Gids::ClientBroadcast => {
                    let mut client = bytes.client;
                    client[0] = 0xff;
                    (client, bytes.server)
                }
                Gids::ServerZero => (bytes.client, [0; 16]),
            };
            wire[96..112].copy_from_slice(&client);
            wire[112..128].copy_from_slice(&server);
            if self.gids == Gids::Stray {
                wire[96 + bytes.stray.0] = bytes.stray.1;
            }
            if self.link {
                wire[128..144].copy_from_slice(&bytes.link);
            }
            Hello(wire)
        }
        /// Whether the server takes the hello, by the shapes a client sends,
        /// each with the magic, the version, a trust ID and the share's ID:
        /// a metadata sibling, a striped lane, a write lane, or a plain
        /// session or query.
        /// Attach is no part of a shape: it goes with a link ID, on every
        /// hello that is neither over TCP nor a query and on no other, and
        /// a hello without it carries no link ID. A link hello is a shape
        /// of its own.
        fn taken(&self) -> bool {
            let (lanes, lane) = (self.reserved >> 16, self.reserved & 0xffff);
            let has = |flag: u32| self.flags & flag != 0;
            let flags = self.flags & !ATTACH;
            // A link hello: a query that requires RDMA, with Link and no
            // other flag, so with valid GIDs and nothing else.
            let linking = flags == QUERY | REQUIRE | LINK
                && self.reserved == 0
                && !self.session
                && !self.secret
                && self.gids == Gids::Valid;
            let attached = self.link == has(ATTACH) && has(ATTACH) == !(has(TCP) || has(QUERY));
            // A metadata sibling: read-only or writable over TCP, with its
            // session's ID and secret, no lane and no GIDs.
            let sibling = [METADATA | TCP, METADATA | TCP | READ_WRITE].contains(&flags)
                && self.reserved == 0
                && self.session
                && self.secret
                && self.gids == Gids::Zero;
            // A striped lane of 2 to TLShareMaximumReadLanes, over RDMA:
            // lane 0 opens the session, the others join it with its ID and
            // secret.
            let striped = [STRIPED, STRIPED | READ_WRITE].contains(&flags)
                && (2..=protocol::TLShareMaximumReadLanes as u32).contains(&lanes)
                && lane < lanes
                && self.session == (lane != 0)
                && self.secret == (lane != 0)
                && self.gids == Gids::Valid;
            // A plain session or query: no lane; RequireRDMA only on a query
            // not over TCP; RouteList only as a bare route query; a query
            // neither writes nor resumes and has no credentials; GIDs valid
            // over RDMA, except on a query that does not require it, and
            // zero otherwise.
            let rdma = !has(TCP) && (!has(QUERY) || has(REQUIRE));
            let plain = self.reserved == 0
                && flags & !(READ_WRITE | RESUME | TCP | QUERY | REQUIRE | ROUTES) == 0
                && (!has(REQUIRE) || (has(QUERY) && !has(TCP)))
                && (!has(ROUTES) || flags == QUERY | ROUTES)
                && (!has(QUERY)
                    || !(has(READ_WRITE) || has(RESUME) || self.session || self.secret))
                && self.gids == if rdma { Gids::Valid } else { Gids::Zero };
            // A write lane of 1 to TLShareMaximumReadLanes, over RDMA:
            // writable, with its session's ID and secret.
            let write_lane = flags == WRITE_LANE | READ_WRITE
                && (1..=protocol::TLShareMaximumReadLanes as u32).contains(&lanes)
                && lane < lanes
                && self.session
                && self.secret
                && self.gids == Gids::Valid;
            self.magic
                && self.version
                && self.trust
                && self.share
                && attached
                && (sibling || striped || plain || linking || write_lane)
        }
    }
    /// One part of a hello changed.
    #[derive(Clone, Copy, Debug)]
    enum Change {
        Flag(u32),
        Reserved(u32),
        Session,
        Secret,
        Gids(Gids),
        Magic,
        Version,
        Trust,
        Share,
        Link,
    }
    /// A hello of each shape a client sends, with a striped one's and a
    /// write lane's lane count
    /// drawn from none to one past the most, an RDMA lane's with and
    /// without Attach and its link ID, and a link hello among the queries,
    /// then up to two changes.
    fn fields() -> impl Strategy<Value = Fields> {
        let valid = Fields {
            magic: true,
            version: true,
            flags: 0,
            reserved: 0,
            session: false,
            secret: false,
            gids: Gids::Valid,
            trust: true,
            share: true,
            link: false,
        };
        let writable = || prop_oneof![Just(0), Just(READ_WRITE)];
        let sibling = writable().prop_map(move |writable| Fields {
            flags: METADATA | TCP | writable,
            session: true,
            secret: true,
            gids: Gids::Zero,
            ..valid
        });
        let striped = (
            writable(),
            0..=protocol::TLShareMaximumReadLanes as u32 + 1,
            any::<bool>(),
        )
            .prop_flat_map(|(writable, lanes, attach)| {
                (Just(writable), Just(lanes), 0..lanes.max(1), Just(attach))
            })
            .prop_map(move |(writable, lanes, lane, attach)| Fields {
                flags: STRIPED | writable | if attach { ATTACH } else { 0 },
                reserved: lanes << 16 | lane,
                session: lane != 0,
                secret: lane != 0,
                link: attach,
                ..valid
            });
        let write_lane = (
            writable(),
            0..=protocol::TLShareMaximumReadLanes as u32 + 1,
            any::<bool>(),
        )
            .prop_flat_map(|(writable, lanes, attach)| {
                (Just(writable), Just(lanes), 0..lanes.max(1), Just(attach))
            })
            .prop_map(move |(writable, lanes, lane, attach)| Fields {
                flags: WRITE_LANE | writable | if attach { ATTACH } else { 0 },
                reserved: lanes << 16 | lane,
                session: true,
                secret: true,
                link: attach,
                ..valid
            });
        let session = (
            prop::sample::select(vec![0, READ_WRITE, RESUME, READ_WRITE | RESUME]),
            any::<bool>(),
            any::<bool>(),
            any::<bool>(),
            any::<bool>(),
        )
            .prop_map(move |(flags, tcp, session, secret, attach)| {
                // Only an RDMA lane's hello attaches.
                let attach = attach && !tcp;
                Fields {
                    flags: flags | if tcp { TCP } else { 0 } | if attach { ATTACH } else { 0 },
                    session,
                    secret,
                    gids: if tcp { Gids::Zero } else { Gids::Valid },
                    link: attach,
                    ..valid
                }
            });
        let query = prop::sample::select(vec![
            (QUERY, Gids::Zero),
            (QUERY | TCP, Gids::Zero),
            (QUERY | REQUIRE, Gids::Valid),
            (QUERY | REQUIRE | LINK, Gids::Valid),
            (QUERY | ROUTES, Gids::Zero),
        ])
        .prop_map(move |(flags, gids)| Fields {
            flags,
            gids,
            ..valid
        });
        let change = prop_oneof![
            6 => (0..11_u32).prop_map(|bit| Change::Flag(1 << bit)),
            1 => (11..32_u32).prop_map(|bit| Change::Flag(1 << bit)),
            2 => Just(Change::Link),
            2 => prop_oneof![
                (0..=5_u32, 0..=5_u32).prop_map(|(lanes, lane)| lanes << 16 | lane),
                any::<u32>(),
            ]
            .prop_map(Change::Reserved),
            2 => Just(Change::Session),
            2 => Just(Change::Secret),
            2 => prop::sample::select(vec![
                Gids::Valid,
                Gids::Zero,
                Gids::ClientBroadcast,
                Gids::ServerZero,
                Gids::Stray,
            ])
            .prop_map(Change::Gids),
            1 => prop::sample::select(vec![
                Change::Magic,
                Change::Version,
                Change::Trust,
                Change::Share,
            ]),
        ];
        (
            prop_oneof![sibling, striped, write_lane, session, query],
            prop::collection::vec(change, 0..3),
        )
            .prop_map(|(mut fields, changes)| {
                for change in changes {
                    match change {
                        Change::Flag(flag) => fields.flags ^= flag,
                        Change::Reserved(reserved) => fields.reserved = reserved,
                        Change::Session => fields.session = !fields.session,
                        Change::Secret => fields.secret = !fields.secret,
                        Change::Gids(gids) => fields.gids = gids,
                        Change::Magic => fields.magic = false,
                        Change::Version => fields.version = false,
                        Change::Trust => fields.trust = false,
                        Change::Share => fields.share = false,
                        Change::Link => fields.link = !fields.link,
                    }
                }
                fields
            })
    }
    crate::property::properties! {
        cases = 4096;
        /// The server takes a hello exactly when it has one of the shapes a
        /// client sends: each shape's hellos, and the same with a flag, the
        /// lane geometry, a credential, the GIDs, the link ID or an identity
        /// changed, with any bytes in its identifiers, credentials, GIDs and
        /// link ID.
        #[test]
        fn hellos_are_taken_by_their_shape(fields in fields(), bytes in bytes()) {
            prop_assert_eq!(fields.hello(&bytes).valid(&bytes.share), fields.taken());
        }
    }
}
