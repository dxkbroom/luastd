use super::*;

pub(super) struct Pipeline {
    stages: Vec<Rc<ChildState>>,
    expose_input: bool,
}

impl Pipeline {
    fn first(&self) -> &Rc<ChildState> {
        &self.stages[0]
    }

    fn last(&self) -> &Rc<ChildState> {
        self.stages
            .last()
            .expect("pipeline has at least two stages")
    }
}

impl UserData for Pipeline {
    fn add_methods<M: UserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("stdin", |_, this, ()| {
            Ok(this.expose_input.then(|| this.first().input()).flatten())
        });
        methods.add_method("stdout", |_, this, ()| {
            let last = this.last();
            Ok(last.output(&last.stdout))
        });
        methods.add_method("lines", |lua, this, ()| {
            let last = this.last();
            last.output(&last.stdout)
                .ok_or_else(|| invalid("stdout is not piped"))?
                .lines(lua)
        });
        methods.add_method("kill", |_, this, ()| {
            for stage in &this.stages {
                stage.kill();
            }
            Ok(())
        });
        methods.add_async_method("wait", |lua, this, ()| async move {
            let stages = this.stages.clone();
            drop(this);
            let exits = cancellable(&lua, async {
                let mut exits = Vec::with_capacity(stages.len());
                for stage in &stages {
                    exits.push(stage.wait().await?);
                }
                Ok::<_, mlua::Error>(exits)
            })
            .await
            .ok_or_else(LuaError::cancelled)??;
            let result = lua.create_table()?;
            result.set("success", exits.iter().all(ExitStatus::success))?;
            result.set(
                "stages",
                lua.create_sequence_from(
                    exits
                        .into_iter()
                        .map(|exit| status(&lua, exit))
                        .collect::<Result<Vec<_>>>()?,
                )?,
            )?;
            Ok(result)
        });
    }
}

pub(super) async fn spawn(
    lua: &Lua,
    perms: &PermissionsContainer,
    commands: Table,
    opts: Option<Table>,
) -> Result<Pipeline> {
    let commands = array(commands)?
        .into_iter()
        .map(|value| match value {
            Value::Table(stage) => argv(stage),
            _ => Err(invalid("expected a stage argv array").into()),
        })
        .collect::<Result<Vec<_>>>()?;
    if commands.len() < 2 {
        return Err(invalid("a pipeline requires at least two stages").into());
    }
    let mut opts = Options::parse(opts, false)?;
    if !matches!(opts.stderr, Stream::Ignore | Stream::Inherit) {
        return Err(invalid("pipeline stderr must be inherit or ignore").into());
    }

    let mut prepared = Vec::with_capacity(commands.len());
    for args in commands {
        let executable = resolve(lua, perms, &args[0], opts.cwd.as_deref()).await?;
        prepared.push(opts.command(lua, executable, &args[1..]));
    }
    opts.authorize_streams(lua, perms).await?;

    let (first, last) = cancellable(lua, async {
        Ok::<_, mlua::Error>((
            opts.stdin.stdio(true).await?,
            opts.stdout.stdio(false).await?,
        ))
    })
    .await
    .ok_or_else(LuaError::cancelled)??;

    for i in 0..prepared.len() - 1 {
        let (read, write) = io::pipe().map_err(|err| io_error("create pipeline pipe", err))?;
        prepared[i].stdout(Stdio::from(write));
        prepared[i + 1].stdin(Stdio::from(read));
    }
    prepared[0].stdin(first);
    prepared
        .last_mut()
        .expect("pipeline has stages")
        .stdout(last);
    for command in &mut prepared {
        command.stderr(if matches!(opts.stderr, Stream::Inherit) {
            Stdio::inherit()
        } else {
            Stdio::null()
        });
    }

    let (owner, token) = scheduler::process_owner(lua)?;
    let mut stages = Vec::with_capacity(prepared.len());
    while let Some(mut command) = prepared.pop() {
        match command.spawn() {
            Ok(child) => stages.push(ChildState::register(&owner, token.child_token(), child)),
            Err(error) => {
                let index = prepared.len() + 1;
                drop(command);
                drop(prepared);
                for child in &stages {
                    child.stop();
                }
                for child in &stages {
                    child.close().await;
                }
                return Err(io_error(&format!("launch pipeline stage {index}"), error)
                    .with("stage", index)
                    .into());
            }
        }
    }
    stages.reverse();
    let pipeline = Pipeline {
        stages,
        expose_input: matches!(opts.stdin, Stream::Pipe),
    };
    start_input(pipeline.first(), opts);
    Ok(pipeline)
}
