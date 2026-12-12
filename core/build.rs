fn build_mac() {
    let file = "src/platform/macos.mm";
    let mut b = cc::Build::new();
    if let Ok(os_version::OsVersion::MacOS(v)) = os_version::detect() {
        if v.version.contains("10.14") {
            b.flag("-DNO_InputMonitoringAuthStatus=1");
        }
    }
    b.flag("-std=c++17")
        .file(file)
        .file("src/platform/macos_input.mm")
        .file("src/platform/macos_text_focus.mm")
        .compile("macos");
    println!("cargo:rerun-if-changed={}", file);
    println!("cargo:rerun-if-changed=src/platform/macos_input.mm");
    println!("cargo:rerun-if-changed=src/platform/macos_text_focus.mm");
}

fn main() {
    assert!(
        std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos"),
        "SwiftDesk core builds on macOS only"
    );
    hbb_common::gen_version();
    build_mac();
    println!("cargo:rustc-link-lib=framework=ApplicationServices");
    println!("cargo:rustc-link-lib=framework=Security");
    println!("cargo:rustc-link-lib=framework=IOKit");
    println!("cargo:rustc-link-lib=bsm");
    // Homebrew's libaom is built with VMAF support and leaves it to the linker.
    // Link the static archive so the app bundle does not depend on Homebrew at runtime.
    for prefix in ["/opt/homebrew", "/usr/local"] {
        let dir = format!("{prefix}/lib");
        if std::path::Path::new(&format!("{dir}/libvmaf.a")).exists() {
            println!("cargo:rustc-link-search=native={dir}");
            println!("cargo:rustc-link-lib=static=vmaf");
            println!("cargo:rustc-link-lib=dylib=c++");
            break;
        }
    }
    println!("cargo:rerun-if-changed=build.rs");
}
