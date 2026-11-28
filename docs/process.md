# Run subprocesses from Lua

A Rust host enables the `process` feature and installs the `Process` effect.
File redirects also require the `fs` feature. The host authorizes the resolved
executable. The subprocess has its ordinary OS privileges, and an inherited
stream shares the corresponding host stream.

Pass the executable and its arguments as a Lua array. Bare names are resolved on
the host's search path. Explicit relative executable paths use the child's
`cwd`, and relative redirect paths use the host's working directory.
`clear_env = true` starts with an empty child environment. Values in `env` then
apply to the child. The child's `PATH` affects programs that it launches.

## Capture and stream

```lua
local process = require("luastd.process")
local r = process.run({ "jq", "-c", ".name" }, {
    stdin = { bytes = '{"name":"luastd"}\n' },
})
assert(r.status.success, r.stderr)
print(r.stdout)
```

Capture reads stdout and stderr concurrently. The default limit is 8 MiB per
stream and `max_output_bytes` changes it. A nonzero exit is a status.
`try_run` exposes process errors as values.

```lua
local child = process.spawn(
    { "rg", "--line-buffered", "--no-heading", "--", query, "." },
    { cwd = repo, stderr = "inherit" }
)
for line in child:lines() do
    print(line)
end
local status = child:wait()
assert(status.success or status.code == 1)
```

A live child defaults to piped stdout and ignored stdin and stderr. Read piped
outputs concurrently when both can fill. A child's own output buffering controls
when bytes first reach the pipe. With `stdin = "pipe"`, close the writer to send
EOF. For raw output, use `read(n)` or `read_all(max_bytes)`. For large binary
output, redirect to a file.

```lua
local tar = process.spawn({ "tar", "-cf", "-", "--", "docs" }, {
    cwd = repo,
    stdout = { file = archive },
    stderr = "inherit",
})
assert(tar:wait().success)
```

An output redirect truncates its destination before launch. A failed or
cancelled command can leave a partial file.

## Pipeline under one deadline

```lua
local async = require("luastd.async")

async.with_timeout(3000, function ()
    local log = process.pipeline({
        { "grit", "--json", "log", "-n", "20" },
        { "jq", "-r", ".commits[].oid" },
    }, { cwd = repo, stderr = "inherit" })

    for oid in log:lines() do print(oid) end

    for i, status in ipairs(log:wait().stages) do
        assert(status.success, "pipeline stage " .. i .. " failed")
    end
end)
```

A scope closes its process pipes and reaps remaining direct children on exit.
Creating a process inside a timeout scope puts launch and I/O under that
deadline. Timing out a wait on a process created in an outer scope interrupts
the wait. The outer scope still owns the process.
[Scope ownership ADR](adr/0010-scopes-own-subprocesses.md)

Bun's corresponding pipeline passes a stream and a shared abort signal between
the processes. [Bun subprocess API](https://bun.com/docs/runtime/child-process)

```ts
const signal = AbortSignal.timeout(3000);
const grit = Bun.spawn(["grit", "--json", "log", "-n", "20"], {
  cwd: repo, signal, stdout: "pipe", stderr: "inherit",
});
const jq = Bun.spawn(["jq", "-r", ".commits[].oid"], {
  signal, stdin: grit.stdout, stdout: "pipe", stderr: "inherit",
});
const [out, gritCode, jqCode] = await Promise.all([
  jq.stdout.text(), grit.exited, jq.exited,
]);
if (gritCode !== 0 || jqCode !== 0) throw new Error("pipeline failed");
console.log(out);
```

## Interactive programs

Enable `process-pty` on the host to attach a pseudoterminal. The child sees a
terminal on all three standard streams. The returned terminal carries input and
combined output. Use it for tools that detect a TTY or render terminal escapes.

```lua
async.with_timeout(5000, function ()
    local child = process.spawn({ "grit", "--help" }, {
        terminal = { cols = 100, rows = 24 },
    })
    local terminal = assert(child:terminal())
    local bytes = terminal:read(4096)
    if bytes then print(bytes) end
    terminal:close()
end)
```

A terminal can be resized while its child is running. Closing it terminates and
reaps any remaining direct child. Terminal EOF and child exit are separate
events. [Bun terminal API](https://bun.com/docs/runtime/child-process#terminal-pty-support)

## Local smoke checks

The required process suite uses its own executable as a fixture and runs with
an empty search path. With Grit, jq, ripgrep, and GNU tar installed, you can
also exercise the examples against this checkout.

```sh
cargo test -p luastd_runtime --features vendored,luajit52,fs,process --test process -- --smoke "$PWD"
```
