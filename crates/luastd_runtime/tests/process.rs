//! The integration test also serves as its own subprocess fixture.

mod common;

use std::io::{self, Read, Write};
use std::path::Path;

use luastd_runtime::{Process, Runtime, permissions};

fn main() {
    let mut args = std::env::args().skip(1);
    if args.next().as_deref() == Some("--fixture") {
        std::process::exit(fixture(args.next().as_deref().unwrap_or_default(), args).unwrap());
    }
    let executable = std::env::current_exe().unwrap();
    let directory = tempfile::tempdir().unwrap();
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
        "report" => {
            writeln!(output, "{}", std::env::current_dir()?.display())?;
            writeln!(output, "{}", std::env::var("PROCESS_FIXTURE").unwrap())?;
            io::copy(&mut input, &mut output)?;
        }
        "exit" => return Ok(args.next().unwrap().parse().unwrap()),
        "wait-eof" => {
            input.read_to_end(&mut Vec::new())?;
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
