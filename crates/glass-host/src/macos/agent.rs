//! Runs the host as a per-user LaunchAgent: starts at login, restarts if it exits, and
//! gets its own Screen Recording / Accessibility grants (separate from the Terminal's).

use std::path::PathBuf;
use std::process::Command;
use std::time::Duration;

use anyhow::{Context, Result};

pub const LABEL: &str = "dev.glassdesk.host";

/// Where to look when it doesn't start, for messages.
pub fn log_hint() -> &'static str {
    " Check ~/Library/Logs/Glass/agent.log."
}

pub fn plist_path() -> PathBuf {
    crate::home()
        .join("Library/LaunchAgents")
        .join(format!("{LABEL}.plist"))
}

fn domain() -> String {
    format!("gui/{}", unsafe { libc_getuid() })
}

unsafe extern "C" {
    #[link_name = "getuid"]
    fn libc_getuid() -> u32;
}

pub fn is_installed() -> bool {
    plist_path().exists()
}

/// This binary, where it's really installed (`glass` in ~/.local/bin is a link to it).
pub fn exe() -> Result<PathBuf> {
    Ok(std::env::current_exe()?.canonicalize()?)
}

/// Writes the agent plist for this binary and (re)starts it.
pub fn install(start_at_login: bool) -> Result<()> {
    let exe = exe()?;
    let logs = super::log_dir();
    std::fs::create_dir_all(&logs)?;
    let plist = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>{LABEL}</string>
  <key>ProgramArguments</key><array><string>{exe}</string></array>
  <key>RunAtLoad</key><{run_at_load}/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
  <key>EnvironmentVariables</key><dict>
    <key>GLASS_SUPERVISED</key><string>1</string>
    <key>PATH</key><string>/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>StandardOutPath</key><string>{out}</string>
  <key>StandardErrorPath</key><string>{out}</string>
</dict>
</plist>
"#,
        exe = exe.display(),
        run_at_load = if start_at_login { "true" } else { "false" },
        out = logs.join("agent.log").display(),
    );
    std::fs::create_dir_all(plist_path().parent().unwrap())?;
    std::fs::write(plist_path(), plist)?;

    stop();
    // launchd can take a few seconds to let go of the old one, and refuses the new one until then.
    retry(10, Duration::from_secs(1), bootstrap)?;
    restart()
}

fn bootstrap() -> Result<()> {
    let out = Command::new("launchctl").arg("bootstrap").arg(domain()).arg(plist_path()).output()?;
    anyhow::ensure!(out.status.success(), "launchctl: {}", String::from_utf8_lossy(&out.stderr).trim());
    Ok(())
}

/// Runs `step` until it works, at most `tries` times; the last error if it never does.
fn retry(tries: u32, pause: Duration, mut step: impl FnMut() -> Result<()>) -> Result<()> {
    for _ in 1..tries {
        if step().is_ok() {
            return Ok(());
        }
        std::thread::sleep(pause);
    }
    step()
}

/// (Re)starts the running agent, e.g. so a newly granted permission takes effect.
pub fn restart() -> Result<()> {
    let status = Command::new("launchctl")
        .args(["kickstart", "-k", &format!("{}/{LABEL}", domain())])
        .status()
        .context("launchctl kickstart")?;
    anyhow::ensure!(status.success(), "launchctl kickstart failed");
    Ok(())
}

pub fn stop() {
    let _ = Command::new("launchctl")
        .args(["bootout", &format!("{}/{LABEL}", domain())])
        .stderr(std::process::Stdio::null())
        .status();
}

pub fn uninstall() -> Result<()> {
    stop();
    if plist_path().exists() {
        std::fs::remove_file(plist_path())?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_service_still_closing_is_waited_for() {
        let mut tries = 0;
        let started = retry(10, Duration::ZERO, || {
            tries += 1;
            anyhow::ensure!(tries == 3, "still closing");
            Ok(())
        });
        assert!(started.is_ok());
        assert_eq!(tries, 3, "not started again once it runs");
    }

    #[test]
    fn a_service_that_never_starts_says_why() {
        let mut tries = 0;
        let started = retry(3, Duration::ZERO, || {
            tries += 1;
            anyhow::bail!("refused {tries}")
        });
        assert_eq!(started.unwrap_err().to_string(), "refused 3");
    }
}
