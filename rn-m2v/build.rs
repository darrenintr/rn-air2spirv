fn main() {
    let manifest = std::fs::read_to_string("Cargo.toml").unwrap();
    let mut pins = manifest
        .split(".upstream/")
        .skip(1)
        .map(|path| path.split('/').next().unwrap());
    let pin = pins.next().expect("missing upstream revision");
    assert!(
        pin.len() == 40 && pin.bytes().all(|b| b.is_ascii_hexdigit()) && pins.eq([pin]),
        "translator and runtime must use the same full revision"
    );
    println!("cargo:rustc-env=M2V_REV={pin}");
    // Keep upstream.py restore usable with the previous, pre-deferred-free API.
    println!("cargo:rustc-check-cfg=cfg(m2v_legacy_imports)");
    if pin == "dd023e0effed020921639f3ac2a0729971b63fd1" {
        println!("cargo:rustc-cfg=m2v_legacy_imports");
    }
    println!("cargo:rerun-if-changed=Cargo.toml");
    println!("cargo:rerun-if-env-changed=SDKROOT");
    println!("cargo:rustc-cdylib-link-arg=-Wl,-install_name,@loader_path/librn_m2v.dylib");
    let out = std::env::var("OUT_DIR").unwrap();
    if std::env::var_os("CARGO_FEATURE_CORNER_AA").is_some() {
        let source = "shaders/corner_aa.metal";
        println!("cargo:rerun-if-changed={source}");
        let status = std::process::Command::new("xcrun")
            .args(["-sdk", "macosx", "metal", "-std=metal3.0", source, "-o"])
            .arg(format!("{out}/corner_aa.metallib"))
            .status()
            .expect("Metal toolchain required for the experimental corner-aa feature");
        assert!(status.success(), "corner AA shader failed to compile");
    }
    let status = std::process::Command::new("clang")
        .args([
            "-c",
            "src/iosurface.c",
            "-o",
            &format!("{out}/iosurface.o"),
            "-I",
            &format!(
                "{}/System/Library/Frameworks/IOSurface.framework/Headers",
                std::env::var("SDKROOT").unwrap_or_else(|_| {
                    String::from_utf8(
                        std::process::Command::new("xcrun")
                            .args(["--show-sdk-path"])
                            .output()
                            .expect("xcrun")
                            .stdout,
                    )
                    .unwrap()
                    .trim()
                    .to_string()
                })
            ),
        ])
        .status()
        .expect("clang iosurface.c");
    assert!(status.success(), "clang failed on src/iosurface.c");
    let status = std::process::Command::new("ar")
        .args([
            "rcs",
            &format!("{out}/librn_iosurface.a"),
            &format!("{out}/iosurface.o"),
        ])
        .status()
        .expect("ar");
    assert!(status.success(), "ar failed");
    println!("cargo:rustc-link-search=native={out}");
    println!("cargo:rustc-link-lib=static=rn_iosurface");
    println!("cargo:rustc-link-lib=framework=IOSurface");
    println!("cargo:rustc-link-lib=framework=CoreFoundation");
    println!("cargo:rerun-if-changed=src/iosurface.c");
}
