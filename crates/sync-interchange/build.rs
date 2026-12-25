use std::env;
use std::path::PathBuf;

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let shim_root = manifest_dir.join("../../native/aaf-shim");
    let shim_src = shim_root.join("src/resolve_aaf_shim.cpp");
    let shim_inc = shim_root.join("include");

    println!("cargo:rerun-if-changed={}", shim_src.display());
    println!(
        "cargo:rerun-if-changed={}",
        shim_inc.join("resolve_aaf_shim.h").display()
    );
    println!("cargo:rerun-if-env-changed=AMWA_AAF_SDK_ROOT");

    let mut build = cc::Build::new();
    build
        .cpp(true)
        .std("c++17")
        .file(&shim_src)
        .include(&shim_inc)
        .warnings(true);

    if let Ok(sdk_root) = env::var("AMWA_AAF_SDK_ROOT") {
        let sdk_path = PathBuf::from(&sdk_root);
        let sdk_inc = sdk_path.join("include");
        let sdk_lib = sdk_path.join("lib");
        if sdk_inc.join("AAF.h").is_file() {
            build.define("RESOLVE_SYNC_HAS_AMWA_AAF_SDK", "1");
            build.include(&sdk_inc);
            println!("cargo:rustc-link-search=native={}", sdk_lib.display());
            println!("cargo:rustc-link-lib=aaflib");
            println!("cargo:rustc-link-lib=aafiid");
            println!("cargo:rustc-link-lib=com-api");
        }
    }

    build.compile("resolve_aaf_shim");
}
