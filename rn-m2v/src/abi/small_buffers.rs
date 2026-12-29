//! A runtime block is rounded to at least 64 KiB. Place small, ordinary
//! host-visible buffers at distinct Metal-aligned offsets within that unit.
//! This is a bump cursor, not a free list. An encoded command or texture may
//! outlive the last C handle. Only the runtime knows when its block can return
//! to the pool, so we never give a previous offset out a second time.
use super::{Block, DeviceHandle, MemoryClass};
use std::sync::{Arc, Weak};

const UNIT: u64 = 64 << 10;

pub(super) struct Tail<T> {
    block: Weak<T>,
    next: u64,
}

impl<T> Default for Tail<T> {
    fn default() -> Self {
        Self {
            block: Weak::new(),
            next: 0,
        }
    }
}

impl<T> Tail<T> {
    fn take(&mut self, len: u64, align: u64) -> Option<(Arc<T>, u64)> {
        let start = self.next.checked_next_multiple_of(align)?;
        let end = start.checked_add(len)?;
        if end > UNIT {
            return None;
        }
        let block = self.block.upgrade()?;
        self.next = end;
        Some((block, start))
    }

    fn start(&mut self, block: &Arc<T>, len: u64) {
        self.block = Arc::downgrade(block);
        self.next = len;
    }
}

impl DeviceHandle {
    pub(super) fn buffer_place(
        &self,
        class: MemoryClass,
        len: u64,
    ) -> Result<(Arc<Block>, u64), metal2vulkan_runtime::Error> {
        if class != MemoryClass::Shared || !(1..=UNIT / 2).contains(&len) {
            return self
                .device
                .take_block(class, len.max(256))
                .map(|b| (Arc::new(b), 0));
        }
        let align = self.device.heap_buffer_size_and_align(len, 0).align;
        let tail = || self.small_buffers.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(place) = tail().take(len, align) {
            return Ok(place);
        }
        // No allocator, mapping callback or block destruction under the cursor lock.
        let fresh = Arc::new(self.device.take_block(class, UNIT)?);
        let mut cursor = tail();
        if let Some(place) = cursor.take(len, align) {
            return Ok(place);
        }
        cursor.start(&fresh, len);
        Ok((fresh, 0))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn disjoint_aligned_placements_and_no_idle_owner() {
        let mut cursor = Tail::<()>::default();
        let first = Arc::new(());
        cursor.start(&first, 1);
        assert_eq!(cursor.take(257, 256).unwrap().1, 256);
        assert!(cursor.take(u64::MAX, 256).is_none());
        assert_eq!(cursor.take(UNIT - 768, 256).unwrap().1, 768);
        assert!(cursor.take(1, 256).is_none());
        cursor.start(&first, 64);
        drop(first);
        assert!(cursor.take(1, 256).is_none());
    }
}
