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
end)
