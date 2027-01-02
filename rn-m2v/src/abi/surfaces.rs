//! Reuse the device copy of an imported IOSurface across compositor passes.
//! CPU-visible pixels still have to be complete before the adapter publishes
//! the unlock seed. No scanout ownership or display connection is involved.

use super::*;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

pub type ReadSeed = extern "C" fn(*mut c_void) -> u32;
pub(super) const DEFAULT_LIMIT: u64 = 256 << 20;
// Keep the normal client budget unchanged. A compositor can hold the
// surfaces of several windows while preparing a second set for display.
pub(super) const COMPOSITOR_LIMIT: u64 = 512 << 20;
const UNKNOWN: u64 = u64::MAX;
static RESERVED: AtomicU64 = AtomicU64::new(0);
static PEAK: AtomicU64 = AtomicU64::new(0);
static LIMIT_MISSES: AtomicU64 = AtomicU64::new(0);

pub(super) fn occupancy() -> (u64, u64, u64) {
    (
        RESERVED.load(Ordering::Relaxed),
        PEAK.load(Ordering::Relaxed),
        LIMIT_MISSES.load(Ordering::Relaxed),
    )
}

// Called once by the admitted compositor, before publishing its device.
#[no_mangle]
pub unsafe extern "C" fn rn_m2v_compositor_mirrors(device: *mut DeviceHandle) {
    if let Some(d) = device.as_mut() {
        d.mirror_limit = COMPOSITOR_LIMIT;
    }
}

struct Reservation(u64);

impl Reservation {
    fn take(bytes: u64, limit: u64) -> Option<Self> {
        RESERVED
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |used| {
                used.checked_add(bytes).filter(|&n| n <= limit)
            })
            .ok()
            .map(|old| {
                PEAK.fetch_max(old + bytes, Ordering::Relaxed);
                Self(bytes)
            })
    }
}

impl Drop for Reservation {
    fn drop(&mut self) {
        RESERVED.fetch_sub(self.0, Ordering::Relaxed);
    }
}

// Optional raw reference for the final compositor output only. Never
// compare against host pages or use a previous scanout slot as a baseline.
#[cfg(feature = "corner-aa")]
struct Reference {
    buffer: Buffer,
    _block: Block,
    charge: Reservation,
}

#[cfg(feature = "corner-aa")]
static REFERENCE_BYTES: AtomicU64 = AtomicU64::new(0);

#[cfg(feature = "corner-aa")]
impl Drop for Reference {
    fn drop(&mut self) {
        REFERENCE_BYTES.fetch_sub(self.charge.0, Ordering::Relaxed);
    }
}

#[cfg(feature = "corner-aa")]
impl Reference {
    fn new(device: &Device) -> Option<Self> {
        // Leave room for later ordinary mirrors. Failure keeps the normal
        // full synchronization, with no repeated allocation in the hot path.
        let limit = COMPOSITOR_LIMIT - (64 << 20);
        let cap = 32 << 20;
        if RESERVED
            .load(Ordering::Relaxed)
            .saturating_add(NATIVE_BYTES)
            > limit
            || REFERENCE_BYTES
                .load(Ordering::Relaxed)
                .saturating_add(NATIVE_BYTES)
                > cap
        {
            return None;
        }
        let block = device.take_block(MemoryClass::Private, NATIVE_BYTES).ok()?;
        if !block.device_local || block.contents.is_some() {
            return None;
        }
        let charge = Reservation::take(block.len, limit)?;
        let buffer = device.new_buffer(block.id, 0, NATIVE_BYTES, None).ok()?;
        REFERENCE_BYTES
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |used| {
                used.checked_add(block.len).filter(|&n| n <= cap)
            })
            .ok()?;
        Some(Self {
            buffer,
            _block: block,
            charge,
        })
    }
}

pub(super) struct Mirror {
    #[cfg(feature = "corner-aa")]
    reference: std::sync::OnceLock<Option<Reference>>,
    _block: Block,
    host: Buffer,
    history: Mutex<handoff::History>,
    may_be_pending: AtomicBool,
    _reservation: Reservation,
    id: u32,
    read: ReadSeed,
    seen: AtomicU64,
    compositor: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum MirrorFailure {
    Budget,
    Unavailable,
}

impl Mirror {
    pub(super) fn reclaimable_bytes(&self) -> Option<u64> {
        self.history
            .try_lock()
            .is_ok_and(|h| h.latest.is_none() && h.lost.is_none() && !h.local)
            .then(|| {
                let bytes = self._reservation.0;
                #[cfg(feature = "corner-aa")]
                let bytes = bytes
                    + self
                        .reference
                        .get()
                        .and_then(Option::as_ref)
                        .map_or(0, |r| r.charge.0);
                bytes
            })
    }

    pub(super) fn make(
        device: &Device,
        id: u32,
        span: std::ops::Range<u64>,
        host: &Block,
        read: Option<ReadSeed>,
        limit: u64,
    ) -> Result<(Buffer, Self), MirrorFailure> {
        use MirrorFailure::{Budget, Unavailable};
        let read = read.ok_or(Unavailable)?;
        let len = span.end.checked_sub(span.start).ok_or(Unavailable)?;
        if id == 0 || len == 0 || span.end > host.len || device.has_unified_memory() {
            return Err(Unavailable);
        }
        if RESERVED.load(Ordering::Relaxed).saturating_add(len) > limit {
            LIMIT_MISSES.fetch_add(1, Ordering::Relaxed);
            return Err(Budget);
        }
        let private = device
            .take_block(MemoryClass::Private, len)
            .map_err(|_| Unavailable)?;
        if !private.device_local {
            return Err(Unavailable);
        }
        // Charge the rounded allocation. Only the unrounded host span is valid.
        let Some(reservation) = Reservation::take(private.len, limit) else {
            LIMIT_MISSES.fetch_add(1, Ordering::Relaxed);
            return Err(Budget);
        };
        let buffer = device
            .new_managed_buffer((host.id, span.start), Some((private.id, 0)), len, len)
            .map_err(|_| Unavailable)?;
        Ok((
            buffer,
            Self {
                #[cfg(feature = "corner-aa")]
                reference: Default::default(),
                _block: private,
                host: device
                    .new_buffer(host.id, span.start, len, None)
                    .map_err(|_| Unavailable)?,
                history: Mutex::new(handoff::History::default()),
                may_be_pending: AtomicBool::new(false),
                _reservation: reservation,
                id,
                read,
                seen: AtomicU64::new(UNKNOWN),
                compositor: limit == COMPOSITOR_LIMIT,
            },
        ))
    }

    fn prepare(&self, import: &SurfaceBinding, seed: u32) -> Result<bool, String> {
        // Check here, after encoding. A retained texture may live across many
        // writes from another process, including partial updates.
        refresh_seed(&self.seen, seed, || {
            import
                .buffer
                .did_modify_range(0, import.buffer.length())
                .map_err(|e| format!("refresh IOSurface: {e}"))
        })
    }
}

fn refresh_seed(
    seen: &AtomicU64,
    seed: u32,
    upload: impl FnOnce() -> Result<(), String>,
) -> Result<bool, String> {
    let seed = u64::from(seed);
    if seed != 0 && seen.load(Ordering::Acquire) == seed {
        return Ok(false);
    }
    upload()?;
    seen.store(seed, Ordering::Release);
    Ok(true)
}

impl SurfaceBinding {
    // CPU replacement is outside the draw stream. Never re-use the old damage
    // baseline, even if the caller has not yet published an unlock seed.
    pub(super) fn invalidate_export(&self) {
        if let Some(m) = &self.mirror {
            let mut h = m.history.lock().unwrap_or_else(|e| e.into_inner());
            h.baseline = None;
            m.seen.store(UNKNOWN, Ordering::Release);
        }
    }
}

// An IOSurface may be bound before a pipeline, reused in another pass or
// used as a render target in the same command. A confirmed write dominates
// all other accesses. Only drop potential render shader writebacks when
// every bound render pipeline in the command is proven read-only.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Use {
    Read,
    RenderBinding,
    Write,
}

impl Use {
    fn needs_sync(self, render_may_write: Option<bool>) -> bool {
        match self {
            Self::Read => false,
            Self::RenderBinding => render_may_write.unwrap_or(true),
            Self::Write => true,
        }
    }
}

struct Access {
    import: SurfaceBinding,
    usage: Use,
    descriptor: TextureUsage,
    zero_seed: bool,
    refreshed: bool,
    patch_bytes: u64,
    seed: u32,
}

// First gate that prevented a region export. Only full mirrored exports
// increment a counter, so a successful patch or a local writer has no miss.
#[derive(Default, Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
enum PatchMiss {
    #[default]
    NoCandidate,
    Complex,
    Pending,
    Clear,
    AliasOrLocal,
    Baseline,
    UnknownBounds,
    OverBudget,
}

impl PatchMiss {
    fn output(clear: bool, alias_or_local: bool, can_patch: bool, bounds_known: bool) -> Self {
        if clear {
            Self::Clear
        } else if alias_or_local {
            Self::AliasOrLocal
        } else if !can_patch {
            Self::Baseline
        } else if !bounds_known {
            Self::UnknownBounds
        } else {
            Self::OverBudget
        }
    }
}

#[cfg(feature = "corner-aa")]
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
enum Export {
    #[default]
    Normal,
    Prime,
    FusedPrime,
    Delta,
}

#[cfg(feature = "corner-aa")]
impl Export {
    fn select(h: &handoff::History, seed: u32, pending: bool, alias: bool, blit: bool) -> Self {
        if blit || h.host_only || !handoff::can_patch(h.baseline, seed, h.local, pending, alias) {
            Self::Normal
        } else if h.captured {
            Self::Delta
        } else {
            Self::Prime
        }
    }

    // This replaces a full export, never a conditional one. Queue
    // serialization and the flight chain still own predecessor ordering.
    // No older reference contents are used. Only comparison-enabled
    // compositor output may opt in, preserving the normal motion path.
    fn with_comparison(self, h: &handoff::History, pending: bool, alias: bool, blit: bool) -> Self {
        if self == Self::Prime
            || (pending && !alias && !blit && !h.local && !h.host_only && h.lost.is_none())
        {
            Self::FusedPrime
        } else {
            self
        }
    }

    // Warm up a device-local reference with the ordinary full export.
    // After confirmation one GPU pass owns both the per-pixel export
    // and the independently filtered display output.
    fn prepare<'a>(
        self,
        a: &'a Access,
        input: Option<&mut corner_aa::Input<'a>>,
        blit: &mut BlitCommandEncoder,
    ) -> Result<Self, String> {
        if self == Self::Normal || a.patch_bytes != 0 {
            return Ok(Self::Normal);
        }
        let m = a.import.mirror.as_ref().unwrap();
        let Some(raw) = m.reference.get().and_then(Option::as_ref) else {
            return Ok(Self::Normal);
        };
        let Some(input) = input else {
            return Ok(Self::Normal);
        };
        if self == Self::FusedPrime {
            return Ok(if input.enable_prime(&raw.buffer, &m.host) {
                Self::FusedPrime
            } else {
                Self::Normal
            });
        }
        if self == Self::Delta {
            if !input.enable_delta(&raw.buffer, &m.host) {
                return Ok(Self::Normal);
            }
        } else {
            blit.copy_from_buffer_to_buffer(&a.import.buffer, 0, &raw.buffer, 0, NATIVE_BYTES)
                .map_err(|e| format!("raw compositor reference: {e}"))?;
        }
        Ok(self)
    }
}

struct Snapshot {
    image: Texture,
    slot: Buffer,
    #[cfg(feature = "corner-aa")]
    linear: SurfaceBinding,
}

#[derive(Default)]
pub(super) struct Surfaces {
    list: Vec<Access>,
    // Shared planes bypass managed transfers. Hold eligible fallbacks until
    // completion so reimport cannot replace them while a command uses them.
    pub(super) fallbacks: Vec<Arc<SharedHostImport>>,
    damage: damage::Damage,
    target: Option<(SurfaceBinding, Texture, u64)>,
    native: Option<(SurfaceBinding, Buffer)>,
    snapshot: Option<Snapshot>,
    #[cfg(feature = "corner-aa")]
    corner: Option<(Arc<corner_aa::Pass>, Buffer)>,
    #[cfg(feature = "corner-aa")]
    comparison: Option<(Buffer, Buffer)>,
    #[cfg(feature = "corner-aa")]
    corner_encoded: bool,
    #[cfg(feature = "corner-aa")]
    corner_linear: bool,
    #[cfg(feature = "corner-aa")]
    export: Export,
    #[cfg(feature = "corner-aa")]
    pub(super) explicit_blit: bool,
    complex: bool,
    patch_miss: PatchMiss,
    multiple_passes: bool,
    clear: bool,
    queue: u64,
    flight: Option<Arc<handoff::Flight>>,
    local: bool,
    chained: u64,
    x420_reused: u64,
    x420_refreshed: u64,
    render_may_write: Option<bool>,
}

impl Surfaces {
    pub(super) fn render_pipeline(&mut self, may_write: bool) {
        *self.render_may_write.get_or_insert(false) |= may_write;
    }

    pub(super) fn record_shader(&mut self, texture: &TextureHandle, render: bool) {
        let write = texture.usage.is_empty()
            || texture
                .usage
                .intersects(TextureUsage::SHADER_WRITE | TextureUsage::BLOCK_WRITES_ONLY);
        if render && write {
            self.add(texture, Use::RenderBinding);
        } else {
            self.record(texture, write);
        }
    }

    pub(super) fn record(&mut self, texture: &TextureHandle, write: bool) {
        if write {
            self.reject();
        }
        self.add(texture, if write { Use::Write } else { Use::Read });
    }

    fn add(&mut self, texture: &TextureHandle, usage: Use) {
        let Some(import) = &texture.shared_host else {
            return;
        };
        if usage != Use::Write && self.target.as_ref().is_some_and(|(s, _, _)| s.same(import)) {
            self.reject();
        }
        if import.mirror.is_none() {
            if import.owner.retry_x420
                && !self
                    .fallbacks
                    .iter()
                    .any(|held| Arc::ptr_eq(held, &import.owner))
            {
                self.fallbacks.push(import.owner.clone());
            }
            return;
        }
        if let Some(prev) = self.list.iter_mut().find(|a| a.import.same(import)) {
            prev.usage = prev.usage.max(usage);
        } else {
            self.list.push(Access {
                import: import.clone(),
                descriptor: texture.usage,
                zero_seed: false,
                refreshed: false,
                patch_bytes: 0,
                seed: 0,
                usage,
            });
        }
    }

    // Count each mirrored plane once per command, under its first binding.
    pub(super) fn count(&self, totals: &mut pacing::SurfacesUsed) {
        #[cfg(feature = "corner-aa")]
        if self.corner_encoded {
            totals.corner_commands += 1;
            totals.corner_linear += u64::from(self.corner_linear);
            totals.corner_delta += u64::from(self.export == Export::Delta);
            totals.corner_prime +=
                u64::from(matches!(self.export, Export::Prime | Export::FusedPrime));
            totals.corner_fused += u64::from(self.export == Export::FusedPrime);
        }
        totals.chained += self.chained;
        totals.x420_reused += self.x420_reused;
        totals.x420_refreshed += self.x420_refreshed;
        for a in &self.list {
            let bin = if a.descriptor.is_empty() {
                0
            } else if a.descriptor == TextureUsage::SHADER_READ {
                1
            } else if a.descriptor == (TextureUsage::SHADER_READ | TextureUsage::RENDER_TARGET) {
                2
            } else {
                3
            };
            totals.usage[bin] += 1;
            totals.mirrored += 1;
            totals.zero_seed += u64::from(a.zero_seed);
            let writes = a.usage.needs_sync(self.render_may_write);
            if a.refreshed {
                totals.refresh_bytes[usize::from(writes)] += a.import.buffer.length();
            }
            if writes {
                if self.local {
                    totals.local += 1;
                } else if a.patch_bytes != 0 {
                    totals.patches += 1;
                    totals.patch_bytes += a.patch_bytes;
                    totals.requested += a.patch_bytes;
                    if self.multiple_passes || self.damage.regions().len() > 1 {
                        // Both cases previously requested a full managed sync.
                        totals.sparse_outputs += 1;
                        totals.sparse_saved += a.import.buffer.length() - a.patch_bytes;
                    }
                } else {
                    // Retain the conservative logical size. The conditional
                    // kernel does not read back a changed-pixel counter.
                    totals.requested += a.import.buffer.length();
                    let n = &mut totals.patch_misses[self.patch_miss as usize];
                    *n = n.saturating_add(1);
                }
            } else if a.usage == Use::RenderBinding {
                totals.avoided += a.import.buffer.length();
            }
        }
    }

    pub(super) fn new(queue: u64) -> Self {
        Self {
            queue,
            ..Self::default()
        }
    }

    // Once another pass has ruled out a sole writer, a root lookup cannot
    // restore it. The caller still records the write and holds any fallback.
    fn attachment_layout(
        &mut self,
        size: (u32, u32),
        lookup: impl FnOnce() -> Option<(u32, u32, u64)>,
    ) -> Option<(u32, u32, u64)> {
        if self.complex {
            self.patch_miss = PatchMiss::Complex;
            return None;
        }
        lookup().filter(|&(w, h, _)| size == (0, 0) || size == (w, h))
    }

    pub(super) fn attachment(&mut self, texture: &TextureHandle, load: u32, store: u32) {
        self.attachment_sized(texture, load, store, (0, 0));
    }

    // Only consecutive LOAD/STORE passes on the exact same cached root
    // can extend the damage. Reads of that root and other writers reject it.
    pub(super) fn attachment_sized(
        &mut self,
        texture: &TextureHandle,
        load: u32,
        store: u32,
        size: (u32, u32),
    ) {
        let Some(import) = &texture.shared_host else {
            self.reject();
            return;
        };
        let Some((w, h, pitch)) = self.attachment_layout(size, || import.layout(texture)) else {
            self.record(texture, true);
            return;
        };
        if let Some((root, _, _)) = &self.target {
            self.multiple_passes = true;
            if !self.clear && load == 1 && store == 1 && root.same(import) {
                // Already registered as a writer. Reset this encoder's scissor.
                self.damage.begin(w, h, load, store);
                return;
            }
            self.reject();
            self.add(texture, Use::Write);
            return;
        }
        if self.list.iter().any(|a| a.import.same(import)) || store != 1 || (load != 1 && load != 2)
        {
            self.reject();
        }
        self.clear = load == 2;
        self.damage.begin(w, h, load, store);
        self.target = Some((import.clone(), texture.texture.clone(), pitch));
        self.add(texture, Use::Write);
    }
    pub(super) fn reject(&mut self) {
        self.complex = true;
        self.damage.reject();
    }
    pub(super) fn draw(&mut self) {
        self.damage.draw();
    }
    pub(super) fn scissor(&mut self, x: u64, y: u64, w: u64, h: u64) {
        self.damage.scissor(x, y, w, h);
    }

    fn sole_writer(&self) -> bool {
        let Some((root, _, _)) = &self.target else {
            return false;
        };
        !self.complex
            && self.render_may_write != Some(true)
            && self
                .list
                .iter()
                .all(|a| !a.usage.needs_sync(self.render_may_write) || root.same(&a.import))
    }

    fn local_allowed(&self, tex: &TextureHandle) -> bool {
        let Some((root, _, _)) = &self.target else {
            return false;
        };
        let Some(m) = &root.mirror else { return false };
        self.sole_writer()
            && !self.multiple_passes
            && m.compositor
            && self.queue != 0
            && tex.shared_host.as_ref().is_some_and(|s| root.same(s))
            && root.layout(tex).is_some()
            && (m.read)(root.owner.surface_ctx as *mut c_void) != 0
    }

    // Wait on foreign queues outside the submission lock. Re-check because a
    // different producer may have committed while this thread was sleeping.
    pub(super) fn serialize(&self) -> Result<Option<std::sync::MutexGuard<'static, ()>>, String> {
        if self.list.is_empty() {
            return Ok(None);
        }
        loop {
            let guard = handoff::lock();
            let mut wait = None;
            for a in &self.list {
                let m = a.import.mirror.as_ref().unwrap();
                // SUBMIT excludes new writers until commit. A fresh plane
                // or a completed publication cannot require a fence wait.
                // prepare still checks the full history independently.
                if !m.may_be_pending.load(Ordering::Acquire) {
                    continue;
                }
                let h = m.history.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(prev) = &h.latest {
                    if !handoff::may_chain(
                        self.queue,
                        prev.queue,
                        prev.depth,
                        h.host_only || a.import.aliased.load(Ordering::Acquire),
                    ) && matches!(
                        prev.command.status(),
                        CommandBufferStatus::Committed | CommandBufferStatus::Scheduled
                    ) {
                        wait = Some(prev.command.clone());
                        break;
                    }
                }
            }
            let Some(fence) = wait else {
                return Ok(Some(guard));
            };
            drop(guard);
            fence
                .wait_until_completed()
                .map_err(|e| format!("foreign IOSurface predecessor: {e}"))?;
        }
    }

    pub(super) fn prepare(&mut self, command: &CommandBuffer) -> Result<(), String> {
        if self.list.is_empty() {
            return Ok(());
        }
        let single = self.sole_writer();
        if !single && self.target.is_some() {
            self.patch_miss = PatchMiss::Complex;
        }
        if self.local && (!single || self.multiple_passes) {
            return Err("exclusive output changed after admission".into());
        }
        #[cfg(feature = "corner-aa")]
        let mut candidate = Export::Normal;
        #[cfg(feature = "corner-aa")]
        {
            self.export = Export::Normal;
        }
        let mut parents = Vec::new();
        for a in &mut self.list {
            // A rejected preflight can be retried after a different writer.
            a.patch_bytes = 0;
            let mirror = a.import.mirror.as_ref().unwrap();
            let mut h = mirror.history.lock().unwrap_or_else(|e| e.into_inner());
            let aliased = a.import.aliased.load(Ordering::Acquire);
            let output = single
                && self
                    .target
                    .as_ref()
                    .is_some_and(|(s, _, _)| s.same(&a.import));
            if self.local && output && aliased {
                return Err("exclusive output acquired an alias".into());
            }
            let mut pending = false;
            // The history guard already keeps this generation alive. Only
            // a pending dependency needs to outlive the guard.
            if let Some(prev) = &h.latest {
                match prev.command.status() {
                    CommandBufferStatus::Completed if prev.succeeded_after_completed() => {}
                    CommandBufferStatus::Committed | CommandBufferStatus::Scheduled => {
                        if !handoff::may_chain(
                            self.queue,
                            prev.queue,
                            prev.depth,
                            h.host_only || aliased,
                        ) {
                            return Err("IOSurface changed while ordering submissions".into());
                        }
                        pending = true;
                        parents.push(prev.clone());
                    }
                    _ => {
                        let failed = h.latest.take();
                        h.local = false;
                        h.baseline = None;
                        h.lost = Some(mirror.seen.swap(UNKNOWN, Ordering::AcqRel) as u32);
                        drop(failed);
                    }
                }
            }
            if self.native.as_ref().is_some_and(|(s, _)| s.same(&a.import)) {
                // The compositor clears the entire slot. Older pixels are
                // never inputs, even on an imported-surface cache miss.
                a.seed = (mirror.read)(a.import.owner.surface_ctx as *mut c_void);
                continue;
            }
            if pending {
                // The host seed still describes older pixels. Ordered readers
                // and writers must use the producer's GPU bytes, even at seed 0.
                self.chained += 1;
                a.seed = mirror.seen.load(Ordering::Acquire) as u32;
                #[cfg(feature = "corner-aa")]
                if self.comparison.is_some()
                    && self
                        .snapshot
                        .as_ref()
                        .is_some_and(|s| s.linear.same(&a.import))
                {
                    candidate =
                        Export::Normal.with_comparison(&h, true, aliased, self.explicit_blit);
                }
                if output {
                    self.patch_miss = PatchMiss::Pending;
                }
                continue;
            }
            let seed = (mirror.read)(a.import.owner.surface_ctx as *mut c_void);
            a.seed = seed;
            if !handoff::can_recover(h.lost, seed, output && self.clear) {
                return Err("IOSurface producer failed".into());
            }
            if !output || !self.clear {
                h.lost = None;
            }
            if self.local && output && seed == 0 {
                return Err("unknown local IOSurface seed".into());
            }
            if h.local {
                if aliased || seed == 0 || mirror.seen.load(Ordering::Acquire) != u64::from(seed) {
                    return Err("local IOSurface acquired an external writer or alias".into());
                }
            } else {
                if seed == 0 || mirror.seen.load(Ordering::Acquire) != u64::from(seed) {
                    h.baseline = None;
                }
                let refresh = mirror.prepare(&a.import, seed)?;
                // One accepted refresh request per plane and command, even
                // if a later preflight step fails and this command retries.
                a.refreshed |= refresh;
                a.zero_seed = seed == 0;
                if a.import.owner.chroma.is_some() {
                    self.x420_reused += u64::from(!refresh);
                    self.x420_refreshed += u64::from(refresh);
                }
            }
            // A user blit could already have written an intermediate image
            // to the host. Other attachments are independent: this decision
            // only replaces the last export of the exact admitted root.
            #[cfg(feature = "corner-aa")]
            if self
                .snapshot
                .as_ref()
                .is_some_and(|s| s.linear.same(&a.import))
            {
                candidate = Export::select(&h, seed, pending, aliased, self.explicit_blit);
                if self.comparison.is_some() {
                    candidate = candidate.with_comparison(&h, false, aliased, self.explicit_blit);
                }
            }
            if output && !self.local {
                let allowed = handoff::can_patch(h.baseline, seed, h.local, pending, aliased);
                if allowed {
                    a.patch_bytes = self.damage.plan();
                }
                if a.patch_bytes == 0 {
                    self.patch_miss = PatchMiss::output(
                        self.clear,
                        h.local || aliased,
                        allowed,
                        self.damage.bounds_known(),
                    );
                }
            }
        }
        let writes = || {
            self.list
                .iter()
                .filter(|a| a.usage.needs_sync(self.render_may_write))
        };
        let has_writes = writes().next().is_some();
        // Independent readers install no generation. Keep a flight for
        // chained reads so failures still propagate from their producers.
        if !has_writes && parents.is_empty() {
            return Ok(());
        }
        // Retain the flight before fallible blits so invalidate can still
        // revoke this attempt. Only the installed histories need clones.
        let flight = self
            .flight
            .insert(handoff::Flight::new(self.queue, command, parents));
        if !self.local && has_writes {
            let mut blit = command
                .blit_command_encoder()
                .map_err(|e| format!("IOSurface blit: {e}"))?;
            // Encode the final read alongside the export. A snapshot may
            // fuse the unfiltered host update and the complete output in one
            // dispatch. A rotating slot must always contain a complete frame.
            let snapshot = self.snapshot.as_ref();
            // Choose once for both encoders. Only this exact snapshot can
            // read the final linear image in place. Its import stays in the
            // flight and participates in all existing export/ordering checks.
            #[cfg(feature = "corner-aa")]
            let mut linear = self
                .corner
                .as_ref()
                .and_then(|(pass, _)| pass.linear_input(&snapshot?.linear));
            #[cfg(feature = "corner-aa")]
            let snapshot = snapshot.filter(|_| linear.is_none());
            if let Some(Snapshot {
                image, slot: dst, ..
            }) = snapshot
            {
                let place = TexturePlace {
                    slice: 0,
                    level: 0,
                    origin: [0; 3],
                };
                let layout = BufferLayout {
                    offset: 0,
                    bytes_per_row: 7680,
                    bytes_per_image: NATIVE_BYTES,
                };
                blit.copy_from_texture_to_buffer(image, place, [1920, 1080, 1], dst, layout)
                    .map_err(|e| format!("final IOSurface snapshot: {e}"))?;
            }
            for a in writes() {
                #[cfg(feature = "corner-aa")]
                if self
                    .snapshot
                    .as_ref()
                    .is_some_and(|s| s.linear.same(&a.import))
                {
                    self.export = candidate.prepare(a, linear.as_mut(), &mut blit)?;
                    if matches!(self.export, Export::Delta | Export::FusedPrime) {
                        continue;
                    }
                }
                if let Some((_, src)) = self.native.as_ref().filter(|(s, _)| s.same(&a.import)) {
                    let mirror = a.import.mirror.as_ref().unwrap();
                    blit.copy_from_buffer_to_buffer(src, 0, &mirror.host, 0, NATIVE_BYTES)
                        .map_err(|e| format!("native IOSurface export: {e}"))?;
                } else if let Some((_, texture, pitch)) =
                    self.target.as_ref().filter(|_| a.patch_bytes != 0)
                {
                    let m = a.import.mirror.as_ref().unwrap();
                    for r in self.damage.regions() {
                        let (place, size, layout) = r.transfer(*pitch);
                        blit.copy_from_texture_to_buffer(texture, place, size, &m.host, layout)
                            .map_err(|e| format!("IOSurface region export: {e}"))?;
                    }
                } else {
                    blit.synchronize_resource(Resource::Buffer(&a.import.buffer))
                        .map_err(|e| format!("export IOSurface: {e}"))?;
                }
            }
            // Preserve the complete unfiltered host export. Only a confirmed
            // native/snapshot slot is eligible, within this submission's fence.
            #[cfg(feature = "corner-aa")]
            if linear.is_none() {
                if let Some((pass, slot)) = &self.corner {
                    pass.copy(&mut blit, slot)?;
                }
            }
            blit.end_encoding();
            #[cfg(feature = "corner-aa")]
            if let Some((pass, slot)) = &self.corner {
                let fused = linear.is_some();
                pass.encode(command, slot, linear, self.comparison.as_ref())?;
                self.corner_encoded = true;
                self.corner_linear = fused;
            }
        }
        for a in writes() {
            let mirror = a.import.mirror.as_ref().unwrap();
            let mut h = mirror.history.lock().unwrap_or_else(|e| e.into_inner());
            // Install under both SUBMIT and the history lock. Failed or
            // unpublished generations conservatively keep the check enabled.
            mirror.may_be_pending.store(true, Ordering::Release);
            #[cfg(feature = "corner-aa")]
            {
                h.captured = self.export != Export::Normal
                    && self
                        .snapshot
                        .as_ref()
                        .is_some_and(|s| s.linear.same(&a.import));
            }
            h.latest = Some(flight.clone());
            h.lost = None;
            h.local = self.local;
            h.host_only = self.native.as_ref().is_some_and(|(s, _)| s.same(&a.import));
            if h.host_only {
                mirror.seen.store(UNKNOWN, Ordering::Release);
            }
            h.baseline = None;
        }
        Ok(())
    }

    // prepare cloned the command buffer whose status the caller checked.
    pub(super) fn succeeded_after_completed(&self) -> bool {
        self.flight
            .as_ref()
            .is_none_or(|f| f.succeeded_after_completed())
    }

    pub(super) fn invalidate(&self) {
        // A failed preflight must not erase another command's pending
        // generation. Only the writer that installed a flight can revoke it.
        let Some(f) = &self.flight else {
            return;
        };
        f.fail();
        for a in &self.list {
            if let Some(m) = &a.import.mirror {
                let mut h = m.history.lock().unwrap_or_else(|e| e.into_inner());
                if current_writer(&h.latest, f) {
                    *h = handoff::History {
                        lost: Some(a.seed),
                        ..Default::default()
                    };
                    m.seen.store(UNKNOWN, Ordering::Release);
                }
            }
        }
    }
}

pub(super) const NATIVE_BYTES: u64 = 7680 * 1080;

// Only the internal terminal copy into a fresh private display slot may
// share the export encoder. The public blit path remains conservative.
// Decline without side effects so the caller can still use that path.
#[no_mangle]
pub unsafe extern "C" fn rn_m2v_command_plan_snapshot(
    command: *mut CommandHandle,
    buffer: *const BufferHandle,
    texture: *const TextureHandle,
) -> i32 {
    let (Some(c), Some(b), Some(t)) = (command.as_mut(), buffer.as_ref(), texture.as_ref()) else {
        return 1;
    };
    let Some(s) = &t.shared_host else { return 1 };
    if c.render.is_some()
        || c.compute.is_some()
        || c.blit.is_some()
        || c.commands.status() != CommandBufferStatus::NotEnqueued
        || c.surfaces.local
        || c.surfaces.native.is_some()
        || c.surfaces.snapshot.is_some()
        || b.buffer.length() != NATIVE_BYTES
        || b.buffer.contents().is_some()
        || s.start != 0
        || s.chroma
        || s.owner.chroma.is_some()
        || !s.mirror.as_ref().is_some_and(|m| m.compositor)
        || s.layout(t) != Some((1920, 1080, 7680))
        || !c
            .surfaces
            .list
            .iter()
            .any(|a| a.import.same(s) && a.usage == Use::Write)
    {
        return 1;
    }
    if !s
        .unaliased_root()
        .is_some_and(|r| r.desc.pixel_format == PixelFormat::BGRA8Unorm)
    {
        return 1;
    }
    c.leases.hold_optional(&t.lease);
    #[cfg(feature = "corner-aa")]
    {
        c.surfaces.corner = b
            .corner
            .as_ref()
            .map(|pass| (pass.clone(), b.buffer.clone()));
    }
    // Planning precedes the submit lock. Allocate at most once per root,
    // outside the critical section shared with unrelated commands.
    #[cfg(feature = "corner-aa")]
    if let Some(pass) = b.corner.as_ref().filter(|p| p.supports_delta()) {
        let mirror = s.mirror.as_ref().unwrap();
        mirror
            .reference
            .get_or_init(|| Reference::new(&pass.device));
    }
    c.surfaces.snapshot = Some(Snapshot {
        image: t.texture.clone(),
        slot: b.buffer.clone(),
        #[cfg(feature = "corner-aa")]
        linear: s.clone(),
    });
    0
}

// The pool owns both allocations until publication. The previous slot
// has a kernel read lease for the lifetime of the command. Never compare
// a mirror with its own old contents, even when both seeds match.
#[no_mangle]
pub unsafe extern "C" fn rn_m2v_command_compare_snapshot(
    command: *mut CommandHandle,
    previous: *const BufferHandle,
    counts: *const BufferHandle,
) -> i32 {
    #[cfg(feature = "corner-aa")]
    {
        let (Some(c), Some(front), Some(bins)) =
            (command.as_mut(), previous.as_ref(), counts.as_ref())
        else {
            return 1;
        };
        let Some((pass, slot)) = c.surfaces.corner.as_ref() else {
            return 1;
        };
        if c.commands.status() != CommandBufferStatus::NotEnqueued
            || c.surfaces.snapshot.is_none()
            || c.surfaces.comparison.is_some()
            || !pass.supports_comparison()
            || front.corner.is_none()
            || front.buffer.length() != NATIVE_BYTES
            || front.buffer.contents().is_some()
            || front.buffer.gpu_address() == slot.gpu_address()
            || bins.buffer.length() != 120 * 135 * 4
            || bins.buffer.contents().is_none()
        {
            return 1;
        }
        c.surfaces.comparison = Some((front.buffer.clone(), bins.buffer.clone()));
        0
    }
    #[cfg(not(feature = "corner-aa"))]
    {
        let _ = (command, previous, counts);
        1
    }
}

// Called after the final encoder. Export straight from the linear render
// buffer into the imported host pages in this submission. A refusal leaves
// the encoder free to materialize into its original texture instead.
#[no_mangle]
pub unsafe extern "C" fn rn_m2v_command_export_target(
    command: *mut CommandHandle,
    buffer: *const BufferHandle,
    texture: *const TextureHandle,
) -> i32 {
    let (Some(c), Some(b), Some(t)) = (command.as_mut(), buffer.as_ref(), texture.as_ref()) else {
        return 1;
    };
    let Some(s) = &t.shared_host else { return 1 };
    if c.render.is_some()
        || c.compute.is_some()
        || c.blit.is_some()
        || c.commands.status() != CommandBufferStatus::NotEnqueued
        || c.surfaces.local
        || c.surfaces.native.is_some()
        || b.buffer.length() != NATIVE_BYTES
        || b.buffer.contents().is_some()
        || c.surfaces.snapshot.is_some()
        || s.chroma
        || s.owner.chroma.is_some()
        || s.start != 0
        || s.aliased.load(Ordering::Acquire)
        || !s
            .mirror
            .as_ref()
            .is_some_and(|m| m.compositor && m.host.length() >= NATIVE_BYTES)
        || c.surfaces
            .list
            .iter()
            .any(|a| a.import.same(s) || a.usage.needs_sync(c.surfaces.render_may_write))
    {
        return 1;
    }
    {
        let Some(r) = s.unaliased_root() else {
            return 1;
        };
        if (r.desc.width, r.desc.height, r.pitch, r.offset) != (1920, 1080, 7680, 0)
            || r.desc.pixel_format != PixelFormat::BGRA8Unorm
        {
            return 1;
        }
    }
    c.surfaces.add(t, Use::Write);
    #[cfg(feature = "corner-aa")]
    {
        c.surfaces.corner = b
            .corner
            .as_ref()
            .map(|pass| (pass.clone(), b.buffer.clone()));
    }
    c.surfaces.native = Some((s.clone(), b.buffer.clone()));
    0
}

// The caller has an explicit same-queue, GPU-only contract for this output.
// A refusal leaves the old publication and host synchronization path intact.
#[no_mangle]
pub unsafe extern "C" fn rn_m2v_command_keep_local(
    command: *mut CommandHandle,
    texture: *const TextureHandle,
) -> i32 {
    let (Some(c), Some(t)) = (command.as_mut(), texture.as_ref()) else {
        return 1;
    };
    if c.render.is_some()
        || c.compute.is_some()
        || c.blit.is_some()
        || c.surfaces.snapshot.is_some()
        || !c.surfaces.local_allowed(t)
        || c.commands.status() != CommandBufferStatus::NotEnqueued
    {
        return 1;
    }
    c.surfaces.local = true;
    0
}

// Advance only the version we have actually synchronized. An intervening CPU
// writer must force a fresh upload on the next use.
fn published(seen: &AtomicU64, before: u32, after: u32) {
    if before.wrapping_add(1) != after {
        return;
    }
    let _ = seen.compare_exchange(
        u64::from(before),
        u64::from(after),
        Ordering::AcqRel,
        Ordering::Acquire,
    );
}

// Check completion before taking any history lock.
fn published_writer<T>(
    local: bool,
    flight: Option<&Arc<T>>,
    succeeded: impl FnOnce(&T) -> bool,
) -> Option<&Arc<T>> {
    let flight = flight?;
    (!local && succeeded(flight)).then_some(flight)
}

// The command and history each own a strong reference. Even a retry with
// the same underlying command buffer must install a distinct flight.
fn current_writer<T>(latest: &Option<Arc<T>>, writer: &Arc<T>) -> bool {
    latest.as_ref().is_some_and(|f| Arc::ptr_eq(f, writer))
}

// A superseded writer can still advance the seed needed by its successor.
// Return whether this writer owns the baseline and pending flag.
fn record_publication<T>(
    seen: &AtomicU64,
    before: u32,
    after: u32,
    latest: &Option<Arc<T>>,
    writer: &Arc<T>,
) -> bool {
    published(seen, before, after);
    current_writer(latest, writer)
}

#[no_mangle]
pub unsafe extern "C" fn rn_m2v_command_surface_published(
    command: *const CommandHandle,
    id: u32,
    before: u32,
    after: u32,
) {
    let Some(command) = command.as_ref() else {
        return;
    };
    let Some(writer) = published_writer(
        command.surfaces.local,
        command.surfaces.flight.as_ref(),
        handoff::Flight::succeeded,
    ) else {
        return;
    };
    for a in &command.surfaces.list {
        if let Some(mirror) = &a.import.mirror {
            if a.usage.needs_sync(command.surfaces.render_may_write) && mirror.id == id {
                let mut h = mirror.history.lock().unwrap_or_else(|e| e.into_inner());
                if record_publication(&mirror.seen, before, after, &h.latest, writer) {
                    let seen = mirror.seen.load(Ordering::Acquire);
                    h.baseline = handoff::confirmed(before, after, seen).then_some(after);
                    h.local = false;
                    mirror.may_be_pending.store(false, Ordering::Release);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[cfg(feature = "corner-aa")]
    fn pending_refresh_writes_every_word_and_never_certifies_a_delta() {
        for mask in 0..32 {
            let h = handoff::History {
                captured: true,
                local: mask & 1 != 0,
                host_only: mask & 2 != 0,
                lost: (mask & 4 != 0).then_some(1),
                ..Default::default()
            };
            let pending = Export::Normal.with_comparison(&h, true, mask & 8 != 0, mask & 16 != 0);
            assert_eq!(
                pending,
                if mask == 0 {
                    Export::FusedPrime
                } else {
                    Export::Normal
                }
            );
            assert_eq!(
                Export::Normal.with_comparison(&h, false, false, false),
                Export::Normal
            );
            assert_eq!(Export::select(&h, 4, false, false, false), Export::Normal);
        }
    }

    #[test]
    #[cfg(feature = "corner-aa")]
    fn conditional_export_needs_a_published_raw_generation() {
        let mut h = handoff::History::default();
        let select = |h: &handoff::History, seed| Export::select(h, seed, false, false, false);
        assert_eq!(select(&h, 4), Export::Normal);
        h.baseline = Some(4);
        assert_eq!(select(&h, 4), Export::Prime);
        h.captured = true;
        assert_eq!(select(&h, 4), Export::Delta);
        for seed in [0, 3, 5, u32::MAX] {
            assert_eq!(select(&h, seed), Export::Normal);
        }
        for mask in 1..32 {
            h.local = mask & 1 != 0;
            h.host_only = mask & 2 != 0;
            assert_eq!(
                Export::select(&h, 4, mask & 4 != 0, mask & 8 != 0, mask & 16 != 0),
                Export::Normal
            );
        }
        h = handoff::History {
            captured: true,
            ..Default::default()
        };
        assert_eq!(select(&h, 4), Export::Normal);
        h.baseline = Some(0);
        assert_eq!(select(&h, 0), Export::Normal);
    }

    #[test]
    fn late_publication_cannot_confirm_a_distinct_writer_with_identical_state() {
        let first = Arc::new(7u64);
        let second = Arc::new(7u64);
        let late = published_writer(false, Some(&first), |_| true).unwrap();
        assert!(!current_writer(&None, late));
        let latest = Some(second.clone());
        assert!(!current_writer(&latest, late));
        let current = published_writer(false, Some(&second), |_| true).unwrap();
        assert!(current_writer(&latest, current));
        assert_eq!(Arc::strong_count(&second), 2);
    }

    #[test]
    fn superseded_publication_advances_the_seed_for_the_chained_writer() {
        let seen = AtomicU64::new(7);
        let old = Arc::new(());
        let writer = Arc::new(());
        let latest = Some(writer.clone());
        assert!(!record_publication(&seen, 7, 8, &latest, &old));
        assert_eq!(seen.load(Ordering::Acquire), 8);
        assert!(record_publication(&seen, 8, 9, &latest, &writer));
        assert!(handoff::confirmed(8, 9, seen.load(Ordering::Acquire)));

        // An intervening external write prevents baseline confirmation
        // even though the current command itself completed.
        seen.store(UNKNOWN, Ordering::Release);
        assert!(!record_publication(&seen, 7, 8, &latest, &old));
        assert!(record_publication(&seen, 8, 9, &latest, &writer));
        assert!(!handoff::confirmed(8, 9, seen.load(Ordering::Acquire)));
    }

    #[test]
    fn failed_local_or_missing_flights_cannot_publish() {
        let flight = Arc::new(false);
        assert!(published_writer(false, Some(&flight), |ok| *ok).is_none());
        assert!(published_writer(true, Some(&flight), |_| panic!()).is_none());
        assert!(published_writer::<bool>(false, None, |_| panic!()).is_none());
    }

    #[test]
    fn only_implicit_or_exact_target_dimensions_pass_one_layout_check() {
        let mut s = Surfaces::default();
        let root = Some((1920, 1080, 7680));
        for w in [0, 1919, 1920, 1921] {
            for h in [0, 1079, 1080, 1081] {
                let size = (w, h);
                let expected = matches!(size, (0, 0) | (1920, 1080));
                let mut calls = 0;
                let found = s.attachment_layout(size, || {
                    calls += 1;
                    root
                });
                assert_eq!(calls, 1);
                assert_eq!(found, if expected { root } else { None });
                assert_eq!(s.attachment_layout(size, || None), None);
            }
        }
    }

    #[test]
    fn rejected_pass_skips_root_lookup_without_reopening_local_or_patch_paths() {
        let mut s = Surfaces::default();
        let layout = Some((1920, 1080, 7680));
        assert_eq!(s.attachment_layout((0, 0), || layout), layout);
        assert_eq!(s.patch_miss, PatchMiss::NoCandidate);
        s.reject();
        for size in [(0, 0), (1920, 1080), (1280, 720), (0, 1080)].repeat(4) {
            assert!(s
                .attachment_layout(size, || panic!("late root lookup"))
                .is_none());
            s.damage.begin(1920, 1080, 1, 1);
            s.scissor(10, 10, 32, 32);
            s.draw();
            assert!(!s.sole_writer());
            assert_eq!(s.damage.plan(), 0);
            assert_eq!(s.patch_miss, PatchMiss::Complex);
        }
    }

    #[test]
    fn full_export_reports_the_gate_that_refused_the_patch() {
        use PatchMiss::*;
        assert_eq!(PatchMiss::output(true, false, false, false), Clear);
        assert_eq!(PatchMiss::output(false, true, false, true), AliasOrLocal);
        for seed in [0, 8] {
            let allowed = handoff::can_patch(Some(7), seed, false, false, false);
            assert_eq!(PatchMiss::output(false, false, allowed, true), Baseline);
        }
        let mut d = damage::Damage::default();
        d.begin(128, 128, 1, 1);
        assert_eq!(
            PatchMiss::output(false, false, true, d.bounds_known()),
            UnknownBounds
        );
        for (x, y) in [(0, 0), (96, 0), (0, 96), (96, 96), (48, 48)] {
            d.scissor(x, y, 32, 32);
            d.draw();
        }
        assert_eq!(d.plan(), 0);
        assert_eq!(
            PatchMiss::output(false, false, true, d.bounds_known()),
            OverBudget
        );
        d.reject();
        assert!(!d.bounds_known());
    }

    // Model only the uncontended layout lock and lease check avoided after
    // rejection. There is no device, command submission or pixel copy here.
    #[test]
    #[ignore = "isolated CPU timing"]
    fn measure_rejected_layout_lookup() {
        use std::{hint::black_box, time::Instant};
        let lease = Arc::new(());
        let root = Mutex::new((lease.clone(), (1920, 1080, 7680)));
        let lookup = || {
            let r = root.lock().unwrap();
            Arc::ptr_eq(&r.0, &lease).then_some(r.1)
        };
        let mut s = Surfaces::default();
        s.reject();
        let mut samples = [[0; 9]; 2];
        for i in 0..9 {
            for k in [i % 2, 1 - i % 2] {
                let start = Instant::now();
                for _ in 0..500_000 {
                    black_box(if k == 0 {
                        lookup()
                    } else {
                        black_box(&mut s).attachment_layout((0, 0), lookup)
                    });
                }
                samples[k][i] = start.elapsed().as_nanos();
            }
        }
        for (label, mut times) in ["lookup", "rejected"].into_iter().zip(samples) {
            times.sort_unstable();
            eprintln!("{label} {:.2} ns/attachment", times[4] as f64 / 500_000.);
        }
    }

    #[test]
    fn two_planes_refresh_independently_and_retry_unknown_or_failed_versions() {
        let y = AtomicU64::new(UNKNOWN);
        let uv = AtomicU64::new(UNKNOWN);
        for plane in [&uv, &y] {
            assert!(refresh_seed(plane, 5, || Ok(())).unwrap());
            assert!(!refresh_seed(plane, 5, || panic!("duplicate upload")).unwrap());
        }
        assert!(refresh_seed(&y, 6, || Ok(())).unwrap());
        assert!(refresh_seed(&uv, 6, || Err("failed".into())).is_err());
        assert_eq!(uv.load(Ordering::Relaxed), 5);
        assert!(refresh_seed(&uv, 6, || Ok(())).unwrap());
        for _ in 0..2 {
            assert!(refresh_seed(&uv, 0, || Ok(())).unwrap());
        }
        assert!(refresh_seed(&uv, 6, || Ok(())).unwrap());
        assert!(!refresh_seed(&y, 6, || panic!("unrelated upload")).unwrap());
    }

    #[test]
    fn publication_never_claims_an_external_edit_or_failed_upload() {
        let seen = AtomicU64::new(12);
        published(&seen, 12, 13);
        assert_eq!(seen.load(Ordering::Relaxed), 13);
        published(&seen, 13, 15);
        published(&seen, 14, 15);
        assert_eq!(seen.load(Ordering::Relaxed), 13);
        seen.store(UNKNOWN, Ordering::Relaxed);
        published(&seen, u32::MAX, 0);
        assert_eq!(seen.load(Ordering::Relaxed), UNKNOWN);
        seen.store(u64::from(u32::MAX), Ordering::Relaxed);
        published(&seen, u32::MAX, 0);
        assert_eq!(seen.load(Ordering::Relaxed), 0);
    }

    #[test]
    fn unresolved_and_mixed_render_states_always_sync() {
        let mut surfaces = Surfaces::default();
        let bound = Use::RenderBinding;
        assert!(bound.needs_sync(surfaces.render_may_write));
        surfaces.render_pipeline(false);
        assert!(!bound.needs_sync(surfaces.render_may_write));
        surfaces.render_pipeline(true);
        surfaces.render_pipeline(false);
        assert!(bound.needs_sync(surfaces.render_may_write));
        assert!(!Use::Read.needs_sync(surfaces.render_may_write));
    }

    #[test]
    fn aliasing_render_and_blit_stores_dominate_all_read_bindings() {
        for proof in [None, Some(false), Some(true)] {
            for read in [Use::Read, Use::RenderBinding] {
                assert!(read.max(Use::Write).needs_sync(proof));
                assert!(Use::Write.max(read).needs_sync(proof));
                assert!(read.max(Use::Write).max(read).needs_sync(proof));
                assert!(Use::Write.max(read).max(Use::Write).needs_sync(proof));
            }
        }
    }

    #[test]
    fn mirror_budget_is_released() {
        let normal = Reservation::take(DEFAULT_LIMIT, DEFAULT_LIMIT).unwrap();
        assert!(Reservation::take(1, DEFAULT_LIMIT).is_none());
        let extra = Reservation::take(COMPOSITOR_LIMIT - DEFAULT_LIMIT, COMPOSITOR_LIMIT).unwrap();
        assert!(Reservation::take(1, COMPOSITOR_LIMIT).is_none());
        assert!(Reservation::take(u64::MAX, COMPOSITOR_LIMIT).is_none());
        drop((normal, extra));
        assert_eq!(occupancy().0, 0);
        assert!(Reservation::take(COMPOSITOR_LIMIT, COMPOSITOR_LIMIT).is_some());
    }
}
