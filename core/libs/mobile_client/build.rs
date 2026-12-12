use std::{env, path::PathBuf};

fn main() {
    println!("cargo:rerun-if-changed=src/vp9.c");
    println!("cargo:rerun-if-changed=include/SwiftDeskMobileClient.h");
    println!("cargo:rerun-if-env-changed=SWIFTDESK_VPX_INCLUDE");
    println!("cargo:rerun-if-env-changed=SWIFTDESK_VPX_LIB");
    let os = env::var("CARGO_CFG_TARGET_OS").unwrap();
    let arch = env::var("CARGO_CFG_TARGET_ARCH").unwrap();
    let mac_vpx = PathBuf::from(if arch == "aarch64" {
        "/opt/homebrew"
    } else {
        "/usr/local"
    })
    .join("opt/libvpx");
    let path = |key, subdir| {
        env::var_os(key).map(PathBuf::from).unwrap_or_else(|| {
            assert_eq!(
                os, "macos",
                "Build iOS codec dependencies with mobile/build-native.sh"
            );
            mac_vpx.join(subdir)
        })
    };
    let include = path("SWIFTDESK_VPX_INCLUDE", "include");
    let lib = path("SWIFTDESK_VPX_LIB", "lib");
    println!("cargo:rerun-if-changed={}", lib.join("libvpx.a").display());
    cc::Build::new()
        .include(include)
        .file("src/vp9.c")
        .compile("swiftdesk_vp9");
    println!("cargo:rustc-link-search=native={}", lib.display());
    println!("cargo:rustc-link-lib=static=vpx");
    println!("cargo:rustc-link-lib=framework=Accelerate");
}
