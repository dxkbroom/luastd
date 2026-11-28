//! The integration test also serves as its own subprocess fixture.

mod common;

use std::cell::Cell;
use std::future::{Future, pending};
use std::io::{self, BufRead, IsTerminal, Read, Write};
use std::path::Path;
use std::pin::Pin;
use std::process::Command;
use std::rc::Rc;

use luastd_runtime::deno_permissions::PermissionsOptions;
use luastd_runtime::{Process, PromptDecision, PromptRequest, Prompter, Runtime, permissions};

fn main() {
    let mut args = std::env::args().skip(1);
    match args.next().as_deref() {
        Some("--fixture") => {
            std::process::exit(fixture(args.next().as_deref().unwrap_or_default(), args).unwrap())
        }
        Some("--isolated-tests") => isolated_tests(),
        Some("--smoke") => smoke(Path::new(&args.next().expect("repository path"))),
        Some("--resolution-test") => resolution_test(Path::new(&args.next().unwrap())),
        _ => {
            let executable = std::env::current_exe().unwrap();
            assert!(
                Command::new(&executable)
                    .arg("--isolated-tests")
                    .env("PATH", "")
                    .status()
                    .unwrap()
                    .success()
            );
            let shadow = tempfile::tempdir().unwrap();
            std::fs::write(
                shadow.path().join(executable.file_name().unwrap()),
                b"shadow executable",
            )
            .unwrap();
            assert!(
                Command::new(&executable)
                    .arg("--resolution-test")
                    .arg(shadow.path())
                    .env("PATH", executable.parent().unwrap())
                    .status()
                    .unwrap()
                    .success()
            );
        }
    }
}

fn smoke(repo: &Path) {
    let directory = tempfile::tempdir().unwrap();
    let rt = runtime(permissions::allow_all());
    install_fixture(&rt, &std::env::current_exe().unwrap(), directory.path());
    rt.lua()
        .globals()
        .set("SMOKE_REPO", repo.to_str().unwrap())
        .unwrap();
    evaluate(
        &rt,
        r#"
        local fixture = require("process_fixture")
        local process = require("luastd.process")
        local async = require("luastd.async")
        async.with_timeout(10000, function ()
            local log = process.pipeline({
                { "grit", "--json", "log", "-n", "2" },
                { "jq", "-r", ".commits[].oid" },
            }, { cwd = SMOKE_REPO, stderr = "inherit" })
            local history = assert(log:stdout()):read_all()
            assert(log:wait().success and history:find("%x+"))

            local matches = process.spawn({
                "rg", "--line-buffered", "--no-heading", "--", "process.pipeline", "docs/process.md",
            }, { cwd = SMOKE_REPO, stderr = "inherit" })
            local count = 0
            for _ in matches:lines() do count = count + 1 end
            assert(count > 0 and matches:wait().success)

            local tar = process.spawn({ "tar", "-cf", "-", "--", "docs" }, {
                cwd = SMOKE_REPO, stdout = { file = fixture.redirect }, stderr = "inherit",
            })
            assert(tar:wait().success)
            local archive = process.run({ "tar", "-tf", fixture.redirect })
            assert(archive.status.success and archive.stdout:find("docs/process.md", 1, true))
        end)
    "#,
    );
    eprintln!("process smoke checks passed (grit, jq, rg, tar)");
}

fn isolated_tests() {
    let executable = std::env::current_exe().unwrap();
    let directory = tempfile::tempdir().unwrap();
    let bad_executable = directory.path().join("invalid.exe");
    std::fs::write(&bad_executable, b"not an executable").unwrap();
    let rt = runtime(permissions::allow_all());
    install_fixture(&rt, &executable, directory.path());
    common::run_spec(
        &rt,
        "luastd_process_spec.lua",
        include_str!("lua/luastd_process_spec.lua"),
    );

    let rt = runtime(permissions::deny_all());
    install_fixture(&rt, &executable, directory.path());
    evaluate(
        &rt,
        r#"
        local fixture = require("process_fixture")
        local process = require("luastd.process")
        local ok, err = process.try_run({ fixture.exe, "--fixture", "echo" })
        assert(not ok and err.kind == "PermissionDenied", tostring(err))
    "#,
    );
    test_prompts(&executable, directory.path());
    test_inherited_pipe(&executable, directory.path());
    #[cfg(feature = "fs")]
    test_denied_redirect(&executable, directory.path());
}

fn restricted_to(executable: &Path) -> PermissionsOptions {
    PermissionsOptions {
        allow_run: Some(vec![executable.to_str().unwrap().into()]),
        ..Default::default()
    }
}

fn resolution_test(shadow: &Path) {
    let executable = std::env::current_exe().unwrap();
    let rt = runtime(permissions::from_options(&restricted_to(&executable)).unwrap());
    install_fixture(&rt, &executable, shadow);
    evaluate(
        &rt,
        r#"
        local fixture = require("process_fixture")
        local process = require("luastd.process")
        local result = process.run({ fixture.name, "--fixture", "exit", "23" }, {
            env = { PATH = fixture.directory },
        })
        assert(result.status.code == 23)
        local ok, err = process.try_run({ "./" .. fixture.name }, { cwd = fixture.directory })
        assert(not ok and err.kind == "PermissionDenied", tostring(err))
    "#,
    );
}

#[derive(Clone)]
struct TestPrompt {
    requests: Rc<Cell<usize>>,
    answer: Option<PromptDecision>,
}

impl Prompter for TestPrompt {
    fn prompt(&self, request: PromptRequest) -> Pin<Box<dyn Future<Output = PromptDecision>>> {
        assert_eq!(request.permission, "run");
        self.requests.set(self.requests.get() + 1);
        match self.answer {
            Some(answer) => Box::pin(async move {
                tokio::task::yield_now().await;
                answer
            }),
            None => Box::pin(pending()),
        }
    }
}

fn test_prompts(executable: &Path, directory: &Path) {
    let opts = PermissionsOptions {
        prompt: true,
        ..Default::default()
    };
    let requests = Rc::new(Cell::new(0));
    for answer in [Some(PromptDecision::Allow), None] {
        let rt = Runtime::builder()
            .permissions(permissions::from_options(&opts).unwrap())
            .prompter(TestPrompt {
                requests: requests.clone(),
                answer,
            })
            .effect::<Process>()
            .build()
            .unwrap();
        install_fixture(&rt, executable, directory);
        if answer.is_some() {
            evaluate(
                &rt,
                r#"
                local fixture = require("process_fixture")
                local process = require("luastd.process")
                for _ = 1, 2 do
                    assert(process.run({ fixture.exe, "--fixture", "exit", "0" }).status.success)
                end
            "#,
            );
        } else {
            evaluate(
                &rt,
                r#"
                local fixture = require("process_fixture")
                local process = require("luastd.process")
                local async = require("luastd.async")
                local ok, err = pcall(async.with_timeout, 300, function ()
                    return process.try_run({ fixture.exe, "--fixture", "touch", fixture.marker })
                end)
                assert(not ok and err.kind == "Timeout", tostring(err))
            "#,
            );
            assert!(!directory.join("marker").exists());
        }
    }
    assert_eq!(requests.get(), 2);
}

#[cfg(feature = "fs")]
fn test_denied_redirect(executable: &Path, directory: &Path) {
    let output = directory.join("redirect.bin");
    std::fs::write(&output, b"keep").unwrap();
    let rt = runtime(permissions::from_options(&restricted_to(executable)).unwrap());
    install_fixture(&rt, executable, directory);
    evaluate(
        &rt,
        r#"
        local fixture = require("process_fixture")
        local process = require("luastd.process")
        local ok, err = process.try_run({ fixture.exe, "--fixture", "touch", fixture.marker }, {
            stdout = { file = fixture.redirect },
        })
        assert(not ok and err.kind == "PermissionDenied", tostring(err))
    "#,
    );
    assert_eq!(std::fs::read(output).unwrap(), b"keep");
    assert!(!directory.join("marker").exists());
}

fn test_inherited_pipe(executable: &Path, directory: &Path) {
    let release = directory.join("release");
    let finished = directory.join("finished");
    let rt = runtime(permissions::allow_all());
    install_fixture(&rt, executable, directory);
    evaluate(
        &rt,
        r#"
        local fixture = require("process_fixture")
        local process = require("luastd.process")
        local async = require("luastd.async")
        local endpoint = async.scope(function ()
            local child = process.spawn({
                fixture.exe, "--fixture", "spawn-holder", fixture.release, fixture.finished,
            })
            assert(child:wait().success)
            local output = assert(child:stdout())
            local started = async.completable_deferred()
            async.launch(function ()
                started:complete()
                assert(output:read(1) == nil)
            end)
            async.await(started)
            return output
        end)
        assert(endpoint:read(1) == nil)
    "#,
    );
    drop(rt);
    assert!(
        !finished.exists(),
        "scope cleanup waited for a descendant's EOF"
    );
    std::fs::write(release, b"done").unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while !finished.exists() {
        assert!(
            std::time::Instant::now() < deadline,
            "descendant did not exit"
        );
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
}

fn runtime(perms: luastd_runtime::deno_permissions::PermissionsContainer) -> Runtime {
    Runtime::builder()
        .permissions(perms)
        .effect::<Process>()
        .build()
        .unwrap()
}

fn install_fixture(rt: &Runtime, executable: &Path, directory: &Path) {
    rt.run(async |lua| {
        let modules: luastd_runtime::mlua::Table = lua.named_registry_value("_LOADED")?;
        let fixture = lua.create_table()?;
        fixture.set("exe", executable.to_str().unwrap())?;
        fixture.set("directory", directory.to_str().unwrap())?;
        fixture.set("fs", cfg!(feature = "fs"))?;
        fixture.set("pty", cfg!(feature = "process-pty"))?;
        fixture.set("posix", cfg!(unix))?;
        fixture.set("name", executable.file_name().unwrap().to_str().unwrap())?;
        fixture.set("marker", directory.join("marker").to_str().unwrap())?;
        fixture.set("release", directory.join("release").to_str().unwrap())?;
        fixture.set("finished", directory.join("finished").to_str().unwrap())?;
        fixture.set("redirect", directory.join("redirect.bin").to_str().unwrap())?;
        fixture.set(
            "invalid_exe",
            directory.join("invalid.exe").to_str().unwrap(),
        )?;
        modules.set("process_fixture", fixture)
    })
    .unwrap();
}

fn evaluate(rt: &Runtime, source: &str) {
    rt.run(async |lua| lua.load(source).exec_async().await)
        .unwrap();
}

fn fixture(mode: &str, mut args: impl Iterator<Item = String>) -> io::Result<i32> {
    let mut input = io::stdin().lock();
    let mut output = io::stdout().lock();
    match mode {
        "echo" => {
            io::copy(&mut input, &mut output)?;
        }
        "ready-then-echo" => {
            writeln!(output, "ready")?;
            output.flush()?;
            io::copy(&mut input, &mut output)?;
        }
        "both" => {
            let bytes = vec![b'x'; 256 * 1024];
            output.write_all(&bytes)?;
            io::stderr().write_all(&bytes)?;
            io::copy(&mut input, &mut output)?;
        }
        "upper" => {
            let mut bytes = [0; 16384];
            loop {
                let n = input.read(&mut bytes)?;
                if n == 0 {
                    break;
                }
                bytes[..n].make_ascii_uppercase();
                output.write_all(&bytes[..n])?;
            }
        }
        "touch" => {
            std::fs::write(args.next().unwrap(), b"started")?;
        }
        "read-one" => {
            input.read_exact(&mut [0])?;
        }
        "report" => {
            writeln!(output, "{}", std::env::current_dir()?.display())?;
            writeln!(output, "{}", std::env::var("PROCESS_FIXTURE").unwrap())?;
            io::copy(&mut input, &mut output)?;
        }
        "exit" => return Ok(args.next().unwrap().parse().unwrap()),
        "wait-eof" => {
            input.read_to_end(&mut Vec::new())?;
        }
        "spawn-holder" => {
            let release = args.next().unwrap();
            let finished = args.next().unwrap();
            // The descendant inherits this fixture's stdout and leaves it open.
            #[allow(clippy::zombie_processes)]
            // This fixture deliberately leaves a descendant alive.
            let child = Command::new(std::env::current_exe()?)
                .args(["--fixture", "hold", &release, &finished])
                .spawn()?;
            drop(child);
        }
        "hold" => {
            let release = args.next().unwrap();
            let finished = args.next().unwrap();
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
            while !Path::new(&release).exists() && std::time::Instant::now() < deadline {
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            std::fs::write(finished, b"finished")?;
        }
        "tty" | "tty-park" => {
            if !input.is_terminal() || !output.is_terminal() || !io::stderr().is_terminal() {
                return Ok(22);
            }
            writeln!(output, "tty-ready")?;
            output.flush()?;
            if mode == "tty-park" {
                loop {
                    std::thread::park();
                }
            }
            let mut line = String::new();
            input.read_line(&mut line)?;
            writeln!(output, "reply:{}", line.trim_end())?;
            #[cfg(all(unix, feature = "process-pty"))]
            {
                let size = rustix::termios::tcgetwinsize(io::stdout())?;
                writeln!(output, "size:{}x{}", size.ws_col, size.ws_row)?;
            }
        }
        "park" => loop {
            std::thread::park();
        },
        "fill" => loop {
            output.write_all(&[b'x'; 16384])?;
        },
        _ => return Ok(127),
    }
    Ok(0)
}
