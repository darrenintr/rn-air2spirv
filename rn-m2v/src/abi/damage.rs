//! Conservative output bounds across LOAD + STORE passes of one packed root.
//! A new encoder resets the scissor, never the damage accumulated so far.
use super::*;

// Bound both the per-command storage and the number of copies in the export.
const MAX_REGIONS: usize = 4;

#[derive(Default, Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Rect {
    pub x: u32,
    pub y: u32,
    pub right: u32,
    pub bottom: u32,
}

impl Rect {
    fn clip(x: u64, y: u64, w: u64, h: u64, width: u32, height: u32) -> Option<Self> {
        let right = x.checked_add(w)?.min(u64::from(width));
        let bottom = y.checked_add(h)?.min(u64::from(height));
        if right <= x || bottom <= y {
            return None;
        }
        Some(Self {
            x: x as u32,
            y: y as u32,
            right: right as u32,
            bottom: bottom as u32,
        })
    }
    pub fn width(self) -> u32 {
        self.right - self.x
    }
    pub fn height(self) -> u32 {
        self.bottom - self.y
    }
    // The caller verified the full pitch times height fits the import.
    // Offset the buffer and the source image by the same clipped origin.
    pub fn transfer(self, pitch: u64) -> (TexturePlace, [u32; 3], BufferLayout) {
        let place = TexturePlace {
            slice: 0,
            level: 0,
            origin: [self.x, self.y, 0],
        };
        let layout = BufferLayout {
            offset: u64::from(self.y) * pitch + u64::from(self.x) * 4,
            bytes_per_row: pitch,
            bytes_per_image: pitch * u64::from(self.height()),
        };
        (place, [self.width(), self.height(), 1], layout)
    }
    fn area(self) -> u64 {
        u64::from(self.width()) * u64::from(self.height())
    }
    fn union(self, b: Self) -> Self {
        Self {
            x: self.x.min(b.x),
            y: self.y.min(b.y),
            right: self.right.max(b.right),
            bottom: self.bottom.max(b.bottom),
        }
    }

    fn touches(self, b: Self) -> bool {
        self.x <= b.right && b.x <= self.right && self.y <= b.bottom && b.y <= self.bottom
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Stop {
    Unknown,
    OverBudget,
}

#[derive(Default)]
pub(super) struct Damage {
    size: Option<(u32, u32)>,
    scissor: Option<Rect>,
    recorded: bool,
    regions: [Rect; MAX_REGIONS],
    count: usize,
    stopped: Option<Stop>,
}

impl Damage {
    pub fn begin(&mut self, width: u32, height: u32, load: u32, store: u32) {
        if self.size.is_some_and(|size| size != (width, height))
            || load != 1
            || store != 1
            || width == 0
            || height == 0
        {
            self.reject();
        }
        self.size = Some((width, height));
        self.scissor = None;
        self.recorded = false;
    }
    pub fn reject(&mut self) {
        self.stopped = Some(Stop::Unknown);
    }
    pub fn scissor(&mut self, x: u64, y: u64, w: u64, h: u64) {
        if self.stopped.is_some() {
            return;
        }
        if let Some((width, height)) = self.size {
            self.scissor = Rect::clip(x, y, w, h, width, height);
            self.recorded = false;
            if self.scissor.is_none() {
                self.reject();
            }
        }
    }
    pub fn draw(&mut self) {
        // Further draws under this scissor cannot grow the dirty area.
        if self.stopped.is_some() || self.recorded {
            return;
        }
        let Some(mut rect) = self.scissor else {
            self.reject();
            return;
        };
        self.recorded = true;
        loop {
            // A larger box can bridge two prior regions. Rescan after
            // every merge, including the one made to free a slot.
            let Some(i) = self.regions().iter().position(|old| old.touches(rect)) else {
                if self.count < MAX_REGIONS {
                    break;
                }
                let Some(merged) = self.coalesce(rect) else {
                    self.stopped = Some(Stop::OverBudget);
                    return;
                };
                rect = merged;
                continue;
            };
            let old = self.regions[i];
            rect = old.union(rect);
            if rect == old {
                return;
            }
            self.count -= 1;
            self.regions[i] = self.regions[self.count];
        }
        self.regions[self.count] = rect;
        self.count += 1;
    }

    pub fn regions(&self) -> &[Rect] {
        &self.regions[..self.count]
    }

    // A fifth disjoint draw used to collapse everything into one box.
    // Preserve that single copy if it fits. Otherwise merge the pair
    // adding the fewest pixels, including pairs among the older draws.
    fn coalesce(&mut self, mut incoming: Rect) -> Option<Rect> {
        let limit = self.pixel_budget();
        let bounds = self.regions.iter().copied().fold(incoming, Rect::union);
        if bounds.area() <= limit {
            self.count = 0;
            return Some(bounds);
        }
        // The five boxes are disjoint, and later draws can only expand
        // their coverage. Stop tracking once even this lower bound is dense.
        if self.covered_pixels() + incoming.area() > limit {
            return None;
        }
        let mut best = (u64::MAX, 0, 0);
        for (i, &a) in self.regions.iter().enumerate() {
            for j in i + 1..=MAX_REGIONS {
                let b = self.regions.get(j).copied().unwrap_or(incoming);
                // Only disjoint boxes reach here. Their areas fit in the union.
                let extra = a.union(b).area() - a.area() - b.area();
                if extra < best.0 {
                    best = (extra, i, j);
                }
            }
        }
        let (_, i, j) = best;
        if j < MAX_REGIONS {
            std::mem::swap(&mut self.regions[j], &mut incoming);
        }
        let merged = self.regions[i].union(incoming);
        self.count -= 1;
        self.regions[i] = self.regions[self.count];
        Some(merged)
    }

    fn pixel_budget(&self) -> u64 {
        self.size
            .map_or(0, |(w, h)| u64::from(w) * u64::from(h) / 4)
    }

    fn covered_pixels(&self) -> u64 {
        self.regions().iter().map(|r| r.area()).sum()
    }

    pub(super) fn bounds_known(&self) -> bool {
        self.stopped != Some(Stop::Unknown) && self.count != 0
    }

    // Finalize once at submit. Keep one copy when the original bounding
    // box fits. Otherwise charge every region against the same 25% limit.
    pub fn plan(&mut self) -> u64 {
        if self.stopped.is_some() || self.count == 0 {
            return 0;
        }
        let limit = self.pixel_budget();
        let bounds = self.regions()[1..]
            .iter()
            .copied()
            .fold(self.regions[0], Rect::union);
        if bounds.area() <= limit {
            self.regions[0] = bounds;
            self.count = 1;
            return bounds.area() * 4;
        }
        let pixels = self.covered_pixels();
        if pixels <= limit {
            pixels * 4
        } else {
            0
        }
    }
}

pub(super) fn layout(desc: &TextureDescriptor, offset: u64, pitch: u64, len: u64) -> bool {
    if !matches!(
        desc.pixel_format,
        PixelFormat::BGRA8Unorm | PixelFormat::RGBA8Unorm
    ) || desc.texture_type != TextureType::Type2D
        || desc.array_length != 1
        || desc.depth != 1
        || desc.sample_count != 1
        || desc.mipmap_level_count != 1
        || !desc.usage.contains(TextureUsage::RENDER_TARGET)
        || desc
            .usage
            .intersects(TextureUsage::SHADER_WRITE | TextureUsage::BLOCK_WRITES_ONLY)
    {
        return false;
    }
    valid_layout(desc.width, desc.height, offset, pitch, len)
}

fn valid_layout(w: u32, h: u32, offset: u64, pitch: u64, len: u64) -> bool {
    w > 0
        && h > 0
        && offset == 0
        && pitch % 4 == 0
        && pitch >= u64::from(w) * 4
        && pitch
            .checked_mul(u64::from(h))
            .is_some_and(|end| end <= len)
}

#[cfg(test)]
mod tests {
    use super::*;

    // CPU only. Compare the same ignored test across revisions with an
    // optimized test profile. Export bytes are requested bytes, not traffic.
    #[test]
    #[ignore = "isolated CPU timing"]
    fn measure_damage() {
        use std::{hint::black_box, time::Instant};

        let corners = [(0, 0), (1888, 0), (0, 1048), (1888, 1048), (48, 0)];
        for (name, points, draws) in [
            ("one", &corners[..1], 1),
            ("four", &corners[..4], 1),
            ("five", &corners[..5], 1),
            ("repeated", &corners[..4], 64),
        ] {
            let frame = || {
                let mut damage = Damage::default();
                damage.begin(1920, 1080, 1, 1);
                for &(x, y) in black_box(points) {
                    damage.scissor(x, y, 32, 32);
                    for _ in 0..black_box(draws) {
                        damage.draw();
                    }
                }
                let bytes = damage.plan();
                black_box(damage.regions());
                if bytes == 0 {
                    1920 * 1080 * 4
                } else {
                    bytes
                }
            };
            let mut ns = [0; 9];
            let count = if draws == 1 { 100_000 } else { 10_000 };
            for sample in &mut ns {
                let start = Instant::now();
                for _ in 0..count {
                    black_box(frame());
                }
                *sample = start.elapsed().as_nanos();
            }
            ns.sort_unstable();
            let median = ns[ns.len() / 2] as f64 / count as f64;
            eprintln!("{name}: {median:.1} ns/frame, {} bytes requested", frame());
        }
    }

    #[test]
    fn only_small_proven_draw_union_can_patch() {
        let mut p = Damage::default();
        p.begin(1920, 1080, 1, 1);
        assert_eq!(p.plan(), 0);
        p.scissor(7, 5, 576, 360);
        p.draw();
        assert_eq!(p.plan(), 829440);
        p.scissor(3, 12, 35, 17);
        p.draw();
        assert_eq!(
            p.regions(),
            &[Rect {
                x: 3,
                y: 5,
                right: 583,
                bottom: 365
            }]
        );
        p.scissor(1919, 1079, 16, 4);
        p.draw();
        assert_eq!(p.plan(), 580 * 360 * 4 + 4);
        assert_eq!(p.regions().len(), 2);
        assert!(valid_layout(1920, 1080, 0, 7744, 7744 * 1080));
        assert!(!valid_layout(1920, 1080, 0, 7744, 7744 * 1080 - 1));
        assert!(!valid_layout(1920, 1080, 0, u64::MAX - 3, u64::MAX));
    }

    #[test]
    fn compact_draws_share_one_copy_and_bridging_draws_merge() {
        let mut p = Damage::default();
        p.begin(1920, 1080, 1, 1);
        for x in [0, 80, 240, 80] {
            p.scissor(x, 1, 64, 64);
            p.draw();
        }
        assert_eq!(p.regions().len(), 3);
        p.scissor(64, 1, 16, 64);
        p.draw();
        assert_eq!(p.regions().len(), 2);
        assert_eq!(p.plan(), 304 * 64 * 4);
        assert_eq!(p.regions().len(), 1);
    }

    #[test]
    fn region_limit_never_drops_draws_or_exceeds_the_area_budget() {
        let mut p = Damage::default();
        p.begin(128, 128, 1, 1);
        for (x, y) in [(0, 0), (96, 0), (0, 96), (96, 96)] {
            p.scissor(x, y, 32, 32);
            p.draw();
        }
        assert_eq!(p.plan(), 128 * 128);
        p.scissor(48, 48, 1, 1);
        p.draw();
        assert_eq!(p.plan(), 0);
        let mut p = Damage::default();
        p.begin(128, 128, 1, 1);
        for x in [0, 8, 16, 24, 32] {
            p.scissor(x, 0, 4, 4);
            p.draw();
        }
        assert_eq!(p.plan(), 36 * 4 * 4);
        assert_eq!(p.regions().len(), 1);

        let mut p = Damage::default();
        p.begin(128, 128, 1, 1);
        for x in [0, 95] {
            p.scissor(x, 0, 33, 64);
            p.draw();
        }
        assert_eq!(p.plan(), 0);
    }

    #[test]
    fn fifth_draw_can_merge_two_earlier_draws_or_the_incoming_one() {
        let mut points = [(0, 0), (1888, 0), (0, 1048), (1888, 1048), (48, 0)];
        for _ in 0..points.len() {
            let mut p = Damage::default();
            p.begin(1920, 1080, 1, 1);
            for (x, y) in points {
                p.scissor(x, y, 32, 32);
                p.draw();
                p.draw();
            }
            let bytes = (80 + 3 * 32) * 32 * 4;
            assert_eq!(p.plan(), bytes);
            assert_eq!(p.regions().len(), MAX_REGIONS);
            assert_eq!(p.plan(), bytes); // Preflight retry.
            points.rotate_left(1);
        }
    }

    #[test]
    fn a_pair_merged_on_overflow_can_bridge_another_region() {
        let mut p = Damage::default();
        p.begin(128, 128, 1, 1);
        for (x, y, w, h) in [
            (0, 0, 1, 1),
            (4, 0, 1, 1),
            (2, 0, 1, 10),
            (126, 126, 2, 2),
            (127, 80, 1, 1),
        ] {
            p.scissor(x, y, w, h);
            p.draw();
        }
        assert_eq!(p.plan(), (5 * 10 + 4 + 1) * 4);
        assert_eq!(p.regions().len(), 3);
        p.reject();
        assert_eq!(p.plan(), 0);
    }

    #[test]
    fn large_pixel_counts_are_checked_before_converting_to_bytes() {
        let mut p = Damage::default();
        p.begin(u32::MAX, u32::MAX, 1, 1);
        let side = u64::from(u32::MAX);
        for (x, y) in [
            (0, 0),
            (side - 4, 0),
            (0, side - 4),
            (side - 4, side - 4),
            (8, 0),
        ] {
            p.scissor(x, y, 4, 4);
            p.draw();
        }
        assert_eq!(p.plan(), (12 + 3 * 4) * 4 * 4);
        p.scissor(0, 0, side, side);
        p.draw();
        assert_eq!(p.plan(), 0);
    }

    #[test]
    fn scattered_patches_match_full_copy_across_passes_and_clipped_edges() {
        const W: usize = 83;
        const H: usize = 63;
        const PITCH: usize = 88 * 4;
        const SEED: u32 = 0x6555_7131;
        const FRAMES: usize = 24_000;
        let mut state = SEED;
        let mut next = |n: usize| {
            state = state.wrapping_mul(1664525).wrapping_add(1013904223);
            (state >> 8) as usize % n
        };
        // Only the destination has padding and guard rows. No source byte is 0xff.
        let mut initial = [0xff; PITCH * (H + 2)];
        for row in initial[PITCH..].chunks_exact_mut(PITCH).take(H) {
            row[..W * 4].fill(0);
        }
        let (mut total, mut checked, mut patched) = (0, 0, 0);
        let mut draws = Vec::new();
        for frame in 0..FRAMES {
            let mut p = Damage::default();
            let mut full = [[0u8; W * 4]; H];
            draws.clear();
            for draw in 0..5 + next(12) {
                if draw % 5 == 0 {
                    p.begin(W as u32, H as u32, 1, 1);
                }
                let (x, y, w, h) = (next(W), next(H), 1 + next(8), 1 + next(8));
                draws.push((x, y, w, h));
                p.scissor(x as u64, y as u64, w as u64, h as u64);
                p.draw();
                p.draw();
                for row in &mut full[y..(y + h).min(H)] {
                    row[x * 4..(x + w).min(W) * 4].fill(draw as u8 + 1);
                }
            }
            total += draws.len();
            let case = || format!("seed {SEED:#x} frame {frame} draws {draws:?}");
            let bytes = p.plan();
            assert!(p.bounds_known(), "{}", case());
            if bytes == 0 {
                continue; // Over budget. Never count full synchronization as a patch.
            }
            assert!(bytes <= (W * H) as u64, "{}", case());
            assert!(p.regions().len() <= MAX_REGIONS, "{}", case());
            let mut host = initial;
            let mut copied = 0;
            for (i, &r) in p.regions().iter().enumerate() {
                assert!(r.x < r.right && r.y < r.bottom, "{}", case());
                assert!(r.right <= W as u32 && r.bottom <= H as u32, "{}", case());
                let prior = &p.regions()[..i];
                assert!(prior.iter().all(|old| !old.touches(r)), "{}", case());
                let (from, size, layout) = r.transfer(PITCH as u64);
                let width = size[0] as usize * 4;
                for row in 0..size[1] as usize {
                    let src = &full[from.origin[1] as usize + row][from.origin[0] as usize * 4..];
                    let dst = PITCH + layout.offset as usize + row * layout.bytes_per_row as usize;
                    host[dst..dst + width].copy_from_slice(&src[..width]);
                    copied += width;
                }
            }
            let mut expected = initial;
            for (row, pixels) in expected[PITCH..].chunks_exact_mut(PITCH).zip(&full) {
                row[..W * 4].copy_from_slice(pixels);
            }
            assert_eq!(copied as u64, bytes, "{}", case());
            if host != expected {
                for i in 0..host.len() {
                    assert_eq!(host[i], expected[i], "{} byte {i}", case());
                }
            }
            patched += 1;
            checked += draws.len();
        }
        eprintln!("seed {SEED:#x}: {checked}/{total} scissors in {patched}/{FRAMES} patches");
        assert!(checked >= 100_000 && patched < FRAMES);
    }

    #[test]
    fn clipped_draw_at_the_rounded_pixel_budget() {
        // The clipped 11 x 3 draw uses exactly floor(15 * 9 / 4) pixels.
        for (extra_pixel, bytes) in [(false, 33 * 4), (true, 0)] {
            let mut p = Damage::default();
            p.begin(15, 9, 1, 1);
            p.scissor(4, 6, u64::MAX - 4, u64::MAX - 6);
            p.draw();
            if extra_pixel {
                p.begin(15, 9, 1, 1);
                p.scissor(0, 0, 1, 1);
                p.draw();
            }
            assert_eq!(p.plan(), bytes);
            assert!(p.bounds_known());
        }
    }

    #[test]
    fn new_pass_keeps_damage_but_not_the_previous_scissor() {
        for explicit in [true, false] {
            let mut p = Damage::default();
            p.begin(1920, 1080, 1, 1);
            p.scissor(0, 0, 64, 64);
            p.draw();
            p.begin(1920, 1080, 1, 1);
            if explicit {
                p.scissor(1856, 1016, 64, 64);
            }
            p.draw();
            assert_eq!(p.plan(), if explicit { 2 * 64 * 64 * 4 } else { 0 });
        }
    }
    #[test]
    fn padded_export_preserves_every_untouched_pixel_and_row_guard() {
        const PITCH: usize = 7744;
        let mut p = Damage::default();
        p.begin(1920, 1080, 1, 1);
        p.scissor(1344, 720, 576, 360);
        p.draw();
        p.scissor(0, 0, 64, 64);
        p.draw();
        assert_eq!(p.plan(), (576 * 360 + 64 * 64) * 4);
        let (from, size, layout) = p.regions()[0].transfer(PITCH as u64);
        assert_eq!(from.origin, [1344, 720, 0]);
        assert_eq!(size, [576, 360, 1]);
        assert_eq!(layout.bytes_per_image, 7744 * 360);
        let mut host = vec![0x31u8; 1080 * PITCH];
        for r in p.regions() {
            let (_, size, layout) = r.transfer(PITCH as u64);
            for y in 0..size[1] as usize {
                let row = layout.offset as usize + y * layout.bytes_per_row as usize;
                host[row..row + size[0] as usize * 4].fill(0x97);
            }
        }
        for (y, row) in host.chunks_exact(PITCH).enumerate() {
            let left = if y < 64 { 64 * 4 } else { 0 };
            let first = if y < 720 { 7680 } else { 1344 * 4 };
            assert!(row[..left].iter().all(|b| *b == 0x97));
            assert!(row[left..first].iter().all(|b| *b == 0x31));
            assert!(row[first..7680].iter().all(|b| *b == 0x97));
            assert!(row[7680..].iter().all(|b| *b == 0x31));
        }
    }
    #[test]
    fn unknown_coverage_is_sticky() {
        for pass in [(0, 9, 1, 1), (15, 0, 1, 1), (15, 9, 2, 1), (15, 9, 1, 0)] {
            let mut p = Damage::default();
            p.begin(pass.0, pass.1, pass.2, pass.3);
            p.scissor(1, 1, 1, 1);
            p.draw();
            assert_eq!((p.plan(), p.bounds_known()), (0, false), "{pass:?}");
        }

        // A bad command after a known draw must also rule out later passes.
        let invalid: &[fn(&mut Damage)] = &[
            Damage::draw,
            Damage::reject,
            |p| p.begin(14, 9, 1, 1),
            |p| p.scissor(0, 0, 0, 1),
            |p| p.scissor(0, 0, 1, 0),
            |p| p.scissor(1 << 32, 0, 1, 1),
            |p| p.scissor(0, 1 << 32, 1, 1),
            |p| p.scissor(u64::MAX, 0, 1, 1),
            |p| p.scissor(1, 0, u64::MAX, 1),
            |p| p.scissor(0, 1, 1, u64::MAX),
        ];
        for (i, invalidate) in invalid.iter().enumerate() {
            let mut p = Damage::default();
            p.begin(15, 9, 1, 1);
            p.scissor(0, 0, 1, 1);
            p.draw();
            p.begin(15, 9, 1, 1);
            invalidate(&mut p);
            assert!(!p.bounds_known(), "case {i}");
            p.begin(15, 9, 1, 1);
            p.scissor(1, 1, 1, 1);
            p.draw();
            assert_eq!((p.plan(), p.bounds_known()), (0, false), "case {i}");
        }
    }
}
