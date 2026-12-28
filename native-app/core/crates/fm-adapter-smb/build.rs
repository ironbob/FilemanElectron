use std::path::PathBuf;

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=LIBSMB2_DIR");
    if std::env::var_os("CARGO_FEATURE_LIBSMB2").is_none() {
        return;
    }
    let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let base = std::env::var_os("LIBSMB2_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| manifest_dir.join("../../vendor/libsmb2"));
    let lib_dir = base.join("lib");
    println!("cargo:rustc-link-search=native={}", lib_dir.display());
    println!("cargo:rustc-link-lib=dylib=smb2");
    // POC binaries link against the vendored dylib directly; packaging rewrites to @rpath.
    println!("cargo:rustc-link-arg=-Wl,-rpath,{}", lib_dir.display());
}
