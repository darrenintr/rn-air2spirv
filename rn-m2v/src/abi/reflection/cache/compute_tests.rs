use super::*;
use metal2vulkan::{
    library::FunctionConstantValue,
    metal::{AttributeFormat, DataType, Mutability},
    pipeline::{LinkedFunction, StageInputAttributeDescriptor, StageInputDescriptor},
};

fn kernel() -> &'static ComputePipelineDescriptor {
    static KERNEL: OnceLock<ComputePipelineDescriptor> = OnceLock::new();
    KERNEL.get_or_init(|| {
        let air = std::process::Command::new("clang")
            .args([
                "-c",
                "-emit-llvm",
                "-Wno-override-module",
                "shaders/copy_word.ll",
                "-o",
                "-",
            ])
            .output()
            .unwrap();
        assert!(air.status.success());
        let lib = Library::from_air(&air.stdout).unwrap();
        let f = FunctionDescriptor::new(lib.function("copy_word").unwrap()).with_specialized(true);
        ComputePipelineDescriptor::new(StageSource::Function(f))
    })
}

fn request(
    d: &ComputePipelineDescriptor,
    cache: Option<&ReflectionCache>,
    valid: bool,
) -> (Result<(), String>, Lane) {
    let mut lane = Lane::new();
    let mut sink = ReflectionSink {
        callback: Some(collect),
        lanes: [std::ptr::null_mut(); 5],
    };
    if valid {
        sink.lanes[0] = std::ptr::from_mut(&mut lane).cast();
    }
    let result = match cache {
        None => d
            .reflection(&Budget::standard())
            .map_err(|e| e.to_string())
            .and_then(|r| sink.compute(r)),
        Some(c) => c.compute(&fixture().0, d, &sink),
    };
    (result, lane)
}

#[test]
fn compute_replays_only_its_lane_and_never_saves_a_failed_visit() {
    let d = kernel();
    let cache = ReflectionCache::default();
    let expected = request(d, None, true);
    assert!(expected.0.is_ok() && !expected.1.is_empty());
    let failed = request(d, None, false);
    assert!(failed.0.is_err() && failed.1.is_empty());
    assert_eq!(request(d, Some(&cache), false), failed);
    assert!(cache.0.lock().unwrap().is_empty());
    assert_eq!(request(d, Some(&cache), true), expected);
    assert_eq!(request(d, Some(&cache), false), failed);
    assert_eq!(request(d, Some(&cache), true), expected);
    assert_eq!(cache.0.lock().unwrap().len(), 1);
}

#[test]
fn compute_keys_separate_every_abi_input_and_bypass_other_shapes() {
    let dev = &fixture().0;
    let mut keys = Vec::new();
    for mode in 0..11 {
        let mut d = kernel().clone();
        let StageSource::Function(f) = &mut d.kernel else {
            unreachable!()
        };
        match mode {
            0 => (),
            1 => d.required_threads_per_threadgroup = Some([8, 1, 1]),
            2 => d.support_adding_binary_functions = true,
            3 => d.support_indirect_command_buffers = true,
            4 => d.max_total_threads_per_threadgroup = Some(64),
            5 => d.threadgroup_size_is_multiple_of_execution_width = true,
            6..=9 => {
                let ty = if mode == 9 {
                    DataType::Int
                } else {
                    DataType::UInt
                };
                let value =
                    FunctionConstantValue::new(ty, u32::from(mode == 8).to_le_bytes().to_vec());
                if mode == 7 {
                    f.constants.by_name.insert("flag".into(), value);
                } else {
                    f.constants.by_index.insert(127, value);
                }
            }
            _ => d.required_threads_per_threadgroup = Some([1, 8, 1]),
        }
        let key = Key::compute(dev, &d).unwrap();
        assert!(!keys.contains(&key), "{mode}");
        keys.push(key);
    }
    for mode in 0..7 {
        let mut d = kernel().clone();
        let StageSource::Function(f) = &mut d.kernel else {
            unreachable!()
        };
        match mode {
            0 => f.specialized = false,
            1 => f
                .linked
                .functions
                .push(LinkedFunction::new(f.function.clone())),
            2 => d.max_call_stack_depth = 2,
            3 => {
                d.buffers.insert(0, Mutability::Immutable);
            }
            4 => d.needs_custom_border_color_samplers = true,
            5 => d.open_cl_mode_enabled = true,
            _ => {
                let mut input = StageInputDescriptor::new();
                input.attributes.insert(
                    0,
                    StageInputAttributeDescriptor::new(AttributeFormat::Float, 0, 0),
                );
                d.stage_input = Some(input);
            }
        }
        assert!(Key::compute(dev, &d).is_none());
        let cache = ReflectionCache::default();
        let reference = request(&d, None, true);
        if mode == 6 {
            assert!(reference.0.is_err());
        }
        assert_eq!(request(&d, Some(&cache), true), reference);
        assert!(cache.0.lock().unwrap().is_empty());
    }
}

#[test]
fn render_and_compute_cannot_alias_and_share_the_entry_limit() {
    let (dev, d) = fixture();
    let key = Key::compute(dev, kernel()).unwrap();
    let Key::Compute { pipeline, .. } = key else {
        unreachable!()
    };
    let cache = ReflectionCache::default();
    cache.publish(Key::Render(pipeline), Events::default());
    assert!(cache.find(&key).is_none());
    let expected = request(kernel(), None, true);
    let render = trace(d, None, None);
    let barrier = Barrier::new(2);
    std::thread::scope(|scope| {
        scope.spawn(|| {
            barrier.wait();
            for _ in 0..12 {
                assert_eq!(request(kernel(), Some(&cache), true), expected);
            }
        });
        barrier.wait();
        for _ in 0..12 {
            assert_eq!(trace(d, Some(&cache), None), render);
        }
    });
    assert_eq!(cache.0.lock().unwrap().len(), 3);
    let held = cache.find(&key).unwrap();
    for i in 0..MAX_RESPONSES {
        cache.publish(
            Key::Render(PipelineKey::new([i as u8; 32])),
            Events::default(),
        );
    }
    assert!(cache.find(&key).is_none());
    assert_eq!(cache.0.lock().unwrap().len(), MAX_RESPONSES);
    let mut lane = Lane::new();
    let mut sink = ReflectionSink {
        callback: Some(collect),
        lanes: [std::ptr::null_mut(); 5],
    };
    sink.lanes[0] = std::ptr::from_mut(&mut lane).cast();
    held.replay(&sink, 1).unwrap();
    assert_eq!(lane, expected.1);
}
