//! Whether something in a terminal is asking for a password. `sudo`, `ssh` and the like turn
//! echo off and read a line, and to macOS that's a terminal like any other: no password field
//! says so.

use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

/// In any of this user's terminals: which one has the keyboard can't be told.
pub fn asks_for_password() -> bool {
    let Ok(dir) = std::fs::read_dir("/dev") else { return false };
    dir.flatten().filter(|e| is_terminal(&e.file_name().to_string_lossy())).any(|e| asks(&e.path()))
}

/// `ttys012`. (`ttys0` to `ttysf` are the old kind, which nothing uses.)
fn is_terminal(name: &str) -> bool {
    name.strip_prefix("ttys").is_some_and(|n| n.len() == 3 && n.bytes().all(|b| b.is_ascii_digit()))
}

/// Terminals of other users, and ones nobody has open, can't be opened.
fn asks(path: &Path) -> bool {
    std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOCTTY | libc::O_NONBLOCK)
        .open(path)
        .is_ok_and(|tty| hides_a_line(tty.as_raw_fd()))
}

/// Reads whole lines without showing them. Programs that draw their own screen (vim, Claude
/// Code) turn echo off too, but take each key as it comes.
fn hides_a_line(tty: RawFd) -> bool {
    // SAFETY: tcgetattr only writes to `now`, and says whether it did.
    let now = unsafe {
        let mut now = std::mem::zeroed::<libc::termios>();
        if libc::tcgetattr(tty, &mut now) != 0 {
            return false;
        }
        now
    };
    now.c_lflag & libc::ICANON != 0 && now.c_lflag & libc::ECHO == 0
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::fd::{FromRawFd, OwnedFd};

    /// A terminal with these local modes, and its path.
    fn terminal(modes: libc::tcflag_t) -> (OwnedFd, OwnedFd, std::path::PathBuf) {
        let (mut ours, mut theirs) = (0, 0);
        // SAFETY: plain libc calls on descriptors this test has just made.
        unsafe {
            use std::ptr::null_mut;
            assert_eq!(libc::openpty(&mut ours, &mut theirs, null_mut(), null_mut(), null_mut()), 0);
            let mut now = std::mem::zeroed::<libc::termios>();
            assert_eq!(libc::tcgetattr(theirs, &mut now), 0);
            now.c_lflag = modes;
            assert_eq!(libc::tcsetattr(theirs, libc::TCSANOW, &now), 0);
            let path = std::ffi::CStr::from_ptr(libc::ttyname(theirs)).to_string_lossy().into_owned();
            (OwnedFd::from_raw_fd(ours), OwnedFd::from_raw_fd(theirs), path.into())
        }
    }

    #[test]
    fn a_line_read_without_showing_it_is_a_password() {
        let (_ours, _theirs, path) = terminal(libc::ICANON | libc::ISIG);
        assert!(is_terminal(&path.file_name().unwrap().to_string_lossy()), "{path:?}");
        assert!(asks(&path));
        assert!(asks_for_password(), "found among all of them");
    }

    #[test]
    fn a_shell_or_a_full_screen_program_is_not() {
        let (_a, _b, shell) = terminal(libc::ICANON | libc::ECHO | libc::ISIG);
        assert!(!asks(&shell));
        let (_c, _d, editor) = terminal(0);
        assert!(!asks(&editor));
        assert!(!asks(Path::new("/dev/null")));
    }
}
