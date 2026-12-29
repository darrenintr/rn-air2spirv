//! One live image per matching descriptor. The import retains its texture
//! and descriptor-index lease together. The texture never owns the import.
use super::*;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::OnceLock;

type Layout = (TextureDescriptor, u64, u64);
type Handles = (Texture, Option<Lease>);

// A plane never replaces its first successful mirrored image. Readers borrow
// the immutable root for the lifetime of the import. Only construction needs
// serialization, including failed attempts and incompatible wrappers.
pub(super) struct RootCache<T = Handles> {
    value: OnceLock<Root<T>>,
    creation: Mutex<()>,
}

impl<T: Send + Sync> RootCache<T> {
    pub(super) fn new() -> Self {
        Self {
            value: OnceLock::new(),
            creation: Mutex::new(()),
        }
    }

    fn unaliased(&self, aliased: &AtomicBool) -> Option<&Root<T>> {
        let root = self.value.get()?;
        (!aliased.load(Ordering::Acquire)).then_some(root)
    }

    fn resolve(
        &self,
        mirrored: bool,
        aliased: &AtomicBool,
        layout: Layout,
        create: impl FnOnce(bool) -> Result<(T, bool), String>,
    ) -> Result<T, String>
    where
        T: Clone,
    {
        if let Some(root) = self.unaliased(aliased).filter(|r| r.layout() == layout) {
            return Ok(root.handles.clone());
        }
        let _guard = self.creation.lock().unwrap_or_else(|e| e.into_inner());
        // A concurrent creator may have published while we were waiting.
        let publish = if let Some(root) = self.value.get() {
            if root.layout() == layout {
                return Ok(root.handles.clone());
            }
            // An incompatible wrapper may overlap this root's bytes. Refuse
            // layout shortcuts even if creating the wrapper later fails.
            aliased.store(true, Ordering::Release);
            false
        } else {
            mirrored
        };
        let (handles, linear) = create(publish)?;
        if publish {
            let (desc, offset, pitch) = layout;
            let root = Root {
                desc,
                offset,
                pitch,
                handles: handles.clone(),
                linear,
            };
            assert!(self.value.set(root).is_ok());
        }
        Ok(handles)
    }
}

pub(super) struct Root<T = Handles> {
    pub desc: TextureDescriptor,
    pub offset: u64,
    pub pitch: u64,
    handles: T,
    linear: bool,
}

impl<T> Root<T> {
    fn layout(&self) -> Layout {
        (self.desc, self.offset, self.pitch)
    }
}

impl Root {
    pub fn matches(&self, texture: &TextureHandle) -> bool {
        matches!((&self.handles.1,&texture.lease), (Some(a),Some(b)) if Arc::ptr_eq(a,b))
    }
}

impl SurfaceBinding {
    pub(super) fn image(
        &self,
        device: &DeviceHandle,
        desc: &TextureDescriptor,
        offset: u64,
        pitch: u64,
    ) -> Result<Handles, String> {
        self.root.resolve(
            self.mirror.is_some(),
            &self.aliased,
            (*desc, offset, pitch),
            |publish| {
                let (lease, index) =
                    resources::reserve_texture_lease(device, desc.pixel_format, desc.usage)?;
                let mut linear = publish
                    && self.owner.chroma.is_none()
                    && damage::layout(desc, offset, pitch, self.buffer.length())
                    && matches!(
                        self.buffer.texture_copy_cause(desc, offset, pitch),
                        Ok(None)
                    );
                let ordinary = || self.buffer.new_texture(desc, index, offset, pitch);
                let texture = if linear {
                    self.buffer
                        .new_texture_in_place(desc, index, offset, pitch)
                        .or_else(|_| {
                            linear = false;
                            ordinary()
                        })
                } else {
                    ordinary()
                }
                .map_err(|e| format!("texture over host: {e}"))?;
                Ok(((texture, lease), linear))
            },
        )
    }

    pub(super) fn unaliased_root(&self) -> Option<&Root> {
        self.root.unaliased(&self.aliased)
    }

    pub(super) fn layout(&self, texture: &TextureHandle) -> Option<(u32, u32, u64)> {
        let r = self.unaliased_root()?;
        (r.linear && r.matches(texture)).then_some((r.desc.width, r.desc.height, r.pitch))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Barrier;

    fn layout(offset: u64) -> Layout {
        (
            TextureDescriptor::new(TextureType::Type2D, PixelFormat::BGRA8Unorm, 1920, 1080),
            offset,
            7680,
        )
    }

    #[test]
    fn failed_and_unmirrored_creations_leave_the_slot_empty() {
        let cache = RootCache::<u32>::new();
        let alias = AtomicBool::new(false);
        for key in [1, 2] {
            let image = cache.resolve(false, &alias, layout(0), |publish| {
                assert!(!publish);
                Ok((key, false))
            });
            assert_eq!(image, Ok(key));
            assert!(cache.value.get().is_none());
        }
        let error = cache.resolve(true, &alias, layout(0), |_| Err("lease".into()));
        assert_eq!(error, Err("lease".into()));
        assert!(cache.value.get().is_none());
        assert!(!alias.load(Ordering::Acquire));
        assert_eq!(
            cache.resolve(true, &alias, layout(0), |_| Ok((3, false))),
            Ok(3)
        );
        let root = cache.unaliased(&alias).unwrap();
        assert_eq!(root.handles, 3);
        assert!(!root.linear);
    }

    #[test]
    fn racing_imports_share_one_root_and_borrowed_reads_do_not_retain() {
        let cache = RootCache::<Arc<()>>::new();
        let alias = AtomicBool::new(false);
        let start = Barrier::new(4);
        let request = || {
            start.wait();
            cache
                .resolve(true, &alias, layout(0), |_| Ok((Arc::new(()), true)))
                .unwrap()
        };
        let images = std::thread::scope(|s| {
            let workers = [(); 4].map(|_| s.spawn(request));
            workers.map(|w| w.join().unwrap())
        });
        let root = &cache.unaliased(&alias).unwrap().handles;
        assert!(images.iter().all(|image| Arc::ptr_eq(root, image)));
        assert_eq!(Arc::strong_count(root), 5);
        drop(images);
        assert_eq!(Arc::strong_count(root), 1);
    }

    #[test]
    fn incompatible_creation_excludes_layout_before_failure_and_never_replaces_root() {
        let cache = RootCache::new();
        let alias = AtomicBool::new(false);
        cache
            .resolve(true, &alias, layout(0), |_| Ok((1, true)))
            .unwrap();
        let failure = cache.resolve(true, &alias, layout(4), |publish| {
            assert!(!publish);
            std::thread::scope(|s| {
                s.spawn(|| {
                    assert!(cache.unaliased(&alias).is_none());
                    assert!(cache.creation.try_lock().is_err());
                });
            });
            Err("image".into())
        });
        assert_eq!(failure, Err("image".into()));
        assert!(cache.unaliased(&alias).is_none());
        assert_eq!(
            cache.resolve(true, &alias, layout(4), |_| Ok((2, false))),
            Ok(2)
        );
        assert_eq!(cache.resolve(true, &alias, layout(0), |_| panic!()), Ok(1));
        assert!(cache.unaliased(&alias).is_none());
    }

    #[test]
    fn changed_pitch_or_format_cannot_reuse_the_preferred_image() {
        let mut format = layout(0);
        format.0.pixel_format = PixelFormat::RGBA8Unorm;
        let mut pitch = layout(0);
        pitch.2 += 256;
        for alternate in [format, pitch] {
            let cache = RootCache::new();
            let alias = AtomicBool::new(false);
            cache
                .resolve(true, &alias, layout(0), |_| Ok((1, true)))
                .unwrap();
            let result = cache.resolve(true, &alias, alternate, |publish| {
                assert!(!publish);
                Ok((2, false))
            });
            assert_eq!(result, Ok(2));
            assert!(cache.unaliased(&alias).is_none());
            assert_eq!(cache.resolve(true, &alias, layout(0), |_| panic!()), Ok(1));
        }
    }

    // Same descriptor, two texture handle references and one lease. Measure
    // only the CPU cost of a matching import and the two snapshot lookups.
    #[test]
    #[ignore = "isolated CPU timing"]
    fn measure_root_reads() {
        use std::{hint::black_box, time::Instant};
        let key = layout(0);
        let lease = Arc::new(());
        let handles = (Arc::new(()), Arc::new(()), lease.clone());
        let old = Mutex::new(Some(Root {
            desc: key.0,
            offset: key.1,
            pitch: key.2,
            handles: handles.clone(),
            linear: true,
        }));
        let new = RootCache::new();
        let alias = AtomicBool::new(false);
        new.resolve(true, &alias, key, |_| Ok((handles, true)))
            .unwrap();
        let dimensions = |r: &Root<(Arc<()>, Arc<()>, Arc<()>)>| {
            (r.linear && Arc::ptr_eq(&r.handles.2, black_box(&lease))).then_some((
                r.desc.width,
                r.desc.height,
                r.pitch,
            ))
        };
        let mut samples = [[0; 9]; 4];
        for i in 0..9 {
            for k in [0, 1, 2, 3].map(|k| k ^ (i % 2)) {
                let start = Instant::now();
                for _ in 0..100_000 {
                    match k {
                        0 => {
                            let locked = black_box(&old).lock().unwrap();
                            let r = locked.as_ref().unwrap();
                            assert_eq!(r.layout(), black_box(key));
                            let hit = r.handles.clone();
                            drop(locked);
                            black_box(hit);
                        }
                        1 => {
                            let hit = black_box(&new)
                                .resolve(true, &alias, black_box(key), |_| panic!())
                                .unwrap();
                            black_box(hit);
                        }
                        2 => {
                            assert!(!alias.load(Ordering::Acquire));
                            let locked = black_box(&old).lock().unwrap();
                            let r = locked.as_ref().unwrap();
                            black_box(dimensions(r));
                            drop(locked);
                            black_box(
                                black_box(&old)
                                    .lock()
                                    .unwrap()
                                    .as_ref()
                                    .unwrap()
                                    .desc
                                    .pixel_format,
                            );
                        }
                        _ => {
                            let r = black_box(&new).unaliased(&alias).unwrap();
                            black_box(dimensions(r));
                            black_box(black_box(&new).unaliased(&alias).unwrap().desc.pixel_format);
                        }
                    }
                }
                samples[k][i] = start.elapsed().as_nanos();
            }
        }
        for (label, mut times) in [
            "import mutex",
            "import once",
            "snapshot mutex",
            "snapshot once",
        ]
        .into_iter()
        .zip(samples)
        {
            times.sort_unstable();
            eprintln!("{label} {:.2} ns/op", times[4] as f64 / 100_000.);
        }
    }
}
