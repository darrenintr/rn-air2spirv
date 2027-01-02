//! The display filter never changes the unfiltered IOSurface image.
//! The final ordered dispatch reads the unfiltered linear mirror, or a
//! per-slot scratch copy when the render already wrote the display slot.
use super::*;

#[derive(Clone)]
pub(super) struct Pipelines {
    patch: ComputePipelineState,
    full: Option<ComputePipelineState>,
    delta: Option<ComputePipelineState>,
    compare: Option<(ComputePipelineState, ComputePipelineState)>,
    prime: Option<ComputePipelineState>,
}

pub(super) struct Input<'a> {
    pipeline: &'a ComputePipelineState,
    delta: Option<&'a ComputePipelineState>,
    prime: Option<&'a ComputePipelineState>,
    priming: bool,
    buffer: &'a Buffer,
    export: Option<(&'a Buffer, &'a Buffer)>,
}

pub(super) struct Pass {
    pub(super) device: Device,
    pipelines: Pipelines,
    source: Buffer,
    _storage: Block,
}

fn pipeline(device: &Device, name: &str) -> Option<ComputePipelineState> {
    let bytes = include_bytes!(concat!(env!("OUT_DIR"), "/corner_aa.metallib"));
    let library = Library::parse(bytes).ok()?;
    let kernel = FunctionDescriptor::new(library.function(name).ok()?);
    let descriptor = ComputePipelineDescriptor::new(StageSource::Function(kernel));
    // No samplers. No shader-visible descriptor leases.
    device
        .new_compute_pipeline_state(&descriptor, |_| Ok(vec![]))
        .ok()
}

impl Pass {
    pub(super) fn for_target(device: &DeviceHandle) -> Option<Arc<Self>> {
        if device.mirror_limit != surfaces::COMPOSITOR_LIMIT {
            return None;
        }
        let pipelines = device
            .corner_pipeline
            .get_or_init(|| {
                Some(Pipelines {
                    patch: pipeline(&device.device, "rn_corner_aa")?,
                    full: pipeline(&device.device, "rn_corner_aa_full"),
                    delta: pipeline(&device.device, "rn_corner_aa_delta"),
                    prime: pipeline(&device.device, "rn_corner_compare_prime"),
                    compare: pipeline(&device.device, "rn_corner_compare")
                        .zip(pipeline(&device.device, "rn_corner_compare_delta")),
                })
            })
            .as_ref()?;
        let len = surfaces::NATIVE_BYTES;
        let storage = device.device.take_block(MemoryClass::Private, len).ok()?;
        if !storage.device_local || storage.contents.is_some() {
            return None;
        }
        let source = device.device.new_buffer(storage.id, 0, len, None).ok()?;
        Some(Arc::new(Self {
            device: device.device.clone(),
            pipelines: pipelines.clone(),
            source,
            _storage: storage,
        }))
    }

    pub(super) fn copy(&self, blit: &mut BlitCommandEncoder, slot: &Buffer) -> Result<(), String> {
        blit.copy_from_buffer_to_buffer(slot, 0, &self.source, 0, surfaces::NATIVE_BYTES)
            .map_err(|e| format!("corner AA source: {e}"))
    }

    // Admission proved an in-place BGRA8 root over a managed device
    // mirror. Recheck aliasing at submission and keep ordinary snapshots
    // for anything that no longer has the exact linear layout.
    pub(super) fn linear_input<'a>(&'a self, s: &'a SurfaceBinding) -> Option<Input<'a>> {
        let root = s.unaliased_root()?;
        if (root.offset, root.pitch, root.desc.width, root.desc.height) != (0, 7680, 1920, 1080)
            || root.desc.pixel_format != PixelFormat::BGRA8Unorm
            || s.buffer.length() < surfaces::NATIVE_BYTES
        {
            return None;
        }
        Some(Input {
            pipeline: self.pipelines.full.as_ref()?,
            buffer: &s.buffer,
            delta: self.pipelines.delta.as_ref(),
            prime: self
                .pipelines
                .compare
                .as_ref()
                .and(self.pipelines.prime.as_ref()),
            priming: false,
            export: None,
        })
    }

    pub(super) fn supports_delta(&self) -> bool {
        self.pipelines.delta.is_some()
    }

    pub(super) fn supports_comparison(&self) -> bool {
        self.pipelines.compare.is_some()
    }

    pub(super) fn encode(
        &self,
        command: &CommandBuffer,
        slot: &Buffer,
        input: Option<Input<'_>>,
        comparison: Option<&(Buffer, Buffer)>,
    ) -> Result<(), String> {
        // A downgraded snapshot uses the original patch path. In this case
        // the group buffer stays zero and the publisher makes no claim.
        let measured = comparison
            .zip(self.pipelines.compare.as_ref())
            .filter(|_| input.is_some());
        let input = input.unwrap_or(Input {
            pipeline: &self.pipelines.patch,
            buffer: &self.source,
            delta: None,
            prime: None,
            priming: false,
            export: None,
        });
        if input.priming && measured.is_none() {
            return Err("missing comparison for full compositor export".into());
        }
        let pipeline = match measured {
            Some(_) if input.priming => input.pipeline,
            Some((_, (full, delta))) => {
                if input.export.is_some() {
                    delta
                } else {
                    full
                }
            }
            None => input.pipeline,
        };
        let mut encoder = command
            .compute_command_encoder(DispatchType::Serial)
            .map_err(|e| format!("corner AA encoder: {e}"))?;
        let result = encoder
            .set_compute_pipeline_state(pipeline)
            .and_then(|_| encoder.set_buffer(Some(input.buffer), 0, 0))
            .and_then(|_| encoder.set_buffer(Some(slot), 0, 1))
            .and_then(|_| {
                if let Some((raw, host)) = input.export {
                    encoder.set_buffer(Some(raw), 0, 2)?;
                    encoder.set_buffer(Some(host), 0, 3)?;
                }
                if let Some(((previous, counts), _)) = measured {
                    let i = if input.export.is_some() { 4 } else { 2 };
                    encoder.set_buffer(Some(previous), 0, i)?;
                    encoder.set_buffer(Some(counts), 0, i + 1)?;
                }
                Ok(())
            })
            .and_then(|_| {
                // Counted snapshots use the 16 x 8 bins expected by rn_measure.
                // Other passes can cover longer contiguous rows per wave.
                if measured.is_some() {
                    encoder.dispatch_threadgroups([120, 135, 1], [16, 8, 1])
                } else {
                    encoder.dispatch_threadgroups([60, 270, 1], [32, 4, 1])
                }
            });
        encoder.end_encoding();
        result.map_err(|e| format!("corner AA dispatch: {e}"))
    }
}

impl<'a> Input<'a> {
    // Slot, previous image and counts retain precisely the delta layout.
    pub(super) fn enable_prime(&mut self, raw: &'a Buffer, host: &'a Buffer) -> bool {
        let Some(pipeline) = self.prime else {
            return false;
        };
        self.priming = true;
        self.pipeline = pipeline;
        self.export = Some((raw, host));
        true
    }

    pub(super) fn enable_delta(&mut self, raw: &'a Buffer, host: &'a Buffer) -> bool {
        let Some(pipeline) = self.delta else {
            return false;
        };
        self.pipeline = pipeline;
        self.export = Some((raw, host));
        true
    }
}
