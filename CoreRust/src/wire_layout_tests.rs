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
    broker,
    frame::DataHeader,
    protocol, response,
    server_protocol::Hello,
};
use std::mem::offset_of;

const MIB: u64 = 1024 * 1024;
const FRAME: usize = protocol::TLShareControlFrameBytes as usize;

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
    assert_eq!(protocol::TLShareProtocolVersion, 28);
    assert_eq!(protocol::TLShareReadStripeBytes as u64, 4 * MIB);
    assert_eq!(protocol::TLShareFrameBytes, 4096);
    assert_eq!(protocol::TLShareSlotFrames, 257);
    assert_eq!(protocol::TLShareSlotBytes, 257 * 4096);
    assert_eq!(protocol::TLSharePayloadBytes as u64, MIB);
    assert_eq!(protocol::TLShareDepth, 3);
    assert_eq!(protocol::TLShareAckEveryBatches, 4);
    assert_eq!(protocol::TLShareWindowMessages, 12);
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
    assert_eq!(protocol::TLShareWriteSendSlots, 2 * protocol::TLShareDepth);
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

/// The RDMA control frames: one TN3205 frame each, their records at these
/// offsets.
#[test]
fn control_frame_constants() {
    assert_eq!(
        protocol::TLShareControlFrameBytes,
        protocol::TLShareFrameBytes
    );
    assert_eq!(
        (
            protocol::TLShareUplinkMagic,
            protocol::TLShareDownlinkMagic,
            protocol::TLShareRefusalMagic
        ),
        (0x544c5355, 0x544c5357, 0x544c5358)
    );
    assert_eq!(
        (
            protocol::TLShareUplinkWorkID,
            protocol::TLShareDownlinkWorkID
        ),
        (protocol::TLShareUplinkMagic, protocol::TLShareDownlinkMagic)
    );
    assert_eq!(protocol::TLShareOperationDoorbell, 19);
    assert_eq!(
        (
            protocol::TLShareUplinkBatch,
            protocol::TLShareUplinkRead,
            protocol::TLShareUplinkWrite,
            protocol::TLShareUplinkReadAck
        ),
        (1, 2, 3, 4)
    );
    assert_eq!(
        (
            protocol::TLShareDownlinkWindowAck,
            protocol::TLShareDownlinkFinal,
            protocol::TLShareDownlinkRefused
        ),
        (1, 2, 1)
    );
    assert_eq!(
        (
            protocol::TLShareUplinkKeepWarmMilliseconds,
            protocol::TLShareUplinkDoorbellMilliseconds
        ),
        (1000, 500)
    );
}

#[test]
fn control_record_offsets() {
    assert_eq!(
        (
            offset_of!(protocol::TLShareUplinkWire, kind),
            offset_of!(protocol::TLShareUplinkWire, count)
        ),
        (8, 12)
    );
    assert_eq!(offset_of!(protocol::TLShareUplinkWire, sequence), 16);
    assert_eq!(offset_of!(protocol::TLShareUplinkWire, ackRequestID), 24);
    assert_eq!(offset_of!(protocol::TLShareUplinkWire, ackNext), 32);
    assert_eq!(offset_of!(protocol::TLShareUplinkWire, ackStatus), 40);
    assert_eq!(offset_of!(protocol::TLShareUplinkWire, requestID), 48);
    assert_eq!(offset_of!(protocol::TLShareUplinkWire, handle), 56);
    assert_eq!(offset_of!(protocol::TLShareUplinkWire, offset), 64);
    assert_eq!(offset_of!(protocol::TLShareUplinkWire, length), 72);
    assert_eq!(offset_of!(protocol::TLShareUplinkWire, entries), 80);
    assert_eq!(offset_of!(protocol::TLShareUplinkWire, reserved2), 368);
    assert_eq!(offset_of!(protocol::TLShareUplinkWire, checksum), 372);
    assert_eq!(offset_of!(protocol::TLShareDownlinkWire, requestID), 16);
    assert_eq!(offset_of!(protocol::TLShareDownlinkWire, next), 24);
    assert_eq!(offset_of!(protocol::TLShareDownlinkWire, status), 32);
    assert_eq!(offset_of!(protocol::TLShareDownlinkWire, response), 40);
    assert_eq!(offset_of!(protocol::TLShareDownlinkWire, checksum), 172);
    // A refusal's leading fields line up with the data header it replaces.
    assert_eq!(
        offset_of!(protocol::TLShareRefusalWire, sequence),
        offset_of!(protocol::TLShareDataHeader, sequence)
    );
    assert_eq!(
        offset_of!(protocol::TLShareRefusalWire, logicalOffset),
        offset_of!(protocol::TLShareDataHeader, logicalOffset)
    );
    assert_eq!(offset_of!(protocol::TLShareRefusalWire, status), 36);
    assert_eq!(offset_of!(protocol::TLShareRefusalWire, checksum), 60);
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
    assert_eq!(offset_of!(protocol::TLShareConfigWire, totalBytes), 36);
    assert_eq!(offset_of!(protocol::TLShareConfigWire, shareName), 52);
    assert_eq!(
        offset_of!(protocol::TLShareConfigWire, selectedTransport),
        116
    );
    assert_eq!(offset_of!(protocol::TLShareConfigWire, reserved), 120);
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
    assert_eq!(broker::TLConnectionBrokerProtocolVersion, 15);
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
    assert_eq!(
        size_of::<broker::TLConnectionBrokerResponseWire>()
            - offset_of!(broker::TLConnectionBrokerResponseWire, metadataSocket),
        104
    );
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
fn uplink_codec_uses_the_header_offsets() {
    let mut entries =
        [protocol::ReadBatchEntry::default(); protocol::TLShareReadBatchMaximum as usize];
    entries[0] = protocol::ReadBatchEntry {
        handle: 0x0101,
        offset: 0x0202,
        length: 0x0303,
    };
    let base = protocol::Uplink {
        sequence: 0x0a0a,
        ..Default::default()
    };
    // Together the three kinds set every field to a distinct nonzero value.
    let frames = [
        protocol::Uplink {
            kind: protocol::TLShareUplinkReadAck,
            ack_request: 0x0b0b,
            ack_next: 0x0c0c,
            ack_status: libc::EBADMSG as u32,
            ..base
        },
        // A BATCH's ack_request names the batch it follows.
        protocol::Uplink {
            kind: protocol::TLShareUplinkBatch,
            ack_request: 0x0b0b,
            request: 0x0d0d,
            count: 1,
            entries,
            ..base
        },
        protocol::Uplink {
            kind: protocol::TLShareUplinkRead,
            request: 0x0d0d,
            handle: 0x0e0e,
            offset: 0x0f0f,
            length: 0x1010,
            ..base
        },
    ];
    for u in frames {
        let mut frame = [0; FRAME];
        protocol::encode_uplink(&u, &mut frame, checksum);
        let entry = offset_of!(protocol::TLShareUplinkWire, entries);
        assert_eq!(
            (
                u32_at(&frame, offset_of!(protocol::TLShareUplinkWire, kind)),
                u32_at(&frame, offset_of!(protocol::TLShareUplinkWire, count))
            ),
            (u.kind, u.count as u32)
        );
        assert_eq!(
            u64_at(&frame, offset_of!(protocol::TLShareUplinkWire, sequence)),
            u.sequence
        );
        assert_eq!(
            u64_at(
                &frame,
                offset_of!(protocol::TLShareUplinkWire, ackRequestID)
            ),
            u.ack_request
        );
        assert_eq!(
            u64_at(&frame, offset_of!(protocol::TLShareUplinkWire, ackNext)),
            u.ack_next
        );
        assert_eq!(
            u32_at(&frame, offset_of!(protocol::TLShareUplinkWire, ackStatus)),
            u.ack_status
        );
        assert_eq!(
            u64_at(&frame, offset_of!(protocol::TLShareUplinkWire, requestID)),
            u.request
        );
        assert_eq!(
            u64_at(&frame, offset_of!(protocol::TLShareUplinkWire, handle)),
            u.handle
        );
        assert_eq!(
            u64_at(&frame, offset_of!(protocol::TLShareUplinkWire, offset)),
            u.offset
        );
        assert_eq!(
            u64_at(&frame, offset_of!(protocol::TLShareUplinkWire, length)),
            u.length
        );
        assert_eq!(
            (
                u64_at(&frame, entry),
                u64_at(&frame, entry + 8),
                u32_at(&frame, entry + 16)
            ),
            if u.count == 0 {
                (0, 0, 0)
            } else {
                (0x0101, 0x0202, 0x0303)
            }
        );
        assert_eq!(
            u32_at(&frame, offset_of!(protocol::TLShareUplinkWire, reserved2)),
            0
        );
        assert_eq!(
            u32_at(&frame, offset_of!(protocol::TLShareUplinkWire, checksum)),
            checksum(&frame[..offset_of!(protocol::TLShareUplinkWire, checksum)])
        );
        assert_eq!(protocol::uplink(&frame, checksum), Some(u));
    }
}

#[test]
fn downlink_codec_uses_the_header_offsets() {
    const ID: u64 = 0x0707;
    let window = protocol::Downlink::window(ID, 0x1111, libc::EBADMSG as u32);
    let mut frame = [0; FRAME];
    protocol::encode_downlink(&window, &mut frame, checksum);
    assert_eq!(
        u64_at(&frame, offset_of!(protocol::TLShareDownlinkWire, requestID)),
        ID
    );
    assert_eq!(
        u64_at(&frame, offset_of!(protocol::TLShareDownlinkWire, next)),
        0x1111
    );
    assert_eq!(
        u32_at(&frame, offset_of!(protocol::TLShareDownlinkWire, status)),
        libc::EBADMSG as u32
    );
    assert_eq!(
        u32_at(&frame, offset_of!(protocol::TLShareDownlinkWire, checksum)),
        checksum(&frame[..offset_of!(protocol::TLShareDownlinkWire, checksum)])
    );
    assert_eq!(protocol::downlink(&frame, ID, checksum), Some(window));
    // A FINAL carries the response record a TLS Write's final response
    // carries.
    let mut response = [0; size_of::<protocol::TLShareResponseWire>()];
    put_u32(&mut response, 0, protocol::TLShareResponseMagic as u32);
    put_u32(&mut response, 4, protocol::TLShareProtocolVersion as u32);
    put_u64(&mut response, 16, ID);
    put_u64(
        &mut response,
        offset_of!(protocol::TLShareResponseWire, handle),
        0x0909,
    );
    put_u64(
        &mut response,
        offset_of!(protocol::TLShareResponseWire, generation),
        0x0a0a,
    );
    let last = protocol::Downlink::last(ID, false, response);
    protocol::encode_downlink(&last, &mut frame, checksum);
    let at = offset_of!(protocol::TLShareDownlinkWire, response);
    assert_eq!(frame[at..at + response.len()], response);
    assert_eq!(protocol::downlink(&frame, ID, checksum), Some(last));
}

#[test]
fn refusal_codec_uses_the_header_offsets() {
    let mut header = [0; size_of::<protocol::TLShareRefusalWire>()];
    let status = libc::EBADF as u32;
    protocol::encode_refusal(&mut header, 71, 2, 1 << 40, 4096, status, checksum);
    assert_eq!(
        u64_at(&header, offset_of!(protocol::TLShareRefusalWire, sequence)),
        2
    );
    assert_eq!(
        u64_at(
            &header,
            offset_of!(protocol::TLShareRefusalWire, logicalOffset)
        ),
        1 << 40
    );
    assert_eq!(
        u32_at(&header, offset_of!(protocol::TLShareRefusalWire, status)),
        status
    );
    assert_eq!(
        u32_at(&header, offset_of!(protocol::TLShareRefusalWire, checksum)),
        checksum(&header[..offset_of!(protocol::TLShareRefusalWire, checksum)])
    );
    assert_eq!(
        protocol::refusal(&header, 71, 2, 1 << 40, 4096, checksum),
        Some(status as i32)
    );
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
    assert!(hello.valid(&[1; 16]));
    assert!(!hello.valid(&[2; 16]));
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
