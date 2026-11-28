use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::BorrowedFd;

use rustix::fs::{OFlags, fcntl_getfl, fcntl_setfl};
use rustix::termios::{Winsize, tcsetwinsize};
use tokio::io::unix::AsyncFd;

use super::*;

impl Size {
    fn winsize(self) -> Winsize {
        Winsize {
            ws_row: self.rows,
            ws_col: self.cols,
            ws_xpixel: 0,
            ws_ypixel: 0,
        }
    }
}

pub(super) struct TerminalIo(AsyncFd<File>);

impl TerminalIo {
    pub(super) async fn read(&self, size: usize) -> io::Result<Option<Vec<u8>>> {
        let mut bytes = vec![0; size];
        loop {
            let mut ready = self.0.readable().await?;
            match ready.try_io(|fd| fd.get_ref().read(&mut bytes)) {
                Ok(Ok(0)) => return Ok(None),
                Ok(Ok(n)) => {
                    bytes.truncate(n);
                    return Ok(Some(bytes));
                }
                // Linux reports EIO after the last slave descriptor closes.
                Ok(Err(error))
                    if error.raw_os_error() == Some(rustix::io::Errno::IO.raw_os_error()) =>
                {
                    return Ok(None);
                }
                Ok(Err(error)) => return Err(error),
                Err(_) => continue,
            }
        }
    }

    pub(super) async fn write(&self, mut bytes: &[u8]) -> io::Result<()> {
        while !bytes.is_empty() {
            let mut ready = self.0.writable().await?;
            match ready.try_io(|fd| fd.get_ref().write(bytes)) {
                Ok(Ok(0)) => return Err(io::ErrorKind::WriteZero.into()),
                Ok(Ok(n)) => bytes = &bytes[n..],
                Ok(Err(error)) => return Err(error),
                Err(_) => continue,
            }
        }
        Ok(())
    }

    pub(super) async fn resize(&self, size: Size) -> io::Result<()> {
        tcsetwinsize(self.0.get_ref(), size.winsize())?;
        Ok(())
    }

    pub(super) async fn close(&self) {
        // The last local reference releases the nonblocking master fd.
    }
}

#[allow(unsafe_code)]
fn register_controller(controller: File) -> Result<TerminalIo> {
    // SAFETY: File owns the fd and AsyncFd keeps it alive until deregistration.
    let fd = unsafe { AsyncFd::register(controller) };
    fd.map(TerminalIo)
        .map_err(|err| io_error("register terminal", err).into())
}

#[allow(unsafe_code)]
fn attach_terminal(command: &mut Command) {
    // SAFETY: pre_exec runs after the slave has been duped onto fd 0. The
    // callback only makes the two async-signal-safe syscalls below.
    unsafe {
        command.pre_exec(|| {
            rustix::process::setsid()?;
            rustix::process::ioctl_tiocsctty(BorrowedFd::borrow_raw(0))?;
            Ok(())
        });
    }
}

pub(in crate::process) async fn spawn(
    lua: &Lua,
    executable: PathBuf,
    args: &[String],
    opts: &Options,
    size: Size,
) -> Result<Rc<ChildState>> {
    let pty = cancellable(
        lua,
        tokio::task::spawn_blocking(move || {
            let pty = rustix_openpty::openpty(None, Some(&size.winsize()))?;
            fcntl_setfl(
                &pty.controller,
                fcntl_getfl(&pty.controller)? | OFlags::NONBLOCK,
            )?;
            Ok::<_, io::Error>(pty)
        }),
    )
    .await
    .ok_or_else(LuaError::cancelled)?
    .map_err(|err| io_error("open terminal", err))?
    .map_err(|err| io_error("open terminal", err))?;
    let terminal = TerminalState::new(register_controller(File::from(pty.controller))?);
    let slave = || {
        pty.user
            .try_clone()
            .map(Stdio::from)
            .map_err(|err| io_error("attach terminal", err))
    };
    let mut command = opts.command(lua, executable, args);
    command
        .stdin(slave()?)
        .stdout(slave()?)
        .stderr(Stdio::from(pty.user));
    attach_terminal(&mut command);
    let (owner, token) = scheduler::process_owner(lua)?;
    let child = command
        .spawn()
        .map_err(|err| io_error("spawn terminal child", err))?;
    Ok(ChildState::register_native(
        &owner,
        token,
        child,
        ParentPipes::default(),
        |state| state.terminal = Some(terminal),
    ))
}
