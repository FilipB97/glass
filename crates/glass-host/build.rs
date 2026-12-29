// Windows: a version resource on the programs (product name, version, publisher), so
// Explorer, SmartScreen and code signing see what they are, and the Glass icon as icon 1:
// Explorer shows it, and the app's window (GPUI loads icon 1) shows it in the title bar,
// the taskbar and Alt+Tab. Nothing to do elsewhere.
fn main() {
    println!("cargo:rustc-check-cfg=cfg(glass_speech)");
    println!("cargo:rerun-if-changed=assets/glass.ico");
    // macOS: the `glass` program isn't in an app bundle, so the reasons macOS shows when it
    // asks for the microphone (a call with the person at the computer) are built into it.
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        println!("cargo:rerun-if-changed=assets/Info.plist");
        let plist = std::path::Path::new(&std::env::var("CARGO_MANIFEST_DIR").unwrap()).join("assets/Info.plist");
        println!("cargo:rustc-link-arg-bins=-Wl,-sectcreate,__TEXT,__info_plist,{}", plist.display());
        speech();
        return;
    }
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }
    let mut res = winresource::WindowsResource::new();
    res.set_icon("assets/glass.ico");
    res.set("ProductName", "Glass")
        .set("FileDescription", "Glass remote desktop")
        .set("CompanyName", "Glass")
        .set("LegalCopyright", "Copyright (c) 2026 Nathan Tarasiuk (MIT License)");
    if let Err(e) = res.compile() {
        panic!("Windows version resource: {e}");
    }
}

/// native/speech (Swift): understanding speech with what macOS 26 has built in. It needs that
/// system's SDK (Xcode 26) to build, and goes without on an older one. The program still runs on
/// every Mac Glass does: what's new in macOS 26 is linked weakly, and asked for first.
fn speech() {
    use std::process::Command;
    let source = std::path::Path::new(&std::env::var("CARGO_MANIFEST_DIR").unwrap()).join("../../native/speech/speech.swift");
    println!("cargo:rerun-if-changed={}", source.display());
    println!("cargo:rerun-if-env-changed=DEVELOPER_DIR");
    let ask = |args: &[&str]| {
        let out = Command::new("xcrun").args(["--sdk", "macosx"]).args(args).output().ok()?;
        out.status.success().then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
    };
    let version = ask(&["--show-sdk-version"]).unwrap_or_default();
    if version.split('.').next().and_then(|v| v.parse::<u32>().ok()).unwrap_or(0) < 26 {
        println!("cargo:warning=built without dictation on this computer: that needs the macOS 26 SDK (this is {version})");
        return;
    }
    let (sdk, swiftc) = (ask(&["--show-sdk-path"]).unwrap(), ask(&["-f", "swiftc"]).unwrap());
    let arch = match std::env::var("CARGO_CFG_TARGET_ARCH").as_deref() {
        Ok("aarch64") => "arm64",
        _ => "x86_64",
    };
    let out = std::env::var("OUT_DIR").unwrap();
    let built = Command::new(&swiftc)
        .args(["-O", "-whole-module-optimization", "-parse-as-library", "-module-name", "GlassSpeech", "-emit-library", "-static"])
        // Without this every library it could use is needed to start, used or not.
        .args(["-Xfrontend", "-disable-force-load-symbols"])
        .args(["-target", &format!("{arch}-apple-macosx13.0"), "-sdk", &sdk, "-o", &format!("{out}/libglassspeech.a")])
        .arg(&source)
        .status()
        .expect("swiftc");
    assert!(built.success(), "native/speech didn't build");
    println!("cargo:rustc-cfg=glass_speech");
    println!("cargo:rustc-link-search=native={out}");
    println!("cargo:rustc-link-lib=static=glassspeech");
    // Where the libraries it names are, for the linker; they're part of macOS.
    println!("cargo:rustc-link-search=native={sdk}/usr/lib/swift");
    let toolchain = std::path::Path::new(&swiftc).parent().unwrap().join("../lib/swift/macosx");
    println!("cargo:rustc-link-search=native={}", toolchain.display());
    // Only those it uses: some it names came with later systems.
    println!("cargo:rustc-link-arg=-Wl,-dead_strip_dylibs");
    // That also drops a framework whose classes are only looked up by name, and asking for a class
    // that isn't there ends the program. Needing one class from each keeps them: these are the ones
    // Glass (and GPUI) use that way. (`-needed_framework` does nothing here: the linker goes by the
    // first mention, which is the crates' own `-framework`.)
    for class in ["CAMetalLayer", "CWWiFiClient", "GCController", "LAContext"] {
        println!("cargo:rustc-link-arg-bin=glass-host=-Wl,-u,_OBJC_CLASS_$_{class}");
    }
    // Rust builds for macOS 11, where Swift's concurrency wasn't part of the system yet, so the
    // linker leaves finding it to the program. It's here on every Mac Glass runs on (13 and up).
    println!("cargo:rustc-link-arg=-Wl,-rpath,/usr/lib/swift");
}
