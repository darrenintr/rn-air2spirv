//! Argument offsets come from the translator's public ABI for both descriptor and AIR layouts.
use super::*;
use metal2vulkan::bind::{
    ArgumentBufferLayout, ArgumentDescriptor, ArgumentMember, ArgumentType as Kind,
};
use std::ptr::null_mut;

#[repr(C)]
pub struct Arg {
    ty: u32,
    index: u32,
    count: u32,
    alignment: u32,
}

// The C handle is opaque. Classify the immutable layout once, without an
// allocation proportional to the largest argument ID or array length.
pub struct Layout {
    raw: ArgumentBufferLayout,
    lookup: Lookup,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Lookup {
    Dense(u32),
    Ordered,
    // A single array (pitch 0) or equally spaced sets of flat arguments.
    Arrays(u32),
    Scan,
}

impl Lookup {
    fn for_members(members: &[ArgumentMember]) -> Self {
        let Some(first) = members.first() else {
            return Self::Scan;
        };
        let pitch = members.get(1).map_or(0, |m| m.id.saturating_sub(first.id));
        let mut end = u64::from(first.id);
        let mut expected = end;
        let mut regular = pitch != 0 || members.len() == 1;
        for m in members {
            let start = u64::from(m.id);
            if start < end {
                // A later struct can have holes where an earlier member wins.
                return Self::Scan;
            }
            let width = u64::from(m.count) * u64::from(m.ids_per_element.max(1));
            regular &= start == expected
                && m.ty != Kind::Struct
                && m.ids_per_element <= 1
                && m.count != 0
                && (pitch == 0 || m.count <= pitch);
            expected = start + u64::from(pitch);
            end = start + width; // One u32 plus the product of two u32s fits.
        }
        if regular && pitch == 1 {
            Self::Dense(first.id)
        } else if regular {
            Self::Arrays(pitch)
        } else if members.len() >= 64 {
            // Partitioning a short list costs more than a reverse scan.
            Self::Ordered
        } else {
            Self::Scan
        }
    }
}

impl Layout {
    fn boxed(raw: ArgumentBufferLayout) -> *mut Self {
        let lookup = Lookup::for_members(&raw.members);
        Box::into_raw(Box::new(Self { raw, lookup }))
    }

    // Keep the strategy dispatch in the C entry points. The recursive scan
    // stays out of line so fallback layouts still make only one resolver call.
    #[inline(always)]
    fn place(&self, i: u64) -> Option<(&ArgumentMember, u64)> {
        let members = &self.raw.members;
        match self.lookup {
            Lookup::Dense(base) => {
                let index = usize::try_from(i.checked_sub(u64::from(base))?).ok()?;
                let m = members.get(index)?;
                Some((m, m.offset))
            }
            Lookup::Ordered => {
                let end = members.partition_point(|m| u64::from(m.id) <= i);
                // Only this member can contain i. Still check array bounds,
                // struct fields and byte arithmetic in the regular resolver.
                place(&members[end.checked_sub(1)?..end], i)
            }
            Lookup::Arrays(pitch) => {
                let first = members.first()?;
                let m = if pitch == 0 {
                    first
                } else {
                    let index = i.checked_sub(u64::from(first.id))? / u64::from(pitch);
                    members.get(usize::try_from(index).ok()?)?
                };
                let element = i.checked_sub(u64::from(m.id))?;
                if element >= u64::from(m.count) {
                    return None;
                }
                Some((m, m.offset.checked_add(m.stride.checked_mul(element)?)?))
            }
            Lookup::Scan => place(members, i),
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn rn_m2v_layout_desc(args: *const Arg, n: usize) -> *mut Layout {
    if args.is_null() || n == 0 || n > isize::MAX as usize / std::mem::size_of::<Arg>() {
        return null_mut();
    }
    let mut desc = Vec::new();
    if desc.try_reserve_exact(n).is_err() {
        return null_mut();
    }
    for a in std::slice::from_raw_parts(args, n) {
        let Ok(ty) = DataType::try_from(a.ty) else {
            return null_mut();
        };
        let mut d = ArgumentDescriptor::new(ty, a.index);
        d.array_length = a.count;
        d.constant_block_alignment = a.alignment;
        desc.push(d);
    }
    ArgumentBufferLayout::from_descriptors(&desc).map_or(null_mut(), Layout::boxed)
}
#[no_mangle]
pub unsafe extern "C" fn rn_m2v_layout_function(f: *const Function, i: u64) -> *mut Layout {
    let result = (|| {
        let f = f.as_ref()?.linked().ok()?;
        f.function
            .argument_buffer_layout(
                i.try_into().ok()?,
                &f.constants,
                &metal2vulkan::Budget::standard(),
            )
            .ok()
    })();
    result.map_or(null_mut(), Layout::boxed)
}
#[no_mangle]
pub unsafe extern "C" fn rn_m2v_layout_length(l: *const Layout) -> u64 {
    l.as_ref().map_or(0, |v| v.raw.encoded_length)
}
#[no_mangle]
pub unsafe extern "C" fn rn_m2v_layout_alignment(l: *const Layout) -> u64 {
    l.as_ref().map_or(0, |v| v.raw.alignment)
}
#[no_mangle]
pub unsafe extern "C" fn rn_m2v_layout_free(l: *mut Layout) {
    if !l.is_null() {
        drop(Box::from_raw(l))
    }
}

fn place(members: &[ArgumentMember], i: u64) -> Option<(&ArgumentMember, u64)> {
    // Metal resolves overlapping IDs to the last descriptor.
    for m in members.iter().rev() {
        let Some(rel) = i.checked_sub(u64::from(m.id)) else {
            continue;
        };
        let span = u64::from(m.ids_per_element.max(1));
        let element = rel.checked_div(span)?;
        if element >= u64::from(m.count) {
            continue;
        }
        let offset = m.offset.checked_add(m.stride.checked_mul(element)?)?;
        if m.ty == Kind::Struct {
            let Some((field, delta)) = place(&m.layout.as_deref()?.members, rel % span) else {
                continue;
            };
            return Some((field, offset.checked_add(delta)?));
        }
        return Some((m, offset));
    }
    None
}
#[no_mangle]
pub unsafe extern "C" fn rn_m2v_layout_child(l: *const Layout, i: u64) -> *mut Layout {
    let Some((m, _)) = l.as_ref().and_then(|l| l.place(i)) else {
        return null_mut();
    };
    if m.ty != Kind::Buffer {
        return null_mut();
    }
    m.layout
        .as_deref()
        .cloned()
        .map_or(null_mut(), Layout::boxed)
}
#[no_mangle]
pub unsafe extern "C" fn rn_m2v_layout_offset(l: *const Layout, i: u64, kind: u32) -> u64 {
    let Some(l) = l.as_ref() else { return u64::MAX };
    let Some((m, off)) = l.place(i) else {
        return u64::MAX;
    };
    checked_offset(&l.raw, m, off, kind)
}

fn checked_offset(l: &ArgumentBufferLayout, m: &ArgumentMember, off: u64, kind: u32) -> u64 {
    let ty = match m.ty {
        Kind::Constant => 0,
        Kind::Buffer => 1,
        Kind::Texture => 2,
        Kind::Sampler => 3,
        Kind::IndirectCommandBuffer => 4,
        Kind::VisibleFunctionTable => 5,
        _ => return u64::MAX,
    };
    if ty != kind
        || (ty != 0 && m.size != 8)
        || off
            .checked_add(m.size)
            .is_none_or(|end| end > l.encoded_length)
    {
        return u64::MAX;
    }
    off
}
#[cfg(test)]
mod tests {
    use super::*;

    // The pre-index implementation, including the C call boundary and all
    // offset/type validation. Keep it as the oracle for each lookup strategy.
    unsafe extern "C" fn scan_offset(l: *const ArgumentBufferLayout, i: u64, kind: u32) -> u64 {
        let Some(l) = l.as_ref() else { return u64::MAX };
        let Some((m, off)) = place(&l.members, i) else {
            return u64::MAX;
        };
        checked_offset(l, m, off, kind)
    }

    fn layout(raw: ArgumentBufferLayout) -> Box<Layout> {
        unsafe { Box::from_raw(Layout::boxed(raw)) }
    }

    fn textures(n: u32, first: u32, step: u32, count: u32) -> ArgumentBufferLayout {
        let descriptors: Vec<_> = (0..n)
            .map(|i| {
                let mut d = ArgumentDescriptor::new(DataType::Texture, first + i * step);
                d.array_length = count;
                d
            })
            .collect();
        ArgumentBufferLayout::from_descriptors(&descriptors).unwrap()
    }

    fn compare(l: &Layout, ids: impl Iterator<Item = u64>) {
        for i in ids {
            let scan = place(&l.raw.members, i);
            let found = l.place(i);
            assert_eq!(
                scan.map(|(m, o)| (std::ptr::from_ref(m), o)),
                found.map(|(m, o)| (std::ptr::from_ref(m), o)),
                "slot {i}"
            );
            for kind in 0..=6 {
                unsafe {
                    assert_eq!(
                        rn_m2v_layout_offset(l, i, kind),
                        scan_offset(&l.raw, i, kind),
                        "slot {i}, kind {kind}"
                    );
                }
            }
        }
    }

    #[test]
    fn lookup_matches_scan_for_sparse_dense_overlapping_and_wide_ids() {
        for (raw, strategy) in [
            (textures(32, 5, 1, 1), Lookup::Dense(5)),
            (textures(64, 7, 5, 3), Lookup::Arrays(5)),
            (textures(12, 4, 2, 5), Lookup::Scan),
            (textures(4, 1, 0, 1), Lookup::Scan),
            (textures(2, u32::MAX - 1, 1, 1), Lookup::Dense(u32::MAX - 1)),
            (textures(1, u32::MAX, 0, u32::MAX), Lookup::Arrays(0)),
        ] {
            let l = layout(raw);
            assert_eq!(l.lookup, strategy);
            let max = u64::from(u32::MAX);
            compare(
                &l,
                (0..340)
                    .chain(max - 3..=max + 3)
                    .chain([2 * max - 1, 2 * max, u64::MAX]),
            );
        }
        let mut raw = textures(16, 0, 1, 1);
        raw.members.reverse();
        let l = layout(raw);
        assert_eq!(l.lookup, Lookup::Scan);
        compare(&l, 0..20);
        let mut varied = textures(64, 0, 5, 3);
        varied.members[12].id += 1;
        let l = layout(varied);
        assert_eq!(l.lookup, Lookup::Ordered);
        compare(&l, 0..330);
    }

    #[test]
    fn array_pitch_respects_individual_lengths_and_final_overhang() {
        let mut raw = textures(4, 4, 5, 5);
        raw.members[1].count = 1;
        raw.members[1].ids_per_element = 0;
        raw.members[2].stride = 0;
        let l = layout(raw.clone());
        assert_eq!(l.lookup, Lookup::Arrays(5));
        compare(&l, 0..32);
        // A final array can extend past the otherwise regular spacing.
        raw.members[3].count = 8;
        raw.encoded_length += 24;
        let l = layout(raw);
        assert_eq!(l.lookup, Lookup::Scan);
        compare(&l, 0..32);
        let l = layout(textures(2, 0, u32::MAX, 3));
        let max = u64::from(u32::MAX);
        compare(&l, (0..4).chain(max - 1..=max + 4).chain([u64::MAX]));
    }

    #[test]
    fn nested_array_holes_fall_through_and_child_outlives_parent() {
        let mut raw = textures(2, 1, 2, 1);
        let mut fields = textures(2, 0, 2, 1);
        fields.members[0].ty = Kind::Buffer;
        fields.members[0].layout = Some(Arc::new(textures(4, 7, 1, 1)));
        let array = &mut raw.members[1];
        array.ty = Kind::Struct;
        array.count = 2;
        array.ids_per_element = 3;
        array.stride = fields.encoded_length;
        array.layout = Some(Arc::new(fields));
        raw.encoded_length = 40;
        let mut ordered = raw.clone();
        ordered.members.extend(textures(62, 10, 1, 1).members);
        let l = layout(ordered);
        assert_eq!(l.lookup, Lookup::Ordered);
        compare(&l, 0..12);
        raw.members[0].id = 4; // Falls in the first struct's gap.
        let l = layout(raw);
        assert_eq!(l.lookup, Lookup::Scan);
        compare(&l, 0..12);
        unsafe {
            assert_eq!(rn_m2v_layout_offset(&*l, 4, 2), 0);
            assert_eq!(rn_m2v_layout_offset(&*l, 8, 2), 32);
            assert!(rn_m2v_layout_child(&*l, 4).is_null());
            let child = rn_m2v_layout_child(&*l, 6);
            drop(l);
            assert_eq!(rn_m2v_layout_offset(child, 10, 2), 24);
            rn_m2v_layout_free(child);
        }
    }

    #[test]
    fn lookup_still_rejects_invalid_offsets_and_sizes() {
        let mut raw = textures(3, 0, 1, 1);
        raw.members[0].size = 4;
        raw.members[1].offset = u64::MAX;
        raw.members[2].offset = raw.encoded_length;
        let l = layout(raw);
        for i in 0..3 {
            assert_eq!(unsafe { rn_m2v_layout_offset(&*l, i, 2) }, u64::MAX);
        }
        let mut raw = textures(2, 0, 4, 3);
        raw.members[1].stride = u64::MAX;
        compare(&layout(raw), 0..9);
    }

    #[test]
    #[ignore = "CPU microbenchmark, run in release mode with --ignored --nocapture"]
    fn bench_argument_offsets() {
        use std::{hint::black_box, time::Instant};
        fn time(ids: &[u64], lookup: impl Fn(u64) -> u64) -> f64 {
            let rounds = 131072 / ids.len();
            let start = Instant::now();
            for _ in 0..rounds {
                for &i in ids {
                    black_box(lookup(black_box(i)));
                }
            }
            start.elapsed().as_secs_f64() * 1e9 / (rounds * ids.len()) as f64
        }
        for (n, step, count) in [
            (1, 1, 1),
            (4, 1, 1),
            (16, 1, 1),
            (64, 1, 1),
            (256, 1, 1),
            (1, 1, 64),
            (4, 5, 3),
            (8, 5, 3),
            (16, 5, 3),
            (32, 5, 3),
            (64, 5, 3),
            (4, 0, 3),
            (16, 0, 3),
            (64, 0, 3),
            (64, 2, 3),
        ] {
            let mut raw = textures(n, 0, step, count);
            if step == 0 {
                for (i, m) in raw.members.iter_mut().enumerate() {
                    m.id = (i * 5 + i / 3) as u32;
                }
            }
            let l = layout(raw);
            let ids: Vec<_> = l
                .raw
                .members
                .iter()
                .flat_map(|m| (0..m.count).map(move |j| u64::from(m.id + j)))
                .collect();
            compare(&l, ids.iter().copied());
            type Offset<T> = unsafe extern "C" fn(*const T, u64, u32) -> u64;
            let before = black_box(scan_offset as Offset<ArgumentBufferLayout>);
            let after = black_box(rn_m2v_layout_offset as Offset<Layout>);
            let mut samples = [[0.0; 9]; 2];
            for r in 0..9 {
                for s in [r % 2, 1 - r % 2] {
                    samples[s][r] = if s == 0 {
                        time(&ids, |i| unsafe { before(&l.raw, i, 2) })
                    } else {
                        time(&ids, |i| unsafe { after(&*l, i, 2) })
                    };
                }
            }
            for sample in &mut samples {
                sample.sort_by(f64::total_cmp);
            }
            eprintln!("members={n} step={step} count={count} {:?} scan={:.2} indexed={:.2} ns/offset (median of 9)",
                      l.lookup, samples[0][4], samples[1][4]);
        }
    }

    #[test]
    fn later_argument_overrides_an_array_element() {
        let args = [
            Arg {
                ty: DataType::Texture as u32,
                index: 3,
                count: 2,
                alignment: 0,
            },
            Arg {
                ty: DataType::Pointer as u32,
                index: 4,
                count: 1,
                alignment: 0,
            },
        ];
        unsafe {
            let layout = rn_m2v_layout_desc(args.as_ptr(), args.len());
            assert_eq!(rn_m2v_layout_offset(layout, 3, 2), 0);
            assert_eq!(rn_m2v_layout_offset(layout, 4, 1), 16);
            assert_eq!(rn_m2v_layout_offset(layout, 4, 2), u64::MAX);
            rn_m2v_layout_free(layout);
        }
    }
    #[test]
    fn sparse_ids_type_checks_and_array_stride() {
        let args = [
            Arg {
                ty: DataType::UInt as u32,
                index: 2,
                count: 1,
                alignment: 0,
            },
            Arg {
                ty: DataType::Texture as u32,
                index: 6,
                count: 2,
                alignment: 0,
            },
        ];
        unsafe {
            let layout = rn_m2v_layout_desc(args.as_ptr(), args.len());
            assert!(!layout.is_null());
            assert_eq!(rn_m2v_layout_length(layout), 24);
            for (idx, ty, off) in [
                (2, 0, 0),
                (6, 2, 8),
                (7, 2, 16),
                (5, 2, u64::MAX),
                (6, 0, u64::MAX),
                (8, 2, u64::MAX),
                (u64::MAX, 2, u64::MAX),
            ] {
                assert_eq!(rn_m2v_layout_offset(layout, idx, ty), off);
            }
            rn_m2v_layout_free(layout);
        }
    }
}
