---@diagnostic disable: await-in-sync
local async = require("luastd.async")
local process = require("luastd.process")
---@diagnostic disable-next-line: unresolved-require
local fixture = require("process_fixture")

local function command(mode, arg)
    return { fixture.exe, "--fixture", mode, arg }
end

local function assert_timeout(ok, err)
    assert.is_false(ok)
    assert.are.equal("Timeout", err.kind)
end

describe("luastd.process", function ()
    it("captures both outputs while writing binary input", function ()
        async.with_timeout(5000, function ()
            local bytes = string.rep("\000\255az", 65536)
            local result = process.run(command("both"), { stdin = { bytes = bytes } })
            assert.is_true(result.status.success)
            assert.are.equal(string.rep("x", 262144) .. bytes, result.stdout)
            assert.are.equal(string.rep("x", 262144), result.stderr)
        end)
    end)

    it("uses cwd and env and reports nonzero exit as a result", function ()
        local result = process.run(command("report"), {
            cwd = fixture.directory,
            clear_env = true,
            env = { PROCESS_FIXTURE = "bar" },
            stdin = { bytes = "input\n" }
        })
        assert.is_true(result.status.success)
        assert.matches("bar\ninput\n", result.stdout, 1, true)
        assert.are.equal(13, process.run(command("exit", "13")).status.code)
    end)

    it("bounds capture and rejects sparse argv", function ()
        local ok, err = process.try_run(command("fill"), { max_output_bytes = 1024 })
        assert.is_false(ok)
        assert.are.equal("ProcessError", err.kind)
        assert.matches("byte limit", err.message, 1, true)
        ok, err = process.try_run({ [1] = fixture.exe, [3] = "echo" })
        assert.is_false(ok)
        assert.are.equal("InvalidArgument", err.kind)
    end)

    it("returns before exit and supports piped stdin and repeatable waits", function ()
        async.with_timeout(5000, function ()
            local child = process.spawn(command("ready-then-echo"), { stdin = "pipe" })
            assert.are.equal("number", type(child:pid()))
            local lines = child:lines()
            assert.are.equal("ready", lines())
            child:stdin():write("hello\r\n\ntrailing")
            child:stdin():close()
            assert.are.equal("hello", lines())
            assert.are.equal("", lines())
            assert.are.equal("trailing", lines())
            assert.is_nil(lines())
            assert.is_true(child:wait().success)
            assert.are.equal(0, child:wait().code)
        end)
    end)

    it("leaves an outer child running when only the wait times out", function ()
        local child = process.spawn(command("ready-then-echo"), { stdin = "pipe" })
        local lines = child:lines()
        assert.are.equal("ready", lines())
        local ok, err = pcall(async.with_timeout, 20, function () child:wait() end)
        assert_timeout(ok, err)
        child:stdin():write("still running\n")
        child:stdin():close()
        assert.are.equal("still running", lines())
        assert.is_true(child:wait().success)
    end)

    it("terminates and reaps owned children on natural scope exit", function ()
        local child = async.scope(function ()
            return process.spawn(command("park"))
        end)
        assert.is_false(child:wait().success)
    end)

    it("terminates and reaps children before Timeout escapes", function ()
        local child
        local ok, err = pcall(async.with_timeout, 250, function ()
            child = process.spawn(command("fill"))
            assert.is_not_nil(assert(child:stdout()):read(1))
            child:wait()
        end)
        assert_timeout(ok, err)
        assert.is_not_nil(child)
        assert.is_false(child:wait().success)
        assert.is_nil(assert(child:stdout()):read(1))
    end)

    it("terminates a child on request", function ()
        local child = process.spawn(command("wait-eof"), { stdin = "pipe" })
        child:kill()
        child:kill()
        assert.is_false(child:wait().success)
    end)
    it("connects three stages and delivers EOF and exact bytes", function ()
        async.with_timeout(5000, function ()
            local bytes = string.rep("abc\000\255", 65536)
            local pipe = process.pipeline({ command("echo"), command("upper"), command("echo") }, {
                stdin = { bytes = bytes }
            })
            assert.are.equal(string.rep("ABC\000\255", 65536), assert(pipe:stdout()):read_all())
            local result = pipe:wait()
            assert.is_true(result.success)
            assert.are.equal(3, #result.stages)
        end)
    end)

    it("returns all stage statuses in declaration order", function ()
        local pipe = process.pipeline({ command("exit", "3"), command("exit", "7") })
        local result = pipe:wait()
        assert.is_false(result.success)
        assert.are.equal(3, result.stages[1].code)
        assert.are.equal(7, result.stages[2].code)
    end)

    it("handles an early successful downstream exit", function ()
        async.with_timeout(5000, function ()
            local pipe = process.pipeline({ command("fill"), command("read-one") })
            local result = pipe:wait()
            assert.is_false(result.success)
            assert.is_false(result.stages[1].success)
            assert.is_true(result.stages[2].success)
        end)
    end)

    it("reaps owned stages after a timeout with a full pipe", function ()
        local pipe
        local ok, err = pcall(async.with_timeout, 250, function ()
            pipe = process.pipeline({ command("fill"), command("park") })
            pipe:wait()
        end)
        assert_timeout(ok, err)
        local result = assert(pipe):wait()
        assert.is_false(result.stages[1].success)
        assert.is_false(result.stages[2].success)
    end)

    it("reports the stage after rolling back a partial launch", function ()
        local ok, err = pcall(function ()
            return process.pipeline({ { fixture.invalid_exe }, command("park") })
        end)
        assert.is_false(ok)
        local failure = err --[[@as luastd.Error]]
        assert.are.equal("ProcessError", failure.kind)
        assert.matches("stage 1", failure.message, 1, true)
    end)

    if fixture.fs then
        it("redirects binary output and input", function ()
            local bytes = "tar-like\000\255"
            local status = process.spawn(command("echo"), {
                stdin = { bytes = bytes },
                stdout = { file = fixture.redirect }
            }):wait()
            assert.is_true(status.success)
            local result = process.run(command("echo"), { stdin = { file = fixture.redirect } })
            assert.are.equal(bytes, result.stdout)
        end)
    end

    if fixture.pty then
        local function read_until(terminal, needle, buffer)
            buffer = buffer or ""
            local ok, err = pcall(async.with_timeout, 3000, function ()
                while not buffer:find(needle, 1, true) do
                    local chunk = assert(terminal:read(256), "terminal reached EOF")
                    buffer = buffer .. chunk
                    assert(#buffer < 4096, "terminal output exceeded fixture limit")
                end
            end)
            assert(ok, string.format("waiting for %q after receiving %q: %s", needle, buffer, tostring(err)))
            return buffer
        end

        it("attaches an interactive terminal and resizes it", function ()
            async.with_timeout(5000, function ()
                local child = process.spawn(command("tty"), { terminal = {} })
                assert.is_nil(child:stdin())
                assert.is_nil(child:stdout())
                local terminal = assert(child:terminal())
                read_until(terminal, "tty-ready")
                terminal:resize(101, 34)
                terminal:write("hello\r")
                local reply = read_until(terminal, "reply:hello")
                if fixture.posix then
                    read_until(terminal, "size:101x34", reply)
                end
                assert.is_true(child:wait().success)
                terminal:close()
                assert.is_nil(terminal:read(1))
            end)
        end)

        it("closes the terminal and reaps an abandoned child", function ()
            local child, terminal = async.with_timeout(5000, function ()
                local process_child = process.spawn(command("tty-park"), { terminal = {} })
                local endpoint = assert(process_child:terminal())
                read_until(endpoint, "tty-ready")
                return process_child, endpoint
            end)
            assert.is_false(child:wait().success)
            assert.is_nil(terminal:read(1))
        end)

        it("rejects terminal options that conflict with stdio", function ()
            local ok = pcall(function ()
                return process.spawn(command("tty"), { terminal = {}, stdout = "pipe" })
            end)
            assert.is_false(ok)
        end)
    end
end)
