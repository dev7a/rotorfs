//! Immutable write-segment layout: checked lengths and the lane slices of a
//! parallel write, over segment bytes the caller retains.
use crate::client_write::Segment;
use std::ffi::c_int;

#[derive(Clone, Copy)]
pub(crate) struct Info {
    pub(crate) length: u64,
    pub(crate) error: c_int,
}
pub(crate) struct Buffers {
    // Lane slices borrow the same immutable segments; every lane joins before
    // the caller releases them.
    starts: Vec<u64>,
    segments: Vec<Segment>,
    info: Info,
}
impl Buffers {
    /// Caller retains every initialized immutable segment through this layout,
    /// all derived slices and every lane join.
    pub(crate) unsafe fn borrowed(segments: Vec<Segment>) -> Result<Self, c_int> {
        let mut starts = Vec::new();
        starts
            .try_reserve_exact(segments.len().checked_add(1).ok_or(libc::ENOMEM)?)
            .map_err(|_| libc::ENOMEM)?;
        let mut length = 0u64;
        starts.push(0);
        for segment in &segments {
            if segment.length != 0 && segment.bytes.is_null() {
                return Err(libc::EINVAL);
            }
            length = length
                .checked_add(segment.length as u64)
                .filter(|n| *n <= isize::MAX as u64)
                .ok_or(libc::EINVAL)?;
            starts.push(length);
        }
        Ok(Self {
            starts,
            segments,
            info: Info { length, error: 0 },
        })
    }
    /// A layout refused with `error`: no segments, and a length no write takes.
    pub(crate) fn refused(error: c_int) -> Self {
        Self {
            starts: vec![0],
            segments: Vec::new(),
            info: Info {
                length: u64::MAX,
                error,
            },
        }
    }
    pub(crate) fn segments(&self) -> &[Segment] {
        &self.segments
    }
    pub(crate) fn info(&self) -> Info {
        self.info
    }
    pub(crate) fn slice(&self, offset: u64, length: u64) -> Box<Self> {
        let mut result = Box::new(Self {
            starts: vec![0],
            segments: Vec::new(),
            info: Info {
                length: 0,
                error: 0,
            },
        });
        let Some(end) = offset.checked_add(length).filter(|_| self.info.error == 0) else {
            return result;
        };
        if result
            .segments
            .try_reserve_exact(self.segments.len())
            .is_err()
            || result
                .starts
                .try_reserve_exact(self.segments.len())
                .is_err()
        {
            return Box::new(Self::refused(libc::ENOMEM));
        }
        for (index, bounds) in self.starts.windows(2).enumerate() {
            if bounds[0] >= end {
                break;
            }
            let first = offset.max(bounds[0]);
            let last = end.min(bounds[1]);
            if last <= first {
                continue;
            }
            let within = first - bounds[0];
            let count = last - first;
            result.segments.push(Segment {
                // SAFETY: the validated nonempty subrange is inside a segment
                // the caller retains until all jobs join.
                bytes: unsafe { self.segments[index].bytes.add(within as usize) },
                length: count as usize,
            });
            result.info.length += count;
            result.starts.push(result.info.length);
        }
        result
    }
}
#[cfg(test)]
#[path = "buffers_tests.rs"]
mod tests;
