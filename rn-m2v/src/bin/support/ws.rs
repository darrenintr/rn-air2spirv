//! Representative descriptors for the side-process probe and offline regressions.
//! A diagnostic name does not capture the application's actual render pass,
//! storage precision, vertex layout or specialization constants.
use metal2vulkan::{
    library::Library,
    metal::{DataType, PixelFormat, VertexFormat},
    pipeline::{
        ColorAttachmentDescriptor, FunctionDescriptor, RenderPipelineDescriptor, StageSource,
        VertexAttributeDescriptor, VertexBufferLayoutDescriptor, VertexDescriptor,
    },
    Budget,
};

fn stage(library: &Library, name: &str) -> Result<StageSource, String> {
    let function = library.function(name).map_err(|e| format!("{name}: {e}"))?;
    let mut descriptor = FunctionDescriptor::new(function);
    descriptor.specialized = true;
    Ok(StageSource::Function(descriptor))
}

fn vertex_format(ty: DataType) -> Option<(VertexFormat, u32)> {
    Some(match ty {
        DataType::Float => (VertexFormat::Float, 4),
        DataType::Float2 => (VertexFormat::Float2, 8),
        DataType::Float3 => (VertexFormat::Float3, 12),
        DataType::Float4 => (VertexFormat::Float4, 16),
        DataType::Half => (VertexFormat::Half, 2),
        DataType::Half2 => (VertexFormat::Half2, 4),
        DataType::Half3 => (VertexFormat::Half3, 6),
        DataType::Half4 => (VertexFormat::Half4, 8),
        DataType::Int => (VertexFormat::Int, 4),
        DataType::Int2 => (VertexFormat::Int2, 8),
        DataType::Int3 => (VertexFormat::Int3, 12),
        DataType::Int4 => (VertexFormat::Int4, 16),
        DataType::UInt => (VertexFormat::UInt, 4),
        DataType::UInt2 => (VertexFormat::UInt2, 8),
        DataType::UInt3 => (VertexFormat::UInt3, 12),
        DataType::UInt4 => (VertexFormat::UInt4, 16),
        DataType::Short => (VertexFormat::Short, 2),
        DataType::Short2 => (VertexFormat::Short2, 4),
        DataType::Short3 => (VertexFormat::Short3, 6),
        DataType::Short4 => (VertexFormat::Short4, 8),
        DataType::UShort => (VertexFormat::UShort, 2),
        DataType::UShort2 => (VertexFormat::UShort2, 4),
        DataType::UShort3 => (VertexFormat::UShort3, 6),
        DataType::UShort4 => (VertexFormat::UShort4, 8),
        DataType::Char => (VertexFormat::Char, 1),
        DataType::Char2 => (VertexFormat::Char2, 2),
        DataType::Char3 => (VertexFormat::Char3, 3),
        DataType::Char4 => (VertexFormat::Char4, 4),
        DataType::UChar => (VertexFormat::UChar, 1),
        DataType::UChar2 => (VertexFormat::UChar2, 2),
        DataType::UChar3 => (VertexFormat::UChar3, 3),
        DataType::UChar4 => (VertexFormat::UChar4, 4),
        _ => return None,
    })
}

fn inferred_vertex(library: &Library, name: &str) -> Result<Option<VertexDescriptor>, String> {
    let function = library.function(name).map_err(|e| format!("{name}: {e}"))?;
    let properties = function
        .properties(&Budget::standard())
        .map_err(|e| format!("{name} properties: {e}"))?;
    let Some(attributes) = properties.vertex_attributes() else {
        return Ok(None);
    };
    if attributes.is_empty() {
        return Ok(None);
    }
    let mut descriptor = VertexDescriptor::new();
    let mut offset = 0u32;
    for attribute in attributes {
        let (format, size) = vertex_format(attribute.attribute_type()).ok_or_else(|| {
            format!(
                "{name} attribute {} type {:?}",
                attribute.attribute_index(),
                attribute.attribute_type()
            )
        })?;
        descriptor.attributes.insert(
            attribute.attribute_index(),
            VertexAttributeDescriptor::new(format, offset, 0),
        );
        offset = offset.saturating_add(size);
    }
    descriptor
        .layouts
        .insert(0, VertexBufferLayoutDescriptor::new(Some(offset.max(1))));
    Ok(Some(descriptor))
}

pub(super) fn descriptor(
    vlib: &Library,
    vertex: &str,
    flib: &Library,
    fragment: &str,
) -> Result<RenderPipelineDescriptor, String> {
    let mut descriptor = RenderPipelineDescriptor::new(stage(vlib, vertex)?);
    descriptor.fragment = Some(stage(flib, fragment)?);
    descriptor.vertex_descriptor = inferred_vertex(vlib, vertex)?;
    // Keep both luma and chroma. A single R attachment can silently discard UV.
    use PixelFormat::*;
    let formats: &[PixelFormat] = match fragment {
        "ColorFillYCbCr" | "UberResampleLanczosFragmentYCbCr" => &[R8Unorm, RG8Unorm],
        "ColorFillYCbCr_ChromaOnly" | "SimpleTextureFragmentUV" => &[RG8Unorm],
        "brim_init_lpf" | "brim_init_lph" | "brim_jump_lpf" | "brim_jump_lph" => &[RG32Uint],
        _ => &[BGRA8Unorm],
    };
    for (slot, &format) in formats.iter().enumerate() {
        descriptor.color_attachments[slot] = Some(ColorAttachmentDescriptor::new(format));
    }
    Ok(descriptor)
}
