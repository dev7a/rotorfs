//! The wire's values and records against literal numbers. protocol.rs and
//! broker.rs declare each record as Core's header declares it; these tests pin
//! its fields' offsets, and the values, to literals and check that the Rust
//! codecs place each pinned field at its record's offset. The server's records
//! are checked at the same offsets where their tests run the server: its
//! config in server/owner_tests.rs, its responses in server/metadata_tests.rs
//! and its listing entries in filesystem_tests.rs. CoreRust/tests/protocol.rs
//! stays the independent byte
//! oracle. The client's hello and its reading of the config and of response
//! generations run only inside the reader I/O paths that
//! CoreRust/tests/reader_session drives over wire peers, which write and check
//! these records at their offsets, as the volume concurrency suite's fixture
//! (Tests/RotorFSVolumeConcurrencyFixture.swift) does through the C structs.
//! broker_tests.rs reads the broker's requests and resume report off a real
//! listener.
use crate::{
    big_endian::{put_u32, put_u64, u32_at, u64_at},
    broker, cell,
    frame::DataHeader,
    protocol, response,
    server_protocol::Hello,
};
use std::mem::offset_of;

const MIB: u64 = 1024 * 1024;

fn fill(bytes: &mut [u8], at: usize, length: usize, value: u8) {
    bytes[at..][..length].fill(value);
}
/// The codecs take the checksum as a parameter; any function that sees every
/// byte before the checksum field serves.
fn checksum(bytes: &[u8]) -> u32 {
    bytes.iter().fold(0x811c_9dc5, |hash, &byte| {
        (hash ^ u32::from(byte)).wrapping_mul(0x0100_0193)
    })
}

#[test]
fn share_version_geometry_and_limits() {
    assert_eq!(protocol::TLShareProtocolVersion, 34);
    assert_eq!(protocol::TLShareReadStripeBytes as u64, 4 * MIB);
    assert_eq!(protocol::TLShareFrameBytes, 4096);
    assert_eq!(protocol::TLShareSlotFrames, 257);
    assert_eq!(protocol::TLShareSlotBytes, 257 * 4096);
    assert_eq!(protocol::TLSharePayloadBytes as u64, MIB);
    assert_eq!(protocol::TLShareDepth, 3);
    assert_eq!(protocol::TLShareAckEveryBatches, 4);
    assert_eq!(protocol::TLShareWindowMessages, 12);
    assert_eq!(protocol::TLRangeAckEveryBatches, 8);
    assert_eq!(protocol::TLRangeWindowMessages, 24);
    assert_eq!(protocol::TLShareBufferBankCount, 8);
    assert_eq!(protocol::TLShareMaximumReadBytes as u64, 1024 * MIB);
    assert_eq!(protocol::TLShareMaximumWriteBytes as u64, 1024 * MIB);
    assert_eq!(
        protocol::TLShareMaximumReadBytes / protocol::TLSharePayloadBytes,
        1024
    );
    const {
        assert!(
            protocol::TLShareMaximumReadBytes
                > protocol::TLShareWindowMessages * protocol::TLSharePayloadBytes
        )
    };
    assert_eq!(protocol::TLShareMaximumRetries, 3);
    assert_eq!(protocol::TLShareMaximumWriteExtents, 4096);
}

/// Share opcode 16 polls the serving Mac's folder change journal. The server
/// fills its reply and its entries, each a 16-byte head and its name, in
/// server/metadata_tests.rs and the reader parses them in
/// reader_metadata.rs's tests, both at these offsets. The most entries, each
/// with the longest name, fit one payload.
#[test]
fn changes_constants_and_reply_offsets() {
    assert_eq!(protocol::TLShareOperationChanges, 16);
    assert_eq!(protocol::TLShareChangesReset, 1);
    assert_eq!(protocol::TLShareMaximumChanges, 1024);
    assert_eq!(protocol::TLShareChangeSubtree, 1);
    assert_eq!(protocol::TLShareChangeGone, 2);
    assert_eq!(size_of::<protocol::TLShareChangeWire>(), 16);
    assert_eq!(offset_of!(protocol::TLShareChangeWire, inode), 0);
    assert_eq!(offset_of!(protocol::TLShareChangeWire, flags), 8);
    assert_eq!(offset_of!(protocol::TLShareChangeWire, nameLength), 12);
    const {
        assert!(
            (size_of::<protocol::TLShareChangeWire>() + protocol::NAME_MAX as usize)
                * protocol::TLShareMaximumChanges as usize
                <= protocol::TLSharePayloadBytes as usize
        )
    };
    assert_eq!(offset_of!(protocol::TLShareResponseWire, handle), 24);
    assert_eq!(
        offset_of!(protocol::TLShareResponseWire, bytesTransferred),
        40
    );
    assert_eq!(offset_of!(protocol::TLShareResponseWire, size), 48);
    assert_eq!(offset_of!(protocol::TLShareResponseWire, mode), 80);
    assert_eq!(
        offset_of!(protocol::TLShareResponseWire, payloadLength),
        108
    );
}

#[test]
fn share_flags_and_transports() {
    assert_eq!(protocol::TLShareFlagMetadataOnly, 1 << 7);
    assert_eq!(protocol::TLShareFlagResume, 1 << 1);
    assert_eq!(protocol::TLShareFlagBulkTCP, 1 << 2);
    assert_eq!(protocol::TLShareFlagAccessQuery, 1 << 3);
    assert_eq!(protocol::TLShareFlagRequireRDMA, 1 << 4);
    assert_eq!(protocol::TLShareFlagRouteList, 1 << 5);
    assert_eq!(protocol::TLShareTransportRDMA, 1);
    assert_eq!(protocol::TLShareTransportTCP, 2);
}

/// The doorbell that wakes an RDMA lane's server, how long the server polls
/// before it sleeps on TLS, and how long a client is idle before it rings.
#[test]
fn doorbell_constants() {
    assert_eq!(protocol::TLShareOperationDoorbell, 19);
    assert_eq!(
        (
            protocol::TLShareUplinkKeepWarmMilliseconds,
            protocol::TLShareUplinkDoorbellMilliseconds
        ),
        (1000, 500)
    );
}

/// The fixed-length cell: its magic, lengths and depths, and its kinds,
/// flags and operations. Sixty receives of 17 frames are 1,020 of the
/// receive ring's 1,024.
#[test]
fn cell_constants() {
    assert_eq!(protocol::TLShareCellMagic, 0x544c534c);
    assert_eq!(
        (
            protocol::TLShareCellHeaderBytes,
            protocol::TLShareCellPayloadBytes,
            protocol::TLShareCellBytes,
            protocol::TLShareCellSlotBytes
        ),
        (64, 65_536, 65_600, 69_632)
    );
    assert_eq!(
        (
            protocol::TLShareCellReceiveDepth,
            protocol::TLShareCellSendDepth
        ),
        (60, 48)
    );
    assert_eq!(
        protocol::TLShareCellSlotBytes / protocol::TLShareFrameBytes
            * protocol::TLShareCellReceiveDepth,
        1020
    );
    assert_eq!(
        (
            protocol::TLShareCellKindRequest,
            protocol::TLShareCellKindData,
            protocol::TLShareCellKindAck,
            protocol::TLShareCellKindFinal,
            protocol::TLShareCellKindCancel
        ),
        (1, 2, 3, 4, 5)
    );
    assert_eq!(
        (
            protocol::TLShareCellPayloadChecked,
            protocol::TLShareCellRefused
        ),
        (1, 2)
    );
    assert_eq!(
        (
            protocol::TLShareCellOperationBatch,
            protocol::TLShareCellOperationRead,
            protocol::TLShareCellOperationWrite
        ),
        (1, 2, 3)
    );
}

#[test]
fn cell_record_offsets() {
    assert_eq!(size_of::<protocol::TLShareCellHeader>(), 64);
    assert_eq!(offset_of!(protocol::TLShareCellHeader, magic), 0);
    assert_eq!(offset_of!(protocol::TLShareCellHeader, version), 4);
    assert_eq!(offset_of!(protocol::TLShareCellHeader, kind), 8);
    assert_eq!(offset_of!(protocol::TLShareCellHeader, channel), 12);
    assert_eq!(offset_of!(protocol::TLShareCellHeader, requestID), 16);
    assert_eq!(offset_of!(protocol::TLShareCellHeader, sequence), 24);
    assert_eq!(offset_of!(protocol::TLShareCellHeader, offset), 32);
    assert_eq!(offset_of!(protocol::TLShareCellHeader, payloadBytes), 40);
    assert_eq!(offset_of!(protocol::TLShareCellHeader, flags), 44);
    assert_eq!(offset_of!(protocol::TLShareCellHeader, status), 48);
    assert_eq!(offset_of!(protocol::TLShareCellHeader, linkSequence), 52);
    assert_eq!(offset_of!(protocol::TLShareCellHeader, payloadChecksum), 56);
    assert_eq!(offset_of!(protocol::TLShareCellHeader, checksum), 60);
    assert_eq!(size_of::<protocol::TLShareCellRequest>(), 320);
    assert_eq!(offset_of!(protocol::TLShareCellRequest, operation), 0);
    assert_eq!(offset_of!(protocol::TLShareCellRequest, count), 4);
    assert_eq!(offset_of!(protocol::TLShareCellRequest, handle), 8);
    assert_eq!(offset_of!(protocol::TLShareCellRequest, offset), 16);
    assert_eq!(offset_of!(protocol::TLShareCellRequest, length), 24);
    assert_eq!(offset_of!(protocol::TLShareCellRequest, entries), 32);
}

#[test]
fn session_record_offsets() {
    assert_eq!(offset_of!(protocol::TLShareConfigWire, magic), 0);
    assert_eq!(offset_of!(protocol::TLShareConfigWire, version), 4);
    assert_eq!(offset_of!(protocol::TLShareConfigWire, status), 8);
    assert_eq!(offset_of!(protocol::TLShareConfigWire, grantedFlags), 12);
    assert_eq!(offset_of!(protocol::TLShareConfigWire, slotBytes), 16);
    assert_eq!(offset_of!(protocol::TLShareConfigWire, depth), 20);
    assert_eq!(offset_of!(protocol::TLShareConfigWire, maximumRetries), 24);
    assert_eq!(offset_of!(protocol::TLShareConfigWire, ackEveryBatches), 28);
    assert_eq!(offset_of!(protocol::TLShareConfigWire, nameLength), 32);
    assert_eq!(offset_of!(protocol::TLShareConfigWire, linkID), 36);
    assert_eq!(offset_of!(protocol::TLShareConfigWire, shareName), 52);
    assert_eq!(
        offset_of!(protocol::TLShareConfigWire, selectedTransport),
        116
    );
    assert_eq!(offset_of!(protocol::TLShareConfigWire, channel), 120);
    assert_eq!(size_of::<protocol::TLShareConfigWire>(), 204);
    assert_eq!(offset_of!(protocol::TLShareRequestWire, handle), 24);
    assert_eq!(offset_of!(protocol::TLShareRequestWire, generation), 32);
    assert_eq!(offset_of!(protocol::TLShareResponseWire, handle), 24);
    assert_eq!(offset_of!(protocol::TLShareResponseWire, generation), 32);
    assert_eq!(offset_of!(protocol::TLShareDataHeader, sequence), 16);
    assert_eq!(offset_of!(protocol::TLShareDataHeader, logicalOffset), 24);
    assert_eq!(offset_of!(protocol::TLShareDirectoryEntryWire, uid), 16);
    assert_eq!(
        offset_of!(protocol::TLShareDirectoryEntryWire, parentID),
        56
    );
}

#[test]
fn handshake_record_offsets() {
    assert_eq!(offset_of!(protocol::TLShareHelloWire, requestedFlags), 8);
    assert_eq!(offset_of!(protocol::TLShareHelloWire, shareID), 16);
    assert_eq!(offset_of!(protocol::TLShareHelloWire, trustID), 32);
    assert_eq!(offset_of!(protocol::TLShareHelloWire, sessionID), 48);
    assert_eq!(offset_of!(protocol::TLShareHelloWire, sessionSecret), 64);
    assert_eq!(offset_of!(protocol::TLShareHelloWire, clientGID), 96);
    assert_eq!(offset_of!(protocol::TLShareHelloWire, serverGID), 112);
    assert_eq!(offset_of!(protocol::TLShareHelloWire, linkID), 128);
    assert_eq!(size_of::<protocol::TLShareHelloWire>(), 144);
    assert_eq!(protocol::TLShareLinkIDBytes, 16);
    assert_eq!(protocol::TLShareFlagAttach, 1 << 8);
    assert_eq!(protocol::TLShareFlagLink, 1 << 9);
    assert_eq!(offset_of!(protocol::TLShareRDMAProofWire, nonce), 16);
    assert_eq!(offset_of!(protocol::TLShareRDMAProofWire, clientGID), 48);
    assert_eq!(offset_of!(protocol::TLShareRDMAProofWire, serverGID), 64);
    assert_eq!(offset_of!(protocol::TLShareConfigWire, shareID), 124);
    assert_eq!(offset_of!(protocol::TLShareConfigWire, trustID), 140);
    assert_eq!(offset_of!(protocol::TLShareConfigWire, sessionID), 156);
    assert_eq!(offset_of!(protocol::TLShareConfigWire, sessionSecret), 172);
    assert_eq!(offset_of!(protocol::TLShareRDMARouteListWire, magic), 0);
    assert_eq!(offset_of!(protocol::TLShareRDMARouteListWire, version), 4);
    assert_eq!(offset_of!(protocol::TLShareRDMARouteListWire, count), 8);
    assert_eq!(offset_of!(protocol::TLShareRDMARouteListWire, reserved), 12);
    assert_eq!(offset_of!(protocol::TLShareRDMARouteListWire, gids), 16);
    assert_eq!(size_of::<protocol::TLShareRDMARouteListWire>(), 144);
}

#[test]
fn peer_proof_layout() {
    assert_eq!(protocol::TLPeerProofMagic, 0x544c5052);
    assert_eq!(protocol::TLPeerProofVersion, 1);
    assert_eq!(
        (
            protocol::TLPeerProofRoleClient,
            protocol::TLPeerProofRoleServer
        ),
        (1, 2)
    );
    assert_eq!(offset_of!(protocol::TLPeerProofWire, magic), 0);
    assert_eq!(offset_of!(protocol::TLPeerProofWire, version), 4);
    assert_eq!(offset_of!(protocol::TLPeerProofWire, role), 8);
    assert_eq!(offset_of!(protocol::TLPeerProofWire, reserved), 12);
    assert_eq!(offset_of!(protocol::TLPeerProofWire, transactionID), 16);
    assert_eq!(offset_of!(protocol::TLPeerProofWire, trustID), 32);
    assert_eq!(offset_of!(protocol::TLPeerProofWire, challenge), 48);
    assert_eq!(offset_of!(protocol::TLPeerProofWire, certificateLength), 80);
    assert_eq!(offset_of!(protocol::TLPeerProofWire, reserved16), 82);
    assert_eq!(offset_of!(protocol::TLPeerProofWire, certificate), 84);
    assert_eq!(size_of::<protocol::TLPeerProofWire>(), 2132);
    assert_eq!(protocol::TLPeerProofCertificateBytes, 2048);
    assert_eq!(protocol::TLPeerProofFrameBytes, 4096);
}

#[test]
fn broker_constants() {
    assert_eq!(broker::TLConnectionBrokerProtocolVersion, 17);
    assert_eq!(broker::TLConnectionBrokerRegionNameBytes, 32);
    assert_eq!(broker::TLConnectionBrokerHandoverNoticeMagic, 0x544c4348);
    assert_eq!(broker::TLConnectionBrokerReadOnlyIntentMagic, 0x544c494f);
    assert_eq!(broker::TLConnectionBrokerReadWriteIntentMagic, 0x544c4957);
    assert_eq!(broker::TLConnectionBrokerTerminalMagic, 0x544c4354);
    assert_eq!(broker::TLConnectionBrokerFlagInitialTCP, 1 << 1);
}

#[test]
fn broker_record_offsets() {
    // The report is the request every message shares with one word after
    // it, so the broker reads the shape it already knows and takes the
    // outcome only when the magic says one follows.
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResumeReportWire, magic),
        offset_of!(broker::TLConnectionBrokerRequestWire, magic)
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResumeReportWire, version),
        offset_of!(broker::TLConnectionBrokerRequestWire, version)
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResumeReportWire, connectionID),
        offset_of!(broker::TLConnectionBrokerRequestWire, connectionID)
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResumeReportWire, outcome),
        24
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, address),
        32
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, fallbackHost),
        96
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, shareName),
        352
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, trustID),
        416
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, shareID),
        432
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, deviceName),
        448
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, clientGID),
        512
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, serverGID),
        528
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, readLaneCount),
        544
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, readLaneSockets),
        548
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, metadataSocket)
            - offset_of!(broker::TLConnectionBrokerResponseWire, readLaneSockets),
        312
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, metadataSocket),
        860
    );
    // The region an RDMA lane shares with the Agent follows the metadata
    // socket: its name, its length and the ID of the Agent's link.
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, regionName)
            - offset_of!(broker::TLConnectionBrokerResponseWire, metadataSocket),
        104
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, regionName),
        964
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, regionBytes),
        996
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, linkID),
        1004
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, writeLaneCount),
        1020
    );
    assert_eq!(
        offset_of!(broker::TLConnectionBrokerResponseWire, writeLaneSockets),
        1024
    );
    assert_eq!(size_of::<broker::TLConnectionBrokerResponseWire>(), 1440);
}

/// The records whose fields the Rust code reads at literal offsets: a write
/// range, a batch entry, the RDMA peer exchange in its share and range
/// forms, and the Agent's server control request (server/owner.rs).
#[test]
fn entry_peer_and_control_record_offsets() {
    assert_eq!(size_of::<protocol::TLShareWriteExtentWire>(), 16);
    assert_eq!(offset_of!(protocol::TLShareWriteExtentWire, offset), 0);
    assert_eq!(offset_of!(protocol::TLShareWriteExtentWire, length), 8);
    assert_eq!(offset_of!(protocol::TLShareReadBatchEntryWire, offset), 8);
    assert_eq!(offset_of!(protocol::TLShareReadBatchEntryWire, length), 16);
    assert_eq!(
        offset_of!(protocol::TLShareReadBatchEntryWire, reserved),
        20
    );
    for (share, range, offset) in [
        (
            offset_of!(protocol::TLSharePeerWire, lid),
            offset_of!(protocol::TLRangePeerWire, lid),
            8,
        ),
        (
            offset_of!(protocol::TLSharePeerWire, gidIndex),
            offset_of!(protocol::TLRangePeerWire, gidIndex),
            10,
        ),
        (
            offset_of!(protocol::TLSharePeerWire, queuePairNumber),
            offset_of!(protocol::TLRangePeerWire, queuePairNumber),
            12,
        ),
        (
            offset_of!(protocol::TLSharePeerWire, packetSequenceNumber),
            offset_of!(protocol::TLRangePeerWire, packetSequenceNumber),
            16,
        ),
        (
            offset_of!(protocol::TLSharePeerWire, gid),
            offset_of!(protocol::TLRangePeerWire, gid),
            20,
        ),
    ] {
        assert_eq!((share, range), (offset, offset));
    }
    assert_eq!(
        offset_of!(protocol::TLShareServerControlRequestWire, command),
        8
    );
    assert_eq!(
        offset_of!(protocol::TLShareServerControlRequestWire, requestID),
        12
    );
    assert_eq!(
        offset_of!(protocol::TLShareServerControlRequestWire, shareID),
        28
    );
    assert_eq!(
        offset_of!(protocol::TLShareServerControlRequestWire, trustID),
        44
    );
    assert_eq!(
        offset_of!(protocol::TLShareServerControlRequestWire, fingerprint),
        60
    );
    assert_eq!(
        offset_of!(protocol::TLShareServerControlRequestWire, rdmaDevice),
        124
    );
}

#[test]
fn cell_header_codec_uses_the_header_offsets() {
    // No kind uses every field, so the header sealed here opens to nothing;
    // each field has a distinct nonzero value.
    let every = cell::Header {
        kind: 0x0101,
        channel: 0x0202,
        request: 0x0303,
        sequence: 0x0404,
        offset: 0x0505,
        payload: 0x0606,
        flags: 0x0707,
        status: 0x0808,
        link_sequence: 0x0909,
        payload_sum: 0x0a0a,
    };
    let mut bytes = [0xee; size_of::<protocol::TLShareCellHeader>()];
    every.seal(0x0b0b, &mut bytes, checksum);
    let word = |at| u32_at(&bytes, at);
    assert_eq!(
        (
            word(offset_of!(protocol::TLShareCellHeader, magic)),
            word(offset_of!(protocol::TLShareCellHeader, version))
        ),
        (
            protocol::TLShareCellMagic as u32,
            protocol::TLShareProtocolVersion as u32
        )
    );
    assert_eq!(
        (
            word(offset_of!(protocol::TLShareCellHeader, kind)),
            word(offset_of!(protocol::TLShareCellHeader, channel))
        ),
        (every.kind, every.channel)
    );
    assert_eq!(
        u64_at(&bytes, offset_of!(protocol::TLShareCellHeader, requestID)),
        every.request
    );
    assert_eq!(
        u64_at(&bytes, offset_of!(protocol::TLShareCellHeader, sequence)),
        every.sequence
    );
    assert_eq!(
        u64_at(&bytes, offset_of!(protocol::TLShareCellHeader, offset)),
        every.offset
    );
    assert_eq!(
        (
            word(offset_of!(protocol::TLShareCellHeader, payloadBytes)),
            word(offset_of!(protocol::TLShareCellHeader, flags)),
            word(offset_of!(protocol::TLShareCellHeader, status))
        ),
        (every.payload, every.flags, every.status)
    );
    // The link sequence is the one the header is sealed with.
    assert_eq!(
        (
            word(offset_of!(protocol::TLShareCellHeader, linkSequence)),
            word(offset_of!(protocol::TLShareCellHeader, payloadChecksum))
        ),
        (0x0b0b, every.payload_sum)
    );
    assert_eq!(
        word(offset_of!(protocol::TLShareCellHeader, checksum)),
        checksum(&bytes[..offset_of!(protocol::TLShareCellHeader, checksum)])
    );
    assert_eq!(cell::Header::decode(&bytes, checksum), None);
    // A DATA cell and a refused write's FINAL use every field between them.
    let data = cell::Header::data(
        0x0202,
        0x0303,
        0x0404,
        0x0505,
        &[7; 0x0606],
        false,
        checksum,
    );
    let last = cell::Header {
        kind: protocol::TLShareCellKindFinal,
        channel: 0x0202,
        request: 0x0303,
        payload: size_of::<protocol::TLShareResponseWire>() as u32,
        flags: (protocol::TLShareCellPayloadChecked | protocol::TLShareCellRefused) as u32,
        status: libc::EACCES as u32,
        payload_sum: 0x0a0a,
        ..cell::Header::default()
    };
    for header in [data, last] {
        header.seal(0x0b0b, &mut bytes, checksum);
        assert_eq!(
            cell::Header::decode(&bytes, checksum),
            Some(cell::Header {
                link_sequence: 0x0b0b,
                ..header
            })
        );
    }
}

#[test]
fn cell_request_codec_uses_the_header_offsets() {
    let mut entries =
        [protocol::ReadBatchEntry::default(); protocol::TLShareReadBatchMaximum as usize];
    entries[0] = protocol::ReadBatchEntry {
        handle: 0x0101,
        offset: 0x0202,
        length: 0x0303,
    };
    // Together the two operations set every field to a distinct nonzero
    // value.
    let records = [
        cell::Request {
            operation: protocol::TLShareCellOperationBatch,
            count: 1,
            entries,
            ..cell::Request::default()
        },
        cell::Request {
            operation: protocol::TLShareCellOperationRead,
            handle: 0x0e0e,
            offset: 0x0f0f,
            length: 0x1010,
            ..cell::Request::default()
        },
    ];
    for r in records {
        let mut bytes = [0xee; size_of::<protocol::TLShareCellRequest>()];
        cell::encode_request(&r, &mut bytes);
        let entry = offset_of!(protocol::TLShareCellRequest, entries);
        assert_eq!(
            (
                u32_at(&bytes, offset_of!(protocol::TLShareCellRequest, operation)),
                u32_at(&bytes, offset_of!(protocol::TLShareCellRequest, count))
            ),
            (r.operation, r.count)
        );
        assert_eq!(
            u64_at(&bytes, offset_of!(protocol::TLShareCellRequest, handle)),
            r.handle
        );
        assert_eq!(
            u64_at(&bytes, offset_of!(protocol::TLShareCellRequest, offset)),
            r.offset
        );
        assert_eq!(
            u64_at(&bytes, offset_of!(protocol::TLShareCellRequest, length)),
            r.length
        );
        assert_eq!(
            (
                u64_at(&bytes, entry),
                u64_at(&bytes, entry + 8),
                u32_at(&bytes, entry + 16)
            ),
            if r.count == 0 {
                (0, 0, 0)
            } else {
                (0x0101, 0x0202, 0x0303)
            }
        );
        assert!(bytes[entry + 20..].iter().all(|&byte| byte == 0));
        assert_eq!(cell::request(&bytes), Some(r));
    }
}

#[test]
fn request_response_and_data_codecs_use_the_header_offsets() {
    let mut request = [0; size_of::<protocol::TLShareRequestWire>()];
    put_u32(&mut request, 0, protocol::TLShareRequestMagic as u32);
    put_u32(&mut request, 4, protocol::TLShareProtocolVersion as u32);
    put_u32(&mut request, 8, protocol::TLShareOperationStat);
    put_u64(&mut request, 16, 1);
    put_u64(
        &mut request,
        offset_of!(protocol::TLShareRequestWire, handle),
        0x2424,
    );
    put_u64(
        &mut request,
        offset_of!(protocol::TLShareRequestWire, generation),
        0x3232,
    );
    let parsed = protocol::request(&request, false).unwrap();
    assert_eq!((parsed.handle, parsed.generation), (0x2424, 0x3232));
    let transfer =
        response::transfer_request(protocol::TLShareOperationRead as u64, 7, 0x2424, 0, 1);
    assert_eq!(
        u64_at(&transfer, offset_of!(protocol::TLShareRequestWire, handle)),
        0x2424
    );
    let mut wire = [0; size_of::<protocol::TLShareResponseWire>()];
    put_u64(
        &mut wire,
        offset_of!(protocol::TLShareResponseWire, handle),
        0x4545,
    );
    assert_eq!(response::Response(wire).handle(), 0x4545);
    let mut data = [0; size_of::<protocol::TLShareDataHeader>()];
    DataHeader::new(0x0101, 0x0202, 0x0303, 0x0404).encode(&mut data);
    assert_eq!(
        u64_at(&data, offset_of!(protocol::TLShareDataHeader, sequence)),
        0x0202
    );
    assert_eq!(
        u64_at(
            &data,
            offset_of!(protocol::TLShareDataHeader, logicalOffset)
        ),
        0x0303
    );
    let decoded = DataHeader::decode(&data).unwrap();
    assert_eq!((decoded.sequence, decoded.offset), (0x0202, 0x0303));
}

#[test]
fn hello_and_route_proof_parsers_use_the_header_offsets() {
    let mut wire = [0; size_of::<protocol::TLShareHelloWire>()];
    put_u32(&mut wire, 0, protocol::TLShareHelloMagic as u32);
    put_u32(&mut wire, 4, protocol::TLShareProtocolVersion as u32);
    fill(
        &mut wire,
        offset_of!(protocol::TLShareHelloWire, shareID),
        16,
        1,
    );
    fill(
        &mut wire,
        offset_of!(protocol::TLShareHelloWire, trustID),
        16,
        2,
    );
    fill(
        &mut wire,
        offset_of!(protocol::TLShareHelloWire, sessionID),
        16,
        3,
    );
    fill(
        &mut wire,
        offset_of!(protocol::TLShareHelloWire, sessionSecret),
        32,
        4,
    );
    fill(
        &mut wire,
        offset_of!(protocol::TLShareHelloWire, clientGID),
        16,
        5,
    );
    fill(
        &mut wire,
        offset_of!(protocol::TLShareHelloWire, serverGID),
        16,
        6,
    );
    let hello = Hello(wire);
    assert_eq!(hello.trust(), [2; 16]);
    assert_eq!(hello.identifier(), [3; 16]);
    assert_eq!(hello.secret(), [4; 32]);
    assert_eq!(hello.client_gid(), [5; 16]);
    assert_eq!(hello.server_gid(), [6; 16]);
    // An RDMA lane's hello opens a channel on a link, which it names: one
    // without Attach is refused.
    assert!(!hello.valid(&[1; 16]));
    assert_eq!((hello.attach(), hello.link()), (false, [0; 16]));
    let mut attached = hello.clone();
    put_u32(
        &mut attached.0,
        offset_of!(protocol::TLShareHelloWire, requestedFlags),
        protocol::TLShareFlagAttach as u32,
    );
    fill(
        &mut attached.0,
        offset_of!(protocol::TLShareHelloWire, linkID),
        16,
        7,
    );
    assert_eq!((attached.attach(), attached.link()), (true, [7; 16]));
    assert!(attached.valid(&[1; 16]));
    assert!(!attached.valid(&[2; 16]));
    let mut proof = [0; 80];
    put_u32(&mut proof, 0, protocol::TLShareRDMAProofMagic as u32);
    put_u32(&mut proof, 4, protocol::TLShareRDMAProofVersion as u32);
    put_u32(&mut proof, 8, protocol::TLShareRDMAProofServer as u32);
    fill(
        &mut proof,
        offset_of!(protocol::TLShareRDMAProofWire, nonce),
        32,
        7,
    );
    fill(
        &mut proof,
        offset_of!(protocol::TLShareRDMAProofWire, clientGID),
        16,
        5,
    );
    fill(
        &mut proof,
        offset_of!(protocol::TLShareRDMAProofWire, serverGID),
        16,
        6,
    );
    assert!(protocol::rdma_proof(
        &proof,
        protocol::TLShareRDMAProofServer as u32,
        Some(&[7; 32]),
        &[5; 16],
        &[6; 16]
    ));
}
