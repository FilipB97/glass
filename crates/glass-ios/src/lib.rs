//! The iOS app's native half: the Glass app's own viewer (`crates/glass-host/src/viewer`,
//! compiled from there, so every app speaks the protocol the same way) with the Mac's decoder,
//! behind a small C interface (`ffi`, `ios/Glass/Native/glass.h`) for the Swift app in `ios/`.
#![cfg(target_os = "ios")]

mod ffi;
mod screen;

// Shared with the Android app, from its own file.
#[path = "../../glass-android/src/device.rs"]
mod device;

// Shared with the host, from its own files. They reach each other as `crate::…`; the few
// other things they ask of the host are below.
#[path = "../../glass-host/src/viewer/mod.rs"]
#[allow(dead_code, unused_imports, unused_assignments, unused_mut)]
mod viewer;
#[path = "../../glass-host/src/wire.rs"]
#[allow(dead_code)]
mod wire;
#[path = "../../glass-host/src/account/signin.rs"]
#[allow(dead_code)]
mod signin;

pub(crate) use device::config_dir;

/// Only a host has its own token.
pub(crate) fn default_token_file() -> std::path::PathBuf {
    config_dir().join("token")
}

mod remote {
    pub use crate::device::base;
    pub use crate::wire::{b64url, b64url_decode, direct_payload, id_for, signed_payload, verify};
}

mod control {
    pub use crate::wire::{STREAM_CLIPBOARD, STREAM_FILE, STREAM_INPUT, STREAM_LOSSLESS};

    pub fn getrandom(buf: &mut [u8]) -> anyhow::Result<()> {
        ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), buf).map_err(|_| anyhow::anyhow!("random"))
    }
}

mod actions {
    pub use crate::wire::grant_hash;
}

mod nearby {
    pub use crate::wire::private;
}

mod tunnel {
    pub use crate::wire::ServerTunnel;
}

mod clip {
    pub const MAX_IMAGE: usize = 8 << 20;
}

mod support {
    pub use crate::device::computer_name;
}
