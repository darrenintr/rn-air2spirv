// SPDX-License-Identifier: LGPL-3.0-or-later
//! Compile two output formats from a captured stage pair. No draws or submissions.
use metal2vulkan::library::CompiledFunction;
use metal2vulkan_runtime::{
    ColorAttachmentDescriptor, Device, DeviceOptions, IndexClass, Instance, PixelFormat,
    RenderPipelineDescriptor, StageSource,
};
use std::{env, fs, path::Path, time::Instant};

fn cpu_us() -> u64 {
    let mut t = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    assert_eq!(
        unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut t) },
        0
    );
    t.tv_sec as u64 * 1_000_000 + t.tv_nsec as u64 / 1000
}

fn main() {
    let args: Vec<_> = env::args_os().skip(1).collect();
    let [vk_dir, vertex, fragment, first, second] = args.as_slice() else {
        panic!("run via replay.py with explicit inputs");
    };
    let scratch = env::current_dir().unwrap();
    assert_eq!(
        env::var_os("MESA_SHADER_CACHE_DIR").unwrap(),
        scratch.join("mesa")
    );
    assert!(!scratch.join("mesa").exists() && !scratch.join("runtime").exists());

    // The runtime can tear down asynchronously. Keep the ICD loaded for the process.
    let vk = Path::new(vk_dir);
    let lib = Box::leak(Box::new(
        unsafe { libloading::Library::new(vk.join("libvulkan_radeon.dylib")) }.unwrap(),
    ));
    let proc =
        unsafe { lib.get::<ash::vk::PFN_vkGetInstanceProcAddr>(b"vk_icdGetInstanceProcAddr\0") }
            .unwrap();
    let instance =
        unsafe { Instance::with_drivers(Some(&vk.join("libvulkan.1.dylib")), &[], &[*proc]) }
            .unwrap();
    let physicals = instance.physical_devices().unwrap();
    let physical = physicals
        .iter()
        .find(|p| p.check().is_ok())
        .expect("no compatible GPU");
    let caps = physical.check().unwrap();
    eprintln!(
        "pipeline_libraries={} float16={}",
        caps.pipeline_libraries, caps.float16
    );
    let mut options = DeviceOptions::default();
    options.pipeline_cache_dir = Some(scratch.join("runtime"));
    let device = Device::new(physical, options).unwrap();
    for class in [IndexClass::Texture, IndexClass::Sampler] {
        let range = class.range();
        device
            .grant_indices(class, range.start, range.len() as u32)
            .unwrap();
    }

    let read = |file| {
        let bytes = fs::read(file).unwrap();
        StageSource::Compiled(CompiledFunction::from_bytes(&bytes, device.translator()).unwrap())
    };
    let mut desc = RenderPipelineDescriptor::new(read(vertex));
    desc.fragment = Some(read(fragment));
    let mut made = Vec::new();
    for fmt in [first, second] {
        let value = fmt.to_str().unwrap().parse::<u32>().unwrap();
        let color = ColorAttachmentDescriptor::new(PixelFormat::try_from(value).unwrap());
        desc.color_attachments[0] = Some(color);
        let before = device.counters().metrics();
        let tm = Instant::now();
        let tc = cpu_us();
        let state = device
            .new_render_pipeline_state(&desc, |samplers| Ok((1..=samplers.len() as u32).collect()))
            .unwrap();
        let prepare_us = tm.elapsed().as_micros();
        let prepare_cpu_us = cpu_us() - tc;
        let tm = Instant::now();
        let tc = cpu_us();
        state.finish_pipeline().unwrap();
        let finish_us = tm.elapsed().as_micros();
        let finish_cpu_us = cpu_us() - tc;
        let after = device.counters().metrics();
        println!(
            concat!(
                "{{\"format\":{},\"bytes\":{},\"prepare_us\":{},\"prepare_cpu_us\":{},",
                "\"finish_us\":{},\"cpu_us\":{},\"front_us\":{},\"back_us\":{},",
                "\"link_us\":{},\"hits\":{},\"misses\":{}}}"
            ),
            value,
            state.allocated_size(),
            prepare_us,
            prepare_cpu_us,
            finish_us,
            finish_cpu_us,
            (after.front_library_nanos - before.front_library_nanos) / 1000,
            (after.back_library_nanos - before.back_library_nanos) / 1000,
            (after.pipeline_link_nanos - before.pipeline_link_nanos) / 1000,
            after.pipeline_cache_hits - before.pipeline_cache_hits,
            after.pipeline_cache_misses - before.pipeline_cache_misses
        );
        made.push(state);
    }
}
