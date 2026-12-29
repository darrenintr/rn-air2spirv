//! Explicit pipeline reflection decodes AIR even when the runtime already
//! has the compiled pipeline. Keep only the visitor's owned values per device.
use super::{Meta, ReflectionSink};
use metal2vulkan::{
    cache::PipelineKey,
    device::Device,
    pipeline::{ComputePipelineDescriptor, RenderPipelineDescriptor, StageSource},
    Budget,
};
use std::mem::size_of;
use std::sync::{Arc, Mutex};

// Bound keys and allocation overhead independently of the event and name
// buffers. Most shader responses use much less than the per-response budget.
const MAX_RESPONSES: usize = 64;
const MAX_TOTAL: usize = 512 * 1024;
const MAX_PAYLOAD: usize = 64 * 1024;

#[derive(Default)]
pub(super) struct Events {
    // Cumulative name and lane offsets preserve empty names and empty lanes.
    entries: Vec<(Meta, usize)>,
    names: Vec<u8>,
    lane_ends: [usize; 5],
    overflow: bool,
}

impl Events {
    fn bytes(&self) -> usize {
        self.entries.capacity() * size_of::<(Meta, usize)>() + self.names.capacity()
    }

    // The storage bound limits only the cache. The original visitor keeps
    // sending every event under its existing per-lane count and depth limits.
    pub(super) fn push(&mut self, meta: Meta, name: &str) {
        if self.overflow {
            return;
        }
        let needed = (self.entries.len() + 1) * size_of::<(Meta, usize)>() + self.names.len();
        if needed.saturating_add(name.len()) > MAX_PAYLOAD {
            self.overflow = true;
            return;
        }
        self.names.extend_from_slice(name.as_bytes());
        self.entries.push((meta, self.names.len()));
        self.overflow = self.bytes() > MAX_PAYLOAD;
    }

    pub(super) fn end_lane(&mut self, lane: usize) {
        self.lane_ends[lane] = self.entries.len();
    }

    fn replay(&self, sink: &ReflectionSink, lanes: usize) -> Result<(), String> {
        let (mut begin, mut offset) = (0, 0);
        for (lane, end) in self.lane_ends.into_iter().take(lanes).enumerate() {
            // Validate each destination in order, even for a lane with no
            // bindings. A later bad destination must not suppress earlier calls.
            let (context, visit) = sink.destination(lane)?;
            for (meta, next) in &self.entries[begin..end] {
                let name = &self.names[offset..*next];
                visit(context, meta, name.as_ptr(), name.len());
                offset = *next;
            }
            begin = end;
        }
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Key {
    Render(PipelineKey),
    Compute {
        pipeline: PipelineKey,
        required: Option<[u32; 3]>,
        add_binary: bool,
    },
}

impl Key {
    fn compute(device: &Device, d: &ComputePipelineDescriptor) -> Option<Self> {
        // The pinned compute key is for compiled content. Cache only the
        // ordinary function path used by stage_with, and explicitly include
        // both state settings accepted by this ABI but absent from that key.
        let StageSource::Function(f) = &d.kernel else {
            return None;
        };
        if !f.specialized
            || !f.linked.is_empty()
            || !f.libraries.is_empty()
            || d.stage_input.is_some()
            || d.max_call_stack_depth != 1
            || !d.buffers.is_empty()
            || d.needs_custom_border_color_samplers
            || d.open_cl_mode_enabled
        {
            return None;
        }
        Some(Self::Compute {
            pipeline: device.compute_pipeline_key(d),
            required: d.required_threads_per_threadgroup,
            add_binary: d.support_adding_binary_functions,
        })
    }
}

// Both pipeline kinds draw from the same per-device storage budget.
#[derive(Default)]
pub(in crate::abi) struct ReflectionCache(Mutex<Vec<(Key, Arc<Events>)>>);

impl ReflectionCache {
    fn find(&self, key: &Key) -> Option<Arc<Events>> {
        let mut entries = self.0.lock().unwrap_or_else(|e| e.into_inner());
        let index = entries.iter().position(|(k, _)| k == key)?;
        entries[..=index].rotate_right(1);
        Some(Arc::clone(&entries[0].1))
    }

    fn publish(&self, key: Key, events: Events) {
        let mut bytes = events.bytes();
        if events.overflow || bytes > MAX_PAYLOAD {
            return;
        }
        let mut entries = self.0.lock().unwrap_or_else(|e| e.into_inner());
        for (existing, response) in entries.iter() {
            if *existing == key {
                return;
            }
            bytes += response.bytes();
        }
        // An in-flight replay can keep its own Arc alive after eviction.
        while entries.len() == MAX_RESPONSES || bytes > MAX_TOTAL {
            let Some((_, evicted)) = entries.pop() else {
                return;
            };
            bytes -= evicted.bytes();
        }
        entries.insert(0, (key, Arc::new(events)));
    }

    fn visit(
        &self,
        key: Key,
        sink: &ReflectionSink,
        first: impl FnOnce(&mut Events) -> Result<(), String>,
    ) -> Result<(), String> {
        // Duplicate work on a racing miss is safe. A callback may re-enter
        // and evict this response, so neither path may hold the cache lock.
        if let Some(events) = self.find(&key) {
            let lanes = match key {
                Key::Render(_) => 5,
                Key::Compute { .. } => 1,
            };
            return events.replay(sink, lanes);
        }
        let mut events = Events::default();
        first(&mut events)?;
        self.publish(key, events);
        Ok(())
    }

    pub(in crate::abi) fn compute(
        &self,
        translator: &Device,
        descriptor: &ComputePipelineDescriptor,
        sink: &ReflectionSink,
    ) -> Result<(), String> {
        let reflect = || {
            descriptor
                .reflection(&Budget::standard())
                .map_err(|e| e.to_string())
        };
        let Some(key) = Key::compute(translator, descriptor) else {
            return sink.compute(reflect()?);
        };
        self.visit(key, sink, |events| {
            sink.send(0, reflect()?.bindings(), Some(events))?;
            events.end_lane(0);
            Ok(())
        })
    }

    pub(in crate::abi) fn render(
        &self,
        translator: &Device,
        descriptor: &RenderPipelineDescriptor,
        sink: &ReflectionSink,
    ) -> Result<(), String> {
        let key = Key::Render(translator.queried_render_descriptor_key(descriptor));
        self.visit(key, sink, |events| {
            let response = descriptor
                .reflection(&Budget::standard())
                .map_err(|e| e.to_string())?;
            sink.send_render(&response, Some(events))
        })
    }
}

#[cfg(test)]
mod tests;
