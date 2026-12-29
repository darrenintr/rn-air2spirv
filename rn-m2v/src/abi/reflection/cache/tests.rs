use super::*;
use crate::abi::reflection::Writer;
use metal2vulkan::{
    device::DeviceDescription,
    library::Library,
    metal::{PixelFormat, VertexFormat},
    pipeline::{
        ColorAttachmentDescriptor, FunctionDescriptor, StageSource, VertexAttributeDescriptor,
        VertexBufferLayoutDescriptor, VertexDescriptor,
    },
};
use std::ffi::c_void;
use std::sync::{Barrier, OnceLock};

fn fixture() -> &'static (Device, RenderPipelineDescriptor) {
    static FIXTURE: OnceLock<(Device, RenderPipelineDescriptor)> = OnceLock::new();
    FIXTURE.get_or_init(|| {
        let profile = std::fs::read_to_string(format!(
            ".upstream/{}/crates/metal2vulkan-validation/profiles/amd-780m-radv.json",
            env!("M2V_REV")
        ))
        .unwrap();
        let dev =
            Device::from_queries(DeviceDescription::from_khronos_json(&profile, None).unwrap())
                .unwrap();
        let air = std::process::Command::new("clang")
            .args([
                "-c",
                "-emit-llvm",
                "-Wno-override-module",
                "shaders/fullscreen.ll",
                "-o",
                "-",
            ])
            .output()
            .unwrap();
        assert!(air.status.success());
        let lib = Library::from_air(&air.stdout).unwrap();
        let stage =
            |name| StageSource::Function(FunctionDescriptor::new(lib.function(name).unwrap()));
        let mut d = RenderPipelineDescriptor::new(stage("fullscreen_vertex"));
        d.fragment = Some(stage("constant_color"));
        d.color_attachments[0] = Some(ColorAttachmentDescriptor::new(PixelFormat::BGRA8Unorm));
        let mut vertex = VertexDescriptor::new();
        vertex.attributes.insert(
            0,
            VertexAttributeDescriptor::new(VertexFormat::Float4, 0, 0),
        );
        vertex
            .layouts
            .insert(0, VertexBufferLayoutDescriptor::new(Some(16)));
        d.vertex_descriptor = Some(vertex);
        (dev, d)
    })
}

type Lane = Vec<(Meta, Vec<u8>)>;
extern "C" fn collect(ctx: *mut c_void, meta: &Meta, name: *const u8, len: usize) {
    let lane = unsafe { &mut *ctx.cast::<Lane>() };
    lane.push((
        *meta,
        unsafe { std::slice::from_raw_parts(name, len) }.to_vec(),
    ));
}

fn trace(
    descriptor: &RenderPipelineDescriptor,
    cache: Option<&ReflectionCache>,
    missing: Option<usize>,
) -> (Result<(), String>, [Lane; 5]) {
    let mut lanes: [Lane; 5] = Default::default();
    let mut sink = ReflectionSink {
        callback: Some(collect),
        lanes: lanes.each_mut().map(|v| std::ptr::from_mut(v).cast()),
    };
    if let Some(i) = missing {
        sink.lanes[i] = std::ptr::null_mut();
    }
    let result = match cache {
        Some(c) => c.render(&fixture().0, descriptor, &sink),
        None => descriptor
            .reflection(&Budget::standard())
            .map_err(|e| e.to_string())
            .and_then(|r| sink.render(r)),
    };
    (result, lanes)
}

#[test]
fn replay_matches_uncached_lanes_and_descriptor_changes() {
    let (dev, descriptor) = fixture();
    let cache = ReflectionCache::default();
    let key = Key::Render(dev.queried_render_descriptor_key(descriptor));
    let expected = trace(descriptor, None, None);
    assert!(expected.0.is_ok() && !expected.1[0].is_empty());
    for i in 0..5 {
        let partial = trace(descriptor, None, Some(i));
        assert!(partial.0.is_err());
        assert_eq!(trace(descriptor, Some(&cache), Some(i)), partial);
        assert!(cache.find(&key).is_none());
    }
    assert_eq!(trace(descriptor, Some(&cache), None), expected);
    assert_eq!(trace(descriptor, Some(&cache), None), expected);
    for i in 0..5 {
        assert_eq!(
            trace(descriptor, Some(&cache), Some(i)),
            trace(descriptor, None, Some(i))
        );
    }
    let mut changed = descriptor.clone();
    changed
        .vertex_descriptor
        .as_mut()
        .unwrap()
        .layouts
        .insert(0, VertexBufferLayoutDescriptor::new(Some(32)));
    let different = trace(&changed, None, None);
    assert_ne!(different.1, expected.1);
    assert_eq!(trace(&changed, Some(&cache), None), different);
    changed.vertex_descriptor.as_mut().unwrap().layouts.clear();
    let failed = trace(&changed, None, None);
    assert!(failed.0.is_err());
    assert_eq!(trace(&changed, Some(&cache), None), failed);
    assert!(cache
        .find(&Key::Render(dev.queried_render_descriptor_key(&changed)))
        .is_none());
    assert_eq!(trace(descriptor, Some(&cache), None), expected);
    assert!(ReflectionCache::default().find(&key).is_none());
}

#[test]
fn racing_misses_publish_one_entry_with_independent_destinations() {
    let (dev, descriptor) = fixture();
    let cache = ReflectionCache::default();
    let expected = trace(descriptor, None, None);
    let barrier = Barrier::new(3);
    std::thread::scope(|scope| {
        for _ in 0..3 {
            scope.spawn(|| {
                barrier.wait();
                for _ in 0..16 {
                    assert_eq!(trace(descriptor, Some(&cache), None), expected);
                }
            });
        }
    });
    assert_eq!(cache.0.lock().unwrap().len(), 1);
    let key = Key::Render(dev.queried_render_descriptor_key(descriptor));
    let weak = Arc::downgrade(&cache.find(&key).unwrap());
    drop(cache);
    assert!(weak.upgrade().is_none());
}

#[test]
fn callback_can_evict_its_own_response() {
    struct Context<'a> {
        cache: &'a ReflectionCache,
        calls: usize,
    }
    extern "C" fn evict(ctx: *mut c_void, _: &Meta, _: *const u8, _: usize) {
        let ctx = unsafe { &mut *ctx.cast::<Context<'_>>() };
        // Fail the count check instead of deadlocking if the lock is held.
        if ctx.cache.0.try_lock().is_err() {
            return;
        }
        if ctx.calls == 0 {
            for i in 0..MAX_RESPONSES {
                ctx.cache.publish(
                    Key::Render(PipelineKey::new([i as u8; 32])),
                    Events::default(),
                );
            }
        }
        ctx.calls += 1;
    }
    let (dev, d) = fixture();
    let cache = ReflectionCache::default();
    let mut ctx = Context {
        cache: &cache,
        calls: 0,
    };
    let sink = ReflectionSink {
        callback: Some(evict),
        lanes: [std::ptr::from_mut(&mut ctx).cast(); 5],
    };
    let expected = trace(d, None, None).1.iter().map(Vec::len).sum::<usize>();
    assert!(expected > 1);
    cache.render(dev, d, &sink).unwrap();
    assert_eq!(ctx.calls, expected);
    ctx.calls = 0;
    cache.render(dev, d, &sink).unwrap();
    assert_eq!(ctx.calls, expected);
    assert!(cache
        .find(&Key::Render(dev.queried_render_descriptor_key(d)))
        .is_none());
}

#[test]
fn storage_limits_do_not_shorten_the_visitor_budget() {
    extern "C" fn count(ctx: *mut c_void, _: &Meta, _: *const u8, _: usize) {
        unsafe { *ctx.cast::<usize>() += 1 };
    }
    let cache = ReflectionCache::default();
    let mut count_seen = 0usize;
    let mut events = Events::default();
    let mut writer = Writer {
        context: std::ptr::from_mut(&mut count_seen).cast(),
        callback: count,
        recording: Some(&mut events),
        left: 65536,
    };
    for _ in 0..65536 {
        assert!(writer.emit(Meta::default(), "a").is_some());
    }
    assert!(writer.emit(Meta::default(), "a").is_none());
    assert_eq!(count_seen, 65536);
    assert!(events.overflow);
    cache.publish(Key::Render(PipelineKey::new([42; 32])), events);
    assert!(cache.0.lock().unwrap().is_empty());
}

#[test]
fn tiny_responses_grow_on_demand_and_evict_by_entry_count() {
    let cache = ReflectionCache::default();
    assert_eq!(cache.0.lock().unwrap().capacity(), 0);
    let key = |i: usize| Key::Render(PipelineKey::new([i as u8; 32]));
    for i in 0..MAX_RESPONSES {
        let mut events = Events::default();
        events.push(Meta::default(), "b");
        cache.publish(key(i), events);
        if i == 0 {
            assert!(cache.0.lock().unwrap().capacity() < MAX_RESPONSES);
        }
    }
    assert!(cache.find(&key(0)).is_some());
    cache.publish(key(MAX_RESPONSES), Events::default());
    assert!(cache.find(&key(0)).is_some() && cache.find(&key(1)).is_none());
    let entries = cache.0.lock().unwrap();
    assert_eq!(entries.len(), MAX_RESPONSES);
    assert!(entries.iter().map(|(_, e)| e.bytes()).sum::<usize>() < MAX_TOTAL);
}

#[test]
fn a_large_response_evicts_multiple_entries_without_invalidating_a_replay() {
    fn response(bytes: usize) -> Events {
        let len = bytes - size_of::<(Meta, usize)>();
        let mut events = Events {
            entries: Vec::with_capacity(1),
            names: Vec::with_capacity(len),
            ..Events::default()
        };
        events.push(Meta::default(), &"x".repeat(len));
        for i in 0..5 {
            events.end_lane(i);
        }
        assert_eq!(events.bytes(), bytes);
        events
    }

    let key = |i: usize| Key::Render(PipelineKey::new([i as u8; 32]));
    let cache = ReflectionCache::default();
    let small = MAX_TOTAL / MAX_RESPONSES;
    let evictions = MAX_PAYLOAD / small;
    assert!(evictions > 1);
    cache.publish(key(0), response(small));
    let held = cache.find(&key(0)).unwrap();
    let weak = Arc::downgrade(&held);
    for i in 1..MAX_RESPONSES {
        cache.publish(key(i), response(small));
    }
    // Refresh an old key and check a duplicate cannot evict any entries.
    assert!(cache.find(&key(1)).is_some());
    cache.publish(key(1), response(MAX_PAYLOAD));
    assert_eq!(cache.0.lock().unwrap().len(), MAX_RESPONSES);
    cache.publish(key(MAX_RESPONSES), response(MAX_PAYLOAD));
    {
        let entries = cache.0.lock().unwrap();
        assert_eq!(entries.len(), MAX_RESPONSES + 1 - evictions);
        assert_eq!(
            entries.iter().map(|(_, e)| e.bytes()).sum::<usize>(),
            MAX_TOTAL
        );
        assert!(entries.iter().all(|(_, e)| e.bytes() <= MAX_PAYLOAD));
    }
    assert!(cache.find(&key(1)).is_some());
    assert!(cache.find(&key(0)).is_none());
    for i in 2..=evictions {
        assert!(cache.find(&key(i)).is_none());
    }
    let mut lanes: [Lane; 5] = Default::default();
    held.replay(
        &ReflectionSink {
            callback: Some(collect),
            lanes: lanes.each_mut().map(|v| std::ptr::from_mut(v).cast()),
        },
        5,
    )
    .unwrap();
    assert_eq!(lanes[0].len(), 1);
    assert_eq!(
        lanes[0][0].1,
        vec![b'x'; small - size_of::<(Meta, usize)>()]
    );
    assert!(lanes[1..].iter().all(Vec::is_empty));
    drop(held);
    assert!(weak.upgrade().is_none());
}

#[path = "compute_tests.rs"]
mod compute_tests;
