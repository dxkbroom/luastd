use std::io::{Read, Write};
use std::os::windows::process::ExitStatusExt;
use std::sync::{Arc, Mutex as BlockingMutex};
use std::thread;
use std::time::Duration;

use portable_pty::{CommandBuilder, MasterPty, PtySize, native_pty_system};
use tokio::sync::{mpsc, oneshot};

use super::*;

type Master = Arc<BlockingMutex<Option<Box<dyn MasterPty + Send>>>>;

struct ReadPipe {
    chunks: mpsc::Receiver<io::Result<Vec<u8>>>,
    pending: Vec<u8>,
}

struct WriteRequest {
    bytes: Vec<u8>,
    done: oneshot::Sender<io::Result<()>>,
}

pub(super) struct TerminalIo {
    master: Master,
    output: Mutex<ReadPipe>,
    input: mpsc::Sender<WriteRequest>,
    closing: std::cell::Cell<bool>,
}

impl Size {
    fn pty_size(self) -> PtySize {
        PtySize {
            rows: self.rows,
            cols: self.cols,
            pixel_width: 0,
            pixel_height: 0,
        }
    }
}

impl TerminalIo {
    fn new(master: Box<dyn MasterPty + Send>) -> std::result::Result<Self, LuaError> {
        let mut reader = master
            .try_clone_reader()
            .map_err(|err| io_error("open terminal output", err))?;
        let mut writer = master
            .take_writer()
            .map_err(|err| io_error("open terminal input", err))?;
        // portable-pty requests cursor inheritance when it creates ConPTY.
        // Seed a cursor report before starting the child or accepting user input.
        writer
            .write_all(b"\x1b[1;1R")
            .map_err(|err| io_error("initialize terminal cursor", err))?;
        let (output, chunks) = mpsc::channel(1);
        let (input, mut requests) = mpsc::channel::<WriteRequest>(1);

        thread::Builder::new()
            .name("luastd-conpty-output".into())
            .spawn(move || {
                let mut buffer = [0; CHUNK_BYTES];
                let mut discard = false;
                let mut cursor_query = Some(Vec::new());
                loop {
                    match reader.read(&mut buffer) {
                        Ok(0) => break,
                        Ok(n) => {
                            if discard {
                                continue;
                            }
                            let bytes = if let Some(mut pending) = cursor_query.take() {
                                const QUERY: &[u8] = b"\x1b[6n";
                                pending.extend_from_slice(&buffer[..n]);
                                if pending.len() < QUERY.len() && QUERY.starts_with(&pending) {
                                    cursor_query = Some(pending);
                                    continue;
                                }
                                if pending.starts_with(QUERY) {
                                    pending.drain(..QUERY.len());
                                }
                                pending
                            } else {
                                buffer[..n].to_vec()
                            };
                            // Keep draining when Lua closes its side so that
                            // older ConPTY implementations can finish closing.
                            if !bytes.is_empty() && output.blocking_send(Ok(bytes)).is_err() {
                                discard = true;
                            }
                        }
                        Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                        Err(err) => {
                            if err.kind() != io::ErrorKind::BrokenPipe && !discard {
                                let _ = output.blocking_send(Err(err));
                            }
                            break;
                        }
                    }
                }
            })
            .map_err(|err| io_error("start terminal output worker", err))?;

        thread::Builder::new()
            .name("luastd-conpty-input".into())
            .spawn(move || {
                while let Some(request) = requests.blocking_recv() {
                    let result = writer.write_all(&request.bytes);
                    let _ = request.done.send(result);
                }
            })
            .map_err(|err| io_error("start terminal input worker", err))?;

        Ok(Self {
            master: Arc::new(BlockingMutex::new(Some(master))),
            output: Mutex::new(ReadPipe {
                chunks,
                pending: Vec::new(),
            }),
            input,
            closing: std::cell::Cell::new(false),
        })
    }

    pub(super) async fn read(&self, size: usize) -> io::Result<Option<Vec<u8>>> {
        let mut output = self.output.lock().await;
        if output.pending.is_empty() {
            let Some(bytes) = output.chunks.recv().await else {
                return Ok(None);
            };
            output.pending = bytes?;
        }
        let split = size.min(output.pending.len());
        let rest = output.pending.split_off(split);
        Ok(Some(std::mem::replace(&mut output.pending, rest)))
    }

    pub(super) async fn write(&self, bytes: &[u8]) -> io::Result<()> {
        for bytes in bytes.chunks(CHUNK_BYTES) {
            let (done, result) = oneshot::channel();
            self.input
                .send(WriteRequest {
                    bytes: bytes.to_vec(),
                    done,
                })
                .await
                .map_err(|_| io::ErrorKind::BrokenPipe)?;
            result.await.map_err(|_| io::ErrorKind::BrokenPipe)??;
        }
        Ok(())
    }

    pub(super) async fn resize(&self, size: Size) -> io::Result<()> {
        let master = self.master.clone();
        tokio::task::spawn_blocking(move || {
            let master = master
                .lock()
                .map_err(|_| io::Error::other("terminal controller lock is poisoned"))?;
            let master = master.as_ref().ok_or(io::ErrorKind::BrokenPipe)?;
            master.resize(size.pty_size()).map_err(io::Error::other)
        })
        .await
        .map_err(io::Error::other)?
    }

    pub(super) async fn close(&self) {
        self.output.lock().await.chunks.close();
        self.closing.set(true);
        let master = self.master.clone();
        let _ = tokio::task::spawn_blocking(move || release_master(master)).await;
    }
}

fn release_master(master: Master) {
    if let Ok(mut inner) = master.lock() {
        inner.take();
    }
}

impl Drop for TerminalIo {
    fn drop(&mut self) {
        if !self.closing.get() {
            self.output.get_mut().chunks.close();
            let master = self.master.clone();
            thread::spawn(move || release_master(master));
        }
    }
}

fn reap(
    mut child: Box<dyn portable_pty::Child + Send + Sync>,
    stop: CancellationToken,
) -> io::Result<ExitStatus> {
    loop {
        if let Some(exit) = child.try_wait()? {
            return Ok(ExitStatus::from_raw(exit.exit_code()));
        }
        if stop.is_cancelled() {
            if let Err(error) = child.kill() {
                return child
                    .try_wait()?
                    .map(|exit| ExitStatus::from_raw(exit.exit_code()))
                    .ok_or(error);
            }
            return child
                .wait()
                .map(|exit| ExitStatus::from_raw(exit.exit_code()));
        }
        thread::sleep(Duration::from_millis(10));
    }
}

pub(in crate::process) async fn spawn(
    lua: &Lua,
    executable: PathBuf,
    args: &[String],
    opts: &Options,
    size: Size,
) -> Result<Rc<ChildState>> {
    let mut command = CommandBuilder::new(executable.into_os_string());
    command.args(args);
    if let Some(cwd) = &opts.cwd {
        command.cwd(cwd);
    }
    if opts.clear_env {
        command.env_clear();
    } else {
        #[cfg(feature = "env")]
        if let Some(overlay) = lua.app_data_ref::<EnvOverlay>() {
            for (key, value) in overlay.vars() {
                command.env(key, value);
            }
        }
    }
    for (key, value) in &opts.env {
        command.env(key, value);
    }

    let (owner, stop) = scheduler::process_owner(lua)?;
    let worker_stop = stop.clone();
    // Wait for the outcome even if cancellation arrives during launch, so a
    // successfully started child is always registered and reaped.
    let (io, child) = tokio::task::spawn_blocking(move || {
        let pair = native_pty_system()
            .openpty(size.pty_size())
            .map_err(|err| io_error("open terminal", err))?;
        let io = TerminalIo::new(pair.master)?;
        if worker_stop.is_cancelled() {
            return Err(LuaError::cancelled());
        }
        let child = pair
            .slave
            .spawn_command(command)
            .map_err(|err| io_error("spawn terminal child", err))?;
        Ok::<_, LuaError>((io, child))
    })
    .await
    .map_err(|err| io_error("spawn terminal child", err))??;
    let pid = child.process_id().expect("ConPTY child has a process ID");
    let mut state = ChildState::new(pid, stop.clone());
    state.terminal = Some(TerminalState::new(io));
    let state = state.supervise(&owner, async move {
        tokio::task::spawn_blocking(move || reap(child, stop))
            .await
            .map_err(io::Error::other)?
    });
    if state.stop.is_cancelled() {
        state.stop();
        state.close().await;
        return Err(LuaError::cancelled().into());
    }
    Ok(state)
}
