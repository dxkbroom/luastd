use super::*;

#[cfg(unix)]
#[path = "terminal/unix.rs"]
mod platform;
#[cfg(windows)]
#[path = "terminal/windows.rs"]
mod platform;

#[derive(Clone, Copy)]
pub(super) struct Size {
    cols: u16,
    rows: u16,
}

impl Size {
    fn new(cols: u16, rows: u16) -> Result<Self> {
        if cols == 0 || rows == 0 || cols > i16::MAX as u16 || rows > i16::MAX as u16 {
            return Err(invalid("terminal dimensions must be between 1 and 32767").into());
        }
        Ok(Self { cols, rows })
    }

    pub(super) fn parse(value: Value) -> Result<Self> {
        let Value::Table(table) = value else {
            return Err(invalid("expected a terminal options table").into());
        };
        let mut cols = 80;
        let mut rows = 24;
        for pair in table.pairs::<String, u16>() {
            let (key, value) = pair?;
            match key.as_str() {
                "cols" => cols = value,
                "rows" => rows = value,
                _ => return Err(invalid(format!("unknown terminal option {key}")).into()),
            }
        }
        Self::new(cols, rows)
    }
}

pub(super) use platform::spawn;

pub(super) struct TerminalState {
    io: RefCell<Option<Rc<platform::TerminalIo>>>,
    pub(super) closed: CancellationToken,
    reading: Mutex<()>,
    writing: Mutex<()>,
}

impl TerminalState {
    fn new(io: platform::TerminalIo) -> Self {
        Self {
            io: RefCell::new(Some(Rc::new(io))),
            closed: CancellationToken::new(),
            reading: Mutex::new(()),
            writing: Mutex::new(()),
        }
    }

    pub(super) async fn close(&self) {
        self.closed.cancel();
        let io = self.io.borrow_mut().take();
        if let Some(io) = io {
            io.close().await;
        }
    }

    fn endpoint(&self) -> Result<Rc<platform::TerminalIo>> {
        self.io
            .borrow()
            .clone()
            .ok_or_else(|| io_error("terminal", "closed").into())
    }

    async fn read(&self, size: usize) -> Result<Option<Vec<u8>>> {
        let _reading = self
            .reading
            .try_lock()
            .map_err(|_| invalid("terminal already has a reader"))?;
        let Some(io) = self.io.borrow().clone() else {
            return Ok(None);
        };
        tokio::select! {
            biased;
            () = self.closed.cancelled() => Ok(None),
            value = io.read(size) => value.map_err(|err| io_error("read terminal", err).into()),
        }
    }

    async fn write(&self, bytes: &[u8]) -> Result<()> {
        let _writing = self
            .writing
            .try_lock()
            .map_err(|_| invalid("terminal already has a writer"))?;
        let io = self.endpoint()?;
        tokio::select! {
            biased;
            () = self.closed.cancelled() => Err(io_error("write terminal", "closed").into()),
            value = io.write(bytes) => value.map_err(|err| io_error("write terminal", err).into()),
        }
    }
}

pub(super) struct Terminal(pub(super) Rc<ChildState>);

impl UserData for Terminal {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_async_method("read", |lua, this, size: usize| async move {
            let child = this.0.clone();
            drop(this);
            if size == 0 {
                return Err(invalid("read size must be positive").into());
            }
            let terminal = child
                .terminal
                .as_ref()
                .expect("terminal handle has terminal state");
            let bytes = cancellable(&lua, terminal.read(size.min(CHUNK_BYTES)))
                .await
                .ok_or_else(LuaError::cancelled)??;
            bytes.map(|bytes| lua.create_string(bytes)).transpose()
        });
        methods.add_async_method("write", |lua, this, bytes: LuaString| async move {
            let child = this.0.clone();
            drop(this);
            let terminal = child
                .terminal
                .as_ref()
                .expect("terminal handle has terminal state");
            cancellable(&lua, terminal.write(&bytes.as_bytes()))
                .await
                .ok_or_else(LuaError::cancelled)?
        });
        methods.add_async_method("resize", |lua, this, (cols, rows): (u16, u16)| async move {
            let child = this.0.clone();
            drop(this);
            let terminal = child
                .terminal
                .as_ref()
                .expect("terminal handle has terminal state");
            let size = Size::new(cols, rows)?;
            let io = terminal.endpoint()?;
            cancellable(&lua, io.resize(size))
                .await
                .ok_or_else(LuaError::cancelled)?
                .map_err(|err| io_error("resize terminal", err).into())
        });
        methods.add_async_method("close", |_, this, ()| async move {
            let child = this.0.clone();
            drop(this);
            child.stop();
            child.close().await;
            Ok(())
        });
    }
}
