//! Side-process probe for the pairs in a WindowServer log. These are representative
//! descriptors for the available functions. The log can be older than this boot.

#[path = "support/ws.rs"]
mod ws;
use metal2vulkan_runtime::{Device, DeviceOptions, IndexClass, Library};
use std::collections::BTreeSet;
use std::time::Instant;

#[path = "support/probe.rs"]
mod probe;

const LOG: &str = "/private/var/tmp/rednavi-metal-0.log";

const LIBS: &[&str] = &[
    "/System/Library/Frameworks/CoreDisplay.framework/Versions/A/Resources/default.metallib",
    "/System/Library/Frameworks/QuartzCore.framework/Resources/default.metallib",
    "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/Resources/SkyLightShaders.air64.metallib",
    "/System/Library/Frameworks/MetalPerformanceShaders.framework/Versions/A/Frameworks/MPSImage.framework/Resources/default.metallib",
];

fn find<'a>(libs: &'a [Library], name: &str) -> Option<&'a Library> {
    libs.iter().find(|lib| lib.function(name).is_ok())
}

fn pairs_from_log(log: &str) -> Result<Vec<(String, String)>, String> {
    let text = std::fs::read_to_string(log).map_err(|e| format!("log {log}: {e}"))?;
    let mut pairs = BTreeSet::new();
    for line in text.lines() {
        let Some(rest) = line.split("render pipeline asked: vertex ").nth(1) else {
            continue;
        };
        let Some((vertex, fragment)) = rest.split_once(", fragment ") else {
            continue;
        };
        pairs.insert((vertex.to_string(), fragment.to_string()));
    }
    Ok(pairs.into_iter().collect())
}

fn main() {
    if let Err(msg) = run() {
        eprintln!("{msg}");
        std::process::exit(1);
    }
}

fn run() -> Result<(), String> {
    let args: Vec<_> = std::env::args().skip(1).collect();
    let (log, drivers) = match args.as_slice() {
        [flag, path, rest @ ..] if flag == "--log" => (path.as_str(), rest),
        other => (LOG, other),
    };
    let pairs = pairs_from_log(log)?;
    if pairs.is_empty() {
        return Err("no WindowServer pipeline pairs in the log".into());
    }
    let instance = probe::instance(drivers)?;
    let devices = instance
        .physical_devices()
        .map_err(|e| format!("physical devices: {e}"))?;
    let physical = devices
        .first()
        .ok_or_else(|| "no Vulkan device".to_string())?;
    physical.check().map_err(|e| format!("below floor: {e}"))?;
    let cache = std::env::temp_dir().join("rn-m2v-ws-shaders-cache");
    std::fs::create_dir_all(&cache).map_err(|e| format!("cache: {e}"))?;
    let mut options = DeviceOptions::default();
    options.pipeline_cache_dir = Some(cache);
    let device = Device::new(physical, options).map_err(|e| format!("Device::new: {e}"))?;
    device
        .grant_indices(IndexClass::Texture, 1, 4096)
        .map_err(|e| format!("texture indices: {e}"))?;
    device
        .grant_indices(IndexClass::Sampler, 1, 256)
        .map_err(|e| format!("sampler indices: {e}"))?;
    println!("device: opened");

    let mut libraries = Vec::new();
    for path in LIBS {
        let started = Instant::now();
        let bytes = std::fs::read(path).map_err(|e| format!("read {path}: {e}"))?;
        let library = Library::parse(&bytes).map_err(|e| format!("{path}: {e}"))?;
        println!(
            "library: {path} bytes {} functions {} in {:.2}s",
            bytes.len(),
            library.functions().count(),
            started.elapsed().as_secs_f64()
        );
        libraries.push(library);
    }

    println!("pairs: {}", pairs.len());

    let mut missing = 0usize;
    let mut failed = 0usize;
    for (vertex, fragment) in &pairs {
        let Some(vlib) = find(&libraries, vertex) else {
            println!("MISSING {vertex} + {fragment}: vertex unavailable");
            missing += 1;
            continue;
        };
        let Some(flib) = find(&libraries, fragment) else {
            println!("MISSING {vertex} + {fragment}: fragment unavailable");
            missing += 1;
            continue;
        };
        let started = Instant::now();
        let result = (|| {
            let descriptor = ws::descriptor(vlib, vertex, flib, fragment)?;
            device
                .new_render_pipeline_state(&descriptor, |samplers| {
                    Ok((1..=samplers.len() as u32).collect())
                })
                .map_err(|e| format!("{e}"))
        })();
        match result {
            Ok(_) => println!(
                "OK {vertex} + {fragment} in {:.2}s",
                started.elapsed().as_secs_f64()
            ),
            Err(e) => {
                println!("FAIL {vertex} + {fragment}: {e}");
                failed += 1;
            }
        }
    }
    let compiled = pairs.len() - missing - failed;
    println!(
        "ws shaders: {compiled} compiled, {failed} failed, {missing} missing of {} pairs",
        pairs.len()
    );
    if failed + missing == 0 {
        Ok(())
    } else {
        Err("incomplete WindowServer shader coverage".into())
    }
}
