use std::{env, path::PathBuf, process::Command};

fn main() {
    println!("cargo:rerun-if-changed=src/pw_bridge.c");
    if env::var_os("CARGO_FEATURE_PIPEWIRE").is_none() { return; }
    let out = PathBuf::from(env::var_os("OUT_DIR").expect("OUT_DIR"));
    let flags = Command::new("pkg-config").args(["--cflags", "libpipewire-0.3"])
        .output().expect("pkg-config required");
    assert!(flags.status.success(), "install libpipewire-0.3-dev");
    let cflags = String::from_utf8(flags.stdout).expect("pkg-config UTF-8");
    let object = out.join("pw_bridge.o");
    let archive = out.join("libstephania_pw_bridge.a");
    let mut cc = Command::new(env::var_os("CC").unwrap_or_else(|| "cc".into()));
    // PipeWire's SPA headers use GNU extensions (statement expressions).
    cc.args(["-std=gnu11", "-O2", "-fPIC", "-Wall", "-c", "src/pw_bridge.c", "-o"]).arg(&object);
    cc.args(cflags.split_whitespace());
    assert!(cc.status().expect("C compiler required").success(), "pw_bridge compile failed");
    let _ = std::fs::remove_file(&archive);
    assert!(Command::new(env::var_os("AR").unwrap_or_else(|| "ar".into()))
        .arg("crs").arg(&archive).arg(&object).status().expect("ar required").success());
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=stephania_pw_bridge");
    println!("cargo:rustc-link-lib=pipewire-0.3");
}
