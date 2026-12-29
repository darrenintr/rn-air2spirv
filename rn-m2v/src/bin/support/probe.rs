//! Select one explicit, trusted driver pair for a standalone probe. Invalid
//! arguments must never silently fall back to the installed driver.
use metal2vulkan_runtime::Instance;

const LOADER: &str =
    "/Library/GPUBundles/RedNaviMTLDriver.bundle/Contents/Resources/vk/libvulkan.1.dylib";
const ICD: &str =
    "/Library/GPUBundles/RedNaviMTLDriver.bundle/Contents/Resources/vk/libvulkan_radeon.dylib";

pub(super) fn instance(args: &[String]) -> Result<Instance, String> {
    match args {
        [] => rn_m2v::direct_instance(LOADER, ICD),
        [flag, loader, icd] if flag == "--drivers" => rn_m2v::direct_instance(loader, icd),
        _ => Err("expected --drivers LOADER ICD or no driver arguments".into()),
    }
}
