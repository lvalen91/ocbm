//! Subprocess output and status on daemons that auto-reap children.

use std::io::Read;
use std::os::unix::io::AsRawFd;
use std::path::Path;
use std::time::{Duration, Instant};

pub fn run_bounded(
    path: &Path,
    args: &[&str],
    max_len: usize,
    timeout: Duration,
) -> Option<Vec<u8>> {
    use std::os::unix::process::CommandExt;
    use std::process::{Command, Stdio};

    // ocbmd ignores SIGCHLD, so it cannot collect exit status itself. The wrapper writes a
    // success byte after the signer exits successfully. Arguments are passed positionally.
    let mut command = Command::new("/bin/sh");
    command
        .args([
            "-c",
            r#"if "$@"; then printf '\001'; else printf '\000'; fi"#,
            "ocbm-mfi",
        ])
        .arg(path)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .process_group(0);
    unsafe {
        // Give the wrapper its own waitable children even when ocbmd auto-reaps its own.
        command.pre_exec(|| {
            if libc::signal(libc::SIGCHLD, libc::SIG_DFL) == libc::SIG_ERR {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = command.spawn().ok()?;
    let result = (|| {
        let mut pipe = child.stdout.take()?;
        let deadline = Instant::now() + timeout;
        let mut output = Vec::new();
        let mut buf = [0; 512];
        loop {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return None;
            }
            let mut fd = libc::pollfd {
                fd: pipe.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            };
            let ready = unsafe { libc::poll(&mut fd, 1, remaining.as_millis().max(1) as _) };
            if ready < 0
                && std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted
            {
                continue;
            }
            if ready <= 0 {
                return None;
            }
            let n = pipe.read(&mut buf).ok()?;
            if n == 0 {
                break;
            }
            output.extend_from_slice(&buf[..n]);
            if output.len() > max_len + 1 {
                return None;
            }
        }
        if output.pop() != Some(1) {
            return None;
        }
        Some(output)
    })();
    if result.is_none() {
        let group_killed = libc::pid_t::try_from(child.id())
            .ok()
            .filter(|&pid| pid > 1)
            .is_some_and(|pid| unsafe { libc::kill(-pid, libc::SIGKILL) == 0 });
        if !group_killed {
            let _ = child.kill();
        }
    }
    let _ = child.wait(); // ECHILD is expected when running inside ocbmd.
    result
}
