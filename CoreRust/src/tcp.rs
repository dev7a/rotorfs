//! Complete synchronous server TCP bulk transfers. The channel stays with the
//! caller's stream; data buffers, file transfers and stream decisions do not.
use crate::{
    frame::DataHeader,
    protocol::{
        self, TLShareDataMagic, TLShareMaximumReadBytes, TLShareMaximumWriteBytes,
        TLSharePayloadBytes,
    },
};
use errno::errno;
use std::ffi::c_int;
/// The connection's authenticated channel as a bulk transfer uses it: each
/// call completes its whole range or returns errno, within the channel's own
/// deadline and stop. Neither call retains the range after it returns.
pub(crate) trait Stream {
    fn read(&self, bytes: &mut [u8]) -> Result<(), c_int>;
    fn write(&self, bytes: &[u8]) -> Result<(), c_int>;
}
pub(crate) struct TcpWriteResult {
    pub(crate) completed: u64,
    pub(crate) received: u64,
    pub(crate) status: c_int,
    pub(crate) transport_error: c_int,
    pub(crate) stream_in_step: bool,
}
struct Transfer<'a, S: Stream + ?Sized> {
    stream: &'a S,
    fd: c_int,
    id: u64,
    offset: u64,
    length: u64,
}
impl<'a, S: Stream + ?Sized> Transfer<'a, S> {
    fn new(
        stream: &'a S,
        fd: c_int,
        id: u64,
        offset: u64,
        length: u64,
        maximum: u64,
    ) -> Result<Self, c_int> {
        if length > maximum || offset > i64::MAX as u64 - length {
            return Err(libc::EINVAL);
        }
        Ok(Self {
            stream,
            fd,
            id,
            offset,
            length,
        })
    }
    fn read(&self, bytes: &mut [u8]) -> Result<(), c_int> {
        self.stream.read(bytes)
    }
    fn write(&self, bytes: &[u8]) -> Result<(), c_int> {
        self.stream.write(bytes)
    }
    fn send_read(&self) -> Result<(), c_int> {
        if self.length == 0 {
            return Ok(());
        }
        let mut frame =
            buffer(size_of::<protocol::TLShareDataHeader>() + TLSharePayloadBytes as usize)?;
        let mut completed = 0;
        let mut sequence = 0;
        while completed < self.length {
            let length = (self.length - completed).min(TLSharePayloadBytes as u64) as usize;
            let offset = self.offset + completed;
            let payload = &mut frame[size_of::<protocol::TLShareDataHeader>()
                ..size_of::<protocol::TLShareDataHeader>() + length];
            loop {
                // SAFETY: one bounded writable payload borrowed to synchronous
                // pread. Its valid file range was checked in the constructor.
                let n = unsafe {
                    libc::pread(
                        self.fd,
                        payload.as_mut_ptr().cast(),
                        length,
                        offset as libc::off_t,
                    )
                };
                let error = if n < 0 { errno().0 } else { 0 };
                if n < 0 && error == libc::EINTR {
                    continue;
                }
                if n < 0 {
                    return Err(nonzero(error));
                }
                // Preserve the existing TCP contract: unexpected short source
                // reads fail the stream rather than exposing uninitialized data.
                if n as usize != length {
                    return Err(libc::EIO);
                }
                break;
            }
            let header = DataHeader::new(
                self.id,
                sequence,
                offset,
                length as u32,
                crate::crc::checksum(payload),
            );
            header.encode(&mut frame);
            self.write(&frame[..size_of::<protocol::TLShareDataHeader>() + length])?;
            completed += length as u64;
            sequence += 1;
        }
        Ok(())
    }
    fn receive_write(&self, result: &mut TcpWriteResult) -> Result<(), c_int> {
        let mut payload = buffer(TLSharePayloadBytes as usize)?;
        let mut sequence = 0;
        let mut header = [0u8; size_of::<protocol::TLShareDataHeader>()];
        while result.completed < self.length {
            self.read(&mut header)?;
            let h = DataHeader::decode(&header).ok_or(libc::EPROTO)?;
            let expected =
                (self.length - result.completed).min(TLSharePayloadBytes as u64) as usize;
            if !h.matches(self.id, sequence, self.offset + result.completed, expected)
                || h.length == 0
            {
                result.status = libc::EPROTO;
                result.stream_in_step = false;
                break;
            }
            let bytes = &mut payload[..expected];
            self.read(bytes)?;
            result.received += expected as u64;
            if crate::crc::checksum(bytes) != h.checksum {
                result.status = libc::EBADMSG;
                break;
            }
            let mut written = 0;
            while written < expected {
                // SAFETY: lend only the initialized remaining payload, synchronously.
                // Offset + payload length fits the validated signed file range.
                let n = unsafe {
                    libc::pwrite(
                        self.fd,
                        bytes[written..].as_ptr().cast(),
                        expected - written,
                        (h.offset + written as u64) as libc::off_t,
                    )
                };
                let error = if n < 0 { errno().0 } else { 0 };
                if n < 0 && error == libc::EINTR {
                    continue;
                }
                if n < 0 {
                    result.status = nonzero(error);
                    break;
                }
                if n == 0 || n as usize > expected - written {
                    result.status = libc::EIO;
                    break;
                }
                written += n as usize;
            }
            result.completed += written as u64;
            if result.status != 0 {
                break;
            }
            sequence += 1;
        }
        // A refused file write still consumes the remaining data so the final
        // response is framed correctly and the session may continue. Match the
        // native drain contract: bounded payload, same request and stream magic.
        while result.status != 0 && result.stream_in_step && result.received < self.length {
            self.read(&mut header)?;
            let h = DataHeader::decode(&header).ok_or(libc::EPROTO)?;
            if h.magic as u64 != TLShareDataMagic as u64
                || h.request_id != self.id
                || h.length == 0
                || h.length as u64 > TLSharePayloadBytes as u64
                || h.length as u64 > self.length - result.received
            {
                result.stream_in_step = false;
                break;
            }
            self.read(&mut payload[..h.length as usize])?;
            result.received += h.length as u64;
        }
        Ok(())
    }
}
fn buffer(length: usize) -> Result<Vec<u8>, c_int> {
    let mut bytes = Vec::new();
    bytes.try_reserve_exact(length).map_err(|_| libc::ENOMEM)?;
    bytes.resize(length, 0);
    Ok(bytes)
}
fn nonzero(error: c_int) -> c_int {
    if error == 0 { libc::EIO } else { error }
}
/// Sends `length` bytes of `fd` from `offset` as data frames of request `id`.
/// Returns 0 or errno.
pub(crate) fn send_read<S: Stream + ?Sized>(
    stream: &S,
    fd: c_int,
    id: u64,
    offset: u64,
    length: u64,
) -> c_int {
    Transfer::new(
        stream,
        fd,
        id,
        offset,
        length,
        TLShareMaximumReadBytes as u64,
    )
    .and_then(|t| t.send_read())
    .err()
    .unwrap_or(0)
}
/// Receives request `id`'s `length` bytes of data frames into `fd` at `offset`.
pub(crate) fn receive_write<S: Stream + ?Sized>(
    stream: &S,
    fd: c_int,
    id: u64,
    offset: u64,
    length: u64,
) -> TcpWriteResult {
    let mut result = TcpWriteResult {
        completed: 0,
        received: 0,
        status: 0,
        transport_error: 0,
        stream_in_step: true,
    };
    result.transport_error = Transfer::new(
        stream,
        fd,
        id,
        offset,
        length,
        TLShareMaximumWriteBytes as u64,
    )
    .and_then(|t| t.receive_write(&mut result))
    .err()
    .unwrap_or(0);
    result
}

#[cfg(test)]
#[path = "tcp_tests.rs"]
mod tests;
