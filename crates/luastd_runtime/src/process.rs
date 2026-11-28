//! Permission-checked subprocesses owned by the current Lua scope.

use std::borrow::Cow;
use std::cell::RefCell;
use std::io;
use std::path::{Path, PathBuf};
use std::process::{ExitStatus, Stdio};
use std::rc::Rc;

use deno_permissions::{
    PathQueryDescriptor, PermissionState, PermissionsContainer, RunQueryDescriptor,
};
use luastd::path::PathLua;
use mlua::{Lua, LuaString, Result, Table, UserData, UserDataMethods, Value};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::process::{Child, Command};
use tokio::sync::{Mutex, Notify};
use tokio_util::sync::CancellationToken;

use crate::EffectModule;
use crate::errors::LuaError;
use crate::prompt::{Descriptor, check};
use crate::scheduler::{self, cancellable};

#[cfg(feature = "env")]
use crate::env::EnvOverlay;

mod pipeline;
#[cfg(feature = "process-pty")]
mod terminal;
#[cfg(windows)]
mod windows_pipes;

const MAX_OUTPUT_BYTES: usize = 8 * 1024 * 1024;
const MAX_LINE_BYTES: usize = 1024 * 1024;
const CHUNK_BYTES: usize = 16 * 1024;

/// The `luastd.process` effect module.
pub struct Process;

struct ProcessDescriptor(String);

impl Descriptor for ProcessDescriptor {
    const PERMISSION: &'static str = "run";

    fn target(&self) -> Option<String> {
        Some(self.0.clone())
    }

    fn query(&self, container: &PermissionsContainer) -> PermissionState {
        container
            .query_run(Some(&self.0))
            .unwrap_or(PermissionState::Denied)
    }

    fn request(&self, container: &PermissionsContainer) -> PermissionState {
        container
            .request_run(Some(&self.0))
            .unwrap_or(PermissionState::Denied)
    }

    fn check(&self, container: &PermissionsContainer) -> std::result::Result<(), String> {
        let path = PathQueryDescriptor::new_known_absolute(Cow::Borrowed(Path::new(&self.0)));
        container
            .check_run(&RunQueryDescriptor::Path(path), "luastd.process")
            .map_err(|error| error.to_string())
    }
}

fn invalid(message: impl Into<String>) -> LuaError {
    LuaError::new("InvalidArgument", message)
}

fn io_error(operation: &str, error: impl std::fmt::Display) -> LuaError {
    LuaError::new("ProcessError", format!("{operation}: {error}"))
}

fn table(value: Value, message: &'static str) -> Result<Table> {
    match value {
        Value::Table(table) => Ok(table),
        _ => Err(invalid(message).into()),
    }
}

fn array(table: Table) -> Result<Vec<Value>> {
    let len = table.raw_len();
    let mut values = vec![Value::Nil; len];
    for pair in table.pairs::<usize, Value>() {
        let (index, value) = pair.map_err(|_| invalid("expected a dense array"))?;
        let slot = index.checked_sub(1).and_then(|index| values.get_mut(index));
        *slot.ok_or_else(|| invalid("expected a dense array"))? = value;
    }
    if values.iter().any(Value::is_nil) {
        return Err(invalid("expected a dense array").into());
    }
    Ok(values)
}

fn text(value: Value) -> Result<String> {
    let Value::String(value) = value else {
        return Err(invalid("expected a string").into());
    };
    Ok(value
        .to_str()
        .map_err(|_| invalid("expected a UTF-8 string"))?
        .to_owned())
}

fn path(value: Value) -> Result<PathBuf> {
    match value {
        Value::UserData(value) => Ok(PathBuf::from(
            value
                .borrow::<PathLua>()
                .map_err(|_| invalid("expected a path"))?
                .as_str(),
        )),
        value => text(value).map(PathBuf::from),
    }
}

fn argv(values: Value) -> Result<Vec<String>> {
    let args = array(table(values, "expected an argv array")?)?
        .into_iter()
        .map(text)
        .collect::<Result<Vec<_>>>()?;
    if args.first().is_none_or(String::is_empty) || args.iter().any(|arg| arg.contains('\0')) {
        return Err(
            invalid("expected a nonempty executable and arguments without NUL bytes").into(),
        );
    }
    Ok(args)
}

enum ParentPipe {
    #[cfg(windows)]
    Windows(tokio::net::windows::named_pipe::NamedPipeClient),
}

impl ParentPipe {
    fn reader(self, closed: CancellationToken) -> Reader {
        let _ = closed;
        match self {
            #[cfg(windows)]
            Self::Windows(pipe) => Reader::new(pipe, closed),
        }
    }

    fn writer(self, closed: CancellationToken) -> Writer {
        let _ = closed;
        match self {
            #[cfg(windows)]
            Self::Windows(pipe) => Writer::new(pipe, closed),
        }
    }
}

#[derive(Default)]
struct ParentPipes {
    stdin: Option<ParentPipe>,
    stdout: Option<ParentPipe>,
    stderr: Option<ParentPipe>,
}

#[derive(Clone)]
enum Stream {
    Ignore,
    Inherit,
    Pipe,
    File(PathBuf),
    Bytes(Vec<u8>),
}

impl Stream {
    fn parse(value: Value, default: Self, input: bool) -> Result<Self> {
        Ok(match value {
            Value::Nil => default,
            Value::String(value) => match value.to_str()?.as_ref() {
                "ignore" => Self::Ignore,
                "inherit" => Self::Inherit,
                "pipe" => Self::Pipe,
                _ => return Err(invalid("expected pipe, inherit, or ignore").into()),
            },
            Value::Table(value) => {
                let file = value.raw_get::<Value>("file")?;
                let bytes = value.raw_get::<Value>("bytes")?;
                match (file, bytes) {
                    (Value::Nil, Value::String(bytes)) if input => {
                        Self::Bytes(bytes.as_bytes().to_vec())
                    }
                    (file, Value::Nil) if !file.is_nil() => Self::File(path(file)?),
                    _ => return Err(invalid("expected a file redirect or stdin bytes").into()),
                }
            }
            _ => return Err(invalid("invalid process stream option").into()),
        })
    }

    async fn authorize(
        &mut self,
        lua: &Lua,
        perms: &PermissionsContainer,
        input: bool,
    ) -> Result<()> {
        if let Self::File(path) = self {
            #[cfg(feature = "fs")]
            {
                use deno_permissions::OpenAccessKind;
                let access = if input {
                    check(lua, perms, crate::fs::FsReadDescriptor(path.clone())).await?;
                    OpenAccessKind::Read
                } else {
                    check(lua, perms, crate::fs::FsWriteDescriptor(path.clone())).await?;
                    OpenAccessKind::Write
                };
                *path = perms
                    .check_open(Cow::Borrowed(path), access, Some("luastd.process"))
                    .map_err(|err| LuaError::new("PermissionDenied", err.to_string()))?
                    .into_owned_path();
            }
            #[cfg(not(feature = "fs"))]
            {
                let _ = (lua, perms, input, path);
                return Err(invalid("file redirection requires filesystem support").into());
            }
        }
        Ok(())
    }

    async fn stdio(&self, input: bool) -> Result<(Stdio, Option<ParentPipe>)> {
        #[cfg(windows)]
        if matches!(self, Self::Pipe | Self::Bytes(_)) {
            let (child, parent) =
                windows_pipes::pipe(input).map_err(|err| io_error("create process pipe", err))?;
            return Ok((child, Some(ParentPipe::Windows(parent))));
        }
        let child = match self {
            Self::Ignore => Stdio::null(),
            Self::Inherit => Stdio::inherit(),
            Self::Pipe | Self::Bytes(_) => Stdio::piped(),
            Self::File(path) => {
                let file = if input {
                    tokio::fs::File::open(path).await
                } else {
                    tokio::fs::File::create(path).await
                };
                Stdio::from(
                    file.map_err(|err| io_error("open redirect", err))?
                        .into_std()
                        .await,
                )
            }
        };
        Ok((child, None))
    }
}

struct Options {
    cwd: Option<PathBuf>,
    env: Vec<(String, String)>,
    clear_env: bool,
    stdin: Stream,
    stdout: Stream,
    stderr: Stream,
    limit: usize,
    #[cfg(feature = "process-pty")]
    terminal: Option<terminal::Size>,
}

impl Options {
    fn parse(value: Value, capture: bool) -> Result<Self> {
        let mut options = Self {
            cwd: None,
            env: Vec::new(),
            clear_env: false,
            stdin: Stream::Ignore,
            stdout: Stream::Pipe,
            stderr: if capture {
                Stream::Pipe
            } else {
                Stream::Ignore
            },
            limit: MAX_OUTPUT_BYTES,
            #[cfg(feature = "process-pty")]
            terminal: None,
        };
        if !value.is_nil() {
            let table = table(value, "expected a process options table")?;
            #[cfg(feature = "process-pty")]
            if !table.raw_get::<Value>("terminal")?.is_nil() {
                for stream in ["stdin", "stdout", "stderr"] {
                    if !table.raw_get::<Value>(stream)?.is_nil() {
                        return Err(
                            invalid("terminal cannot be combined with stream options").into()
                        );
                    }
                }
            }
            for pair in table.pairs::<String, Value>() {
                let (key, value) = pair?;
                match key.as_str() {
                    "cwd" => options.cwd = Some(path(value)?),
                    "env" => {
                        let Value::Table(value) = value else {
                            return Err(invalid("expected an environment table").into());
                        };
                        for pair in value.pairs::<Value, Value>() {
                            let (name, value) = pair?;
                            options.env.push((text(name)?, text(value)?));
                        }
                    }
                    "clear_env" => {
                        let Value::Boolean(value) = value else {
                            return Err(invalid("clear_env must be a boolean").into());
                        };
                        options.clear_env = value;
                    }
                    "stdin" => options.stdin = Stream::parse(value, Stream::Ignore, true)?,
                    "stdout" => options.stdout = Stream::parse(value, Stream::Pipe, false)?,
                    "stderr" => options.stderr = Stream::parse(value, options.stderr, false)?,
                    #[cfg(feature = "process-pty")]
                    "terminal" if !capture => {
                        options.terminal = Some(terminal::Size::parse(value)?)
                    }
                    "max_output_bytes" if capture => {
                        options.limit = match value {
                            Value::Integer(value) => usize::try_from(value).ok(),
                            Value::Number(value)
                                if value >= 0.0
                                    && value < usize::MAX as f64
                                    && value.fract() == 0.0 =>
                            {
                                Some(value as usize)
                            }
                            _ => None,
                        }
                        .ok_or_else(|| invalid("max_output_bytes must be a nonnegative integer"))?;
                    }
                    _ => return Err(invalid(format!("unknown process option {key}")).into()),
                }
            }
        }
        if capture && matches!(options.stdin, Stream::Pipe) {
            return Err(invalid("run requires fixed input for a piped stdin").into());
        }
        Ok(options)
    }

    fn command(&self, lua: &Lua, executable: PathBuf, args: &[String]) -> Command {
        let _ = lua;
        let mut command = Command::new(executable);
        command.args(args).kill_on_drop(true);
        if let Some(cwd) = &self.cwd {
            command.current_dir(cwd);
        }
        if self.clear_env {
            command.env_clear();
        } else {
            #[cfg(feature = "env")]
            if let Some(overlay) = lua.app_data_ref::<EnvOverlay>() {
                command.envs(overlay.vars());
            }
        }
        command.envs(self.env.iter().map(|(key, value)| (key, value)));
        command
    }

    async fn authorize_streams(&mut self, lua: &Lua, perms: &PermissionsContainer) -> Result<()> {
        self.stdin.authorize(lua, perms, true).await?;
        self.stdout.authorize(lua, perms, false).await?;
        self.stderr.authorize(lua, perms, false).await
    }
}

async fn resolve(
    lua: &Lua,
    perms: &PermissionsContainer,
    name: &str,
    cwd: Option<&Path>,
) -> Result<PathBuf> {
    let name = name.to_owned();
    let cwd = cwd.map(Path::to_path_buf);
    let executable = cancellable(
        lua,
        tokio::task::spawn_blocking(move || {
            let path = Path::new(&name);
            let executable = if path.is_absolute() {
                path.to_path_buf()
            } else if path.components().count() > 1 || path.file_name().is_none() {
                let cwd = cwd.unwrap_or_default();
                std::path::absolute(cwd.join(path))
                    .map_err(|err| io_error("resolve executable", err))?
            } else {
                which::which_global(path)
                    .map_err(|err| io_error(&format!("resolve {name}"), err))?
            };
            std::path::absolute(executable).map_err(|err| io_error("resolve executable", err))
        }),
    )
    .await
    .ok_or_else(LuaError::cancelled)?
    .map_err(|err| io_error("resolve executable", err))??;
    #[cfg(windows)]
    if executable
        .extension()
        .and_then(|ext| ext.to_str())
        .is_some_and(|ext| ext.eq_ignore_ascii_case("cmd") || ext.eq_ignore_ascii_case("bat"))
    {
        return Err(invalid("batch files require an explicit command interpreter").into());
    }
    // Use the authorization parser's normalization for the actual launch too.
    let executable = PathQueryDescriptor::new_known_absolute(Cow::Owned(executable))
        .into_descriptor()
        .into_path_buf();
    let target = executable
        .to_str()
        .ok_or_else(|| invalid("executable path must be UTF-8"))?;
    check(lua, perms, ProcessDescriptor(target.to_owned())).await?;
    Ok(executable)
}

type Output = Box<dyn AsyncRead + Unpin>;

struct ReaderState {
    pipe: Mutex<Option<BufReader<Output>>>,
    closed: CancellationToken,
}

#[derive(Clone)]
struct Reader {
    state: Rc<ReaderState>,
    _owner: Option<Rc<ChildState>>,
}

impl Reader {
    fn new(pipe: impl AsyncRead + Unpin + 'static, closed: CancellationToken) -> Self {
        Self {
            state: Rc::new(ReaderState {
                pipe: Mutex::new(Some(BufReader::new(Box::new(pipe)))),
                closed,
            }),
            _owner: None,
        }
    }

    async fn consume(&self, mode: ReadMode) -> Result<Option<Vec<u8>>> {
        let mut pipe = self
            .state
            .pipe
            .try_lock()
            .map_err(|_| invalid("process output already has a reader"))?;
        let Some(pipe) = pipe.as_mut() else {
            return Ok(None);
        };
        let result = tokio::select! {
            biased;
            () = self.state.closed.cancelled() => return Ok(None),
            result = mode.read(pipe) => result,
        };
        result.map_err(|error| io_error("read process output", error).into())
    }

    fn lines(&self, lua: &Lua) -> Result<mlua::Function> {
        let reader = self.clone();
        lua.create_async_function(move |lua, ()| {
            let reader = reader.clone();
            async move { reader.read_lua(&lua, ReadMode::Line).await }
        })
    }

    async fn read_lua(&self, lua: &Lua, mode: ReadMode) -> Result<Option<LuaString>> {
        let bytes = cancellable(lua, self.consume(mode))
            .await
            .ok_or_else(LuaError::cancelled)??;
        bytes.map(|bytes| lua.create_string(bytes)).transpose()
    }
}

enum ReadMode {
    Chunk(usize),
    All(usize),
    Line,
}

impl ReadMode {
    async fn read(self, pipe: &mut BufReader<Output>) -> io::Result<Option<Vec<u8>>> {
        let mut bytes = Vec::new();
        match self {
            Self::Chunk(size) => {
                bytes.resize(size.clamp(1, CHUNK_BYTES), 0);
                let count = pipe.read(&mut bytes).await?;
                bytes.truncate(count);
            }
            Self::All(limit) => {
                (&mut *pipe)
                    .take(limit.saturating_add(1) as u64)
                    .read_to_end(&mut bytes)
                    .await?;
                if bytes.len() > limit {
                    return Err(io::Error::other("capture exceeds byte limit"));
                }
                return Ok(Some(bytes));
            }
            Self::Line => {
                (&mut *pipe)
                    .take((MAX_LINE_BYTES + 1) as u64)
                    .read_until(b'\n', &mut bytes)
                    .await?;
                if bytes.len() > MAX_LINE_BYTES {
                    return Err(io::Error::other("line exceeds byte limit"));
                }
                if bytes.last() == Some(&b'\n') {
                    bytes.pop();
                    if bytes.last() == Some(&b'\r') {
                        bytes.pop();
                    }
                    return Ok(Some(bytes));
                }
            }
        }
        Ok((!bytes.is_empty()).then_some(bytes))
    }
}

impl UserData for Reader {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_async_method("read", |lua, this, size: usize| async move {
            let reader = this.clone();
            drop(this);
            if size == 0 {
                return Err(invalid("read size must be positive").into());
            }
            reader.read_lua(&lua, ReadMode::Chunk(size)).await
        });
        methods.add_async_method("read_all", |lua, this, limit: Option<usize>| async move {
            let reader = this.clone();
            drop(this);
            Ok(reader
                .read_lua(&lua, ReadMode::All(limit.unwrap_or(MAX_OUTPUT_BYTES)))
                .await?
                .unwrap_or(lua.create_string("")?))
        });
        methods.add_method("lines", |lua, this, ()| this.lines(lua));
    }
}

struct WriterState {
    pipe: Mutex<Option<Box<dyn AsyncWrite + Unpin>>>,
    closed: CancellationToken,
}

#[derive(Clone)]
struct Writer {
    state: Rc<WriterState>,
    _owner: Option<Rc<ChildState>>,
}

impl Writer {
    fn new(pipe: impl AsyncWrite + Unpin + 'static, closed: CancellationToken) -> Self {
        Self {
            state: Rc::new(WriterState {
                pipe: Mutex::new(Some(Box::new(pipe))),
                closed,
            }),
            _owner: None,
        }
    }

    async fn write(&self, bytes: &[u8]) -> Result<()> {
        let mut pipe = self
            .state
            .pipe
            .try_lock()
            .map_err(|_| invalid("process input already has a writer"))?;
        let pipe = pipe
            .as_mut()
            .ok_or_else(|| io_error("write process input", "closed pipe"))?;
        tokio::select! {
            biased;
            () = self.state.closed.cancelled() => Err(io_error("write process input", "closed pipe").into()),
            result = async { pipe.write_all(bytes).await?; pipe.flush().await } => result.map_err(|err| io_error("write process input", err).into()),
        }
    }

    async fn close(&self) {
        self.state.closed.cancel();
        self.state.pipe.lock().await.take();
    }
}

impl UserData for Writer {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_async_method("write", |lua, this, bytes: LuaString| async move {
            let writer = this.clone();
            drop(this);
            cancellable(&lua, writer.write(&bytes.as_bytes()))
                .await
                .ok_or_else(LuaError::cancelled)?
        });
        methods.add_async_method("close", |_, this, ()| async move {
            let writer = this.clone();
            drop(this);
            writer.close().await;
            Ok(())
        });
    }
}

pub(crate) struct ChildState {
    pid: u32,
    stop: CancellationToken,
    close_pipes: CancellationToken,
    result: RefCell<Option<std::result::Result<ExitStatus, String>>>,
    #[cfg(feature = "process-pty")]
    terminal: Option<terminal::TerminalState>,
    done: Notify,
    stdin: Option<Writer>,
    stdout: Option<Reader>,
    stderr: Option<Reader>,
}

impl ChildState {
    fn new(pid: u32, stop: CancellationToken) -> Self {
        Self {
            pid,
            stop,
            close_pipes: CancellationToken::new(),
            result: RefCell::default(),
            done: Notify::new(),
            stdin: None,
            stdout: None,
            stderr: None,
            #[cfg(feature = "process-pty")]
            terminal: None,
        }
    }

    fn register(
        owner: &scheduler::Node,
        stop: CancellationToken,
        child: Child,
        pipes: ParentPipes,
    ) -> Rc<Self> {
        Self::register_native(owner, stop, child, pipes, |_| {})
    }

    fn register_native(
        owner: &scheduler::Node,
        stop: CancellationToken,
        mut child: Child,
        pipes: ParentPipes,
        configure: impl FnOnce(&mut Self),
    ) -> Rc<Self> {
        let mut state = Self::new(
            child.id().expect("fresh child has a process ID"),
            stop.clone(),
        );
        let close_pipes = &state.close_pipes;
        state.stdin = pipes
            .stdin
            .map(|pipe| pipe.writer(close_pipes.child_token()))
            .or_else(|| {
                child
                    .stdin
                    .take()
                    .map(|pipe| Writer::new(pipe, close_pipes.child_token()))
            });
        state.stdout = pipes
            .stdout
            .map(|pipe| pipe.reader(close_pipes.clone()))
            .or_else(|| {
                child
                    .stdout
                    .take()
                    .map(|pipe| Reader::new(pipe, close_pipes.clone()))
            });
        state.stderr = pipes
            .stderr
            .map(|pipe| pipe.reader(close_pipes.clone()))
            .or_else(|| {
                child
                    .stderr
                    .take()
                    .map(|pipe| Reader::new(pipe, close_pipes.clone()))
            });
        configure(&mut state);
        state.supervise(owner, async move {
            tokio::select! {
                biased;
                value = child.wait() => value,
                () = stop.cancelled() => {
                    let kill = child.start_kill();
                    child.wait().await.and_then(|status| kill.map(|()| status))
                }
            }
        })
    }

    fn supervise(
        self,
        owner: &scheduler::Node,
        wait: impl std::future::Future<Output = io::Result<ExitStatus>> + 'static,
    ) -> Rc<Self> {
        let state = Rc::new(self);
        owner.own_process(&state);
        let supervisor = state.clone();
        tokio::task::spawn_local(async move {
            let result = wait.await;
            *supervisor.result.borrow_mut() = Some(result.map_err(|error| error.to_string()));
            supervisor.done.notify_waiters();
        });
        state
    }

    fn input(self: &Rc<Self>) -> Option<Writer> {
        self.stdin.as_ref().map(|pipe| Writer {
            state: pipe.state.clone(),
            _owner: Some(self.clone()),
        })
    }

    fn output(self: &Rc<Self>, endpoint: &Option<Reader>) -> Option<Reader> {
        endpoint.as_ref().map(|pipe| Reader {
            state: pipe.state.clone(),
            _owner: Some(self.clone()),
        })
    }

    fn kill(&self) {
        self.stop.cancel();
    }

    pub(crate) fn stop(&self) {
        self.close_pipes.cancel();
        #[cfg(feature = "process-pty")]
        if let Some(terminal) = &self.terminal {
            terminal.closed.cancel();
        }
        self.kill();
    }

    pub(crate) async fn close(&self) {
        if let Some(input) = &self.stdin {
            input.close().await;
        }
        for output in [&self.stdout, &self.stderr].into_iter().flatten() {
            output.state.pipe.lock().await.take();
        }
        let _ = self.wait().await;
        #[cfg(feature = "process-pty")]
        if let Some(terminal) = &self.terminal {
            terminal.close().await;
        }
    }

    async fn wait(&self) -> Result<ExitStatus> {
        loop {
            let ready = self.done.notified();
            if let Some(result) = self.result.borrow().as_ref() {
                return result
                    .as_ref()
                    .copied()
                    .map_err(|error| io_error("wait", error).into());
            }
            ready.await;
        }
    }
}

fn status(lua: &Lua, status: ExitStatus) -> Result<Table> {
    let result = lua.create_table()?;
    result.set("success", status.success())?;
    result.set("code", status.code())?;
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        result.set("signal", status.signal())?;
    }
    Ok(result)
}

struct ProcessHandle {
    state: Rc<ChildState>,
    expose_input: bool,
}

impl UserData for ProcessHandle {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("pid", |_, this, ()| Ok(this.state.pid));
        methods.add_method("kill", |_, this, ()| {
            this.state.kill();
            Ok(())
        });
        methods.add_async_method("wait", |lua, this, ()| async move {
            let child = this.state.clone();
            drop(this);
            status(
                &lua,
                cancellable(&lua, child.wait())
                    .await
                    .ok_or_else(LuaError::cancelled)??,
            )
        });
        #[cfg(feature = "process-pty")]
        methods.add_method("terminal", |_, this, ()| {
            Ok(this
                .state
                .terminal
                .as_ref()
                .map(|_| terminal::Terminal(this.state.clone())))
        });
        methods.add_method("stdin", |_, this, ()| {
            Ok(this.expose_input.then(|| this.state.input()).flatten())
        });
        methods.add_method("stdout", |_, this, ()| {
            Ok(this.state.output(&this.state.stdout))
        });
        methods.add_method("stderr", |_, this, ()| {
            Ok(this.state.output(&this.state.stderr))
        });
        methods.add_method("lines", |lua, this, ()| {
            this.state
                .output(&this.state.stdout)
                .ok_or_else(|| invalid("stdout is not piped"))?
                .lines(lua)
        });
    }
}

async fn spawn(
    lua: &Lua,
    perms: &PermissionsContainer,
    args: Vec<String>,
    opts: &mut Options,
) -> Result<Rc<ChildState>> {
    let executable = resolve(lua, perms, &args[0], opts.cwd.as_deref()).await?;
    #[cfg(feature = "process-pty")]
    if let Some(size) = opts.terminal {
        return terminal::spawn(lua, executable, &args[1..], opts, size).await;
    }
    opts.authorize_streams(lua, perms).await?;
    let mut command = opts.command(lua, executable, &args[1..]);
    let ((stdin, input), (stdout, output), (stderr, errors)) = cancellable(lua, async {
        Ok::<_, mlua::Error>((
            opts.stdin.stdio(true).await?,
            opts.stdout.stdio(false).await?,
            opts.stderr.stdio(false).await?,
        ))
    })
    .await
    .ok_or_else(LuaError::cancelled)??;
    command.stdin(stdin).stdout(stdout).stderr(stderr);
    let (owner, token) = scheduler::process_owner(lua)?;
    let child = command.spawn().map_err(|err| io_error("spawn", err))?;
    Ok(ChildState::register(
        &owner,
        token,
        child,
        ParentPipes {
            stdin: input,
            stdout: output,
            stderr: errors,
        },
    ))
}

async fn send_input(child: &ChildState, options: &Options) -> Result<()> {
    if let (Some(pipe), Stream::Bytes(bytes)) = (&child.stdin, &options.stdin) {
        send_bytes(pipe, bytes).await?;
    }
    Ok(())
}

async fn send_bytes(pipe: &Writer, bytes: &[u8]) -> Result<()> {
    let result = pipe.write(bytes).await;
    pipe.close().await;
    result
}

fn start_input(child: &ChildState, options: Options) {
    if let (Some(pipe), Stream::Bytes(bytes)) = (child.stdin.clone(), options.stdin) {
        tokio::task::spawn_local(async move {
            let _ = send_bytes(&pipe, &bytes).await;
        });
    }
}

async fn capture(reader: Option<&Reader>, limit: usize) -> Result<Option<Vec<u8>>> {
    match reader {
        Some(reader) => reader.consume(ReadMode::All(limit)).await,
        None => Ok(None),
    }
}

async fn run(lua: &Lua, perms: &PermissionsContainer, args: Value, opts: Value) -> Result<Table> {
    let args = argv(args)?;
    let mut opts = Options::parse(opts, true)?;
    let child = spawn(lua, perms, args, &mut opts).await?;
    let outcome = cancellable(lua, async {
        tokio::try_join!(
            child.wait(),
            capture(child.stdout.as_ref(), opts.limit),
            capture(child.stderr.as_ref(), opts.limit),
            send_input(&child, &opts),
        )
    })
    .await
    .ok_or_else(|| mlua::Error::from(LuaError::cancelled()))
    .and_then(|result| result);
    let (exit, stdout, stderr, ()) = match outcome {
        Ok(result) => result,
        Err(error) => {
            child.stop();
            child.close().await;
            return Err(error);
        }
    };
    let result = lua.create_table()?;
    result.set("status", status(lua, exit)?)?;
    result.set(
        "stdout",
        stdout.map(|bytes| lua.create_string(bytes)).transpose()?,
    )?;
    result.set(
        "stderr",
        stderr.map(|bytes| lua.create_string(bytes)).transpose()?,
    )?;
    Ok(result)
}

impl EffectModule for Process {
    const NAME: &'static str = "luastd.process";

    fn create(lua: &Lua, permissions: &PermissionsContainer) -> Result<Table> {
        let module = lua.create_table()?;
        let perms = permissions.clone();
        module.set(
            "spawn",
            lua.create_async_function(move |lua, (args, opts): (Value, Value)| {
                let perms = perms.clone();
                async move {
                    let mut opts = Options::parse(opts, false)?;
                    let state = spawn(&lua, &perms, argv(args)?, &mut opts).await?;
                    let expose_input = matches!(opts.stdin, Stream::Pipe);
                    start_input(&state, opts);
                    Ok(ProcessHandle {
                        state,
                        expose_input,
                    })
                }
            })?,
        )?;
        let perms = permissions.clone();
        module.set(
            "run",
            lua.create_async_function(move |lua, (args, opts): (Value, Value)| {
                let perms = perms.clone();
                async move { run(&lua, &perms, args, opts).await }
            })?,
        )?;
        let perms = permissions.clone();
        module.set(
            "try_run",
            lua.create_async_function(move |lua, (args, opts): (Value, Value)| {
                let perms = perms.clone();
                async move {
                    match run(&lua, &perms, args, opts).await {
                        Ok(result) => Ok((true, result)),
                        Err(error) => {
                            let structured = LuaError::find(&error);
                            if structured.is_some_and(|error| error.kind() == "Cancelled") {
                                return Err(error);
                            }
                            let table = match structured {
                                Some(error) => error.table(&lua)?,
                                None => io_error("run", error).table(&lua)?,
                            };
                            Ok((false, table))
                        }
                    }
                }
            })?,
        )?;
        let perms = permissions.clone();
        module.set(
            "pipeline",
            lua.create_async_function(move |lua, (commands, opts): (Value, Value)| {
                let perms = perms.clone();
                async move { pipeline::spawn(&lua, &perms, commands, opts).await }
            })?,
        )?;
        Ok(module)
    }
}
