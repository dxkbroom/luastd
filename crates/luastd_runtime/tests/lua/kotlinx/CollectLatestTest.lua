-- Port of kotlinx.coroutines' CollectLatestTest.

local flow = require("luastd.flow")
local async = require("luastd.async")
local luastd_test = require("luastd_test")
local runtest = luastd_test.runtest

-- kotlin: kotlinx-coroutines-core/common/test/flow/terminal/CollectLatestTest.kt@1.11.0
describe("CollectLatestTest", function ()
    it(
        "testNoSuspension",
        runtest(function (t)
            flow.from({ 1, 2, 3 }):collect_latest(function (value) t:expect(value) end)
            t:finish(4)
        end)
    )

    -- adapted: suspend the earlier actions explicitly because Lua's yield
    -- scheduler can resume them before the next source value is coordinated.
    it(
        "testSuspension",
        runtest(function (t)
            ---@async
            local function collect_latest(value)
                if value == 3 then
                    t:expect(1)
                else
                    async.await_cancellation()
                end
            end
            flow.from({ 1, 2, 3 }):collect_latest(collect_latest)
            t:finish(2)
        end)
    )

    -- adapted: yield after emitting so Lua's scheduled collector action runs
    -- before the source raises its upstream error.
    it(
        "testUpstreamErrorSuspension",
        runtest(function (t)
            local failure = luastd_test.TestException()
            local source = flow.new(function (emit)
                emit(1)
                async.yield()
                async.yield()
                error(failure, 0)
            end)
            local ok, err = pcall(function ()
                source:collect_latest(function () t:expect(1) end)
            end)
            assert.is_false(ok)
            assert.is_true(rawequal(failure, err))
            t:finish(2)
        end)
    )

    -- adapted: verifies a downstream action error reaches the collector;
    -- suspended upstream cleanup is not represented.
    it(
        "testDownstreamError",
        runtest(function (t)
            local failure = luastd_test.TestException()
            local ok, err = pcall(function ()
                flow.from({ 1 }):collect_latest(function ()
                    t:expect(1)
                    error(failure, 0)
                end)
            end)
            assert.is_false(ok)
            assert.is_true(rawequal(failure, err))
            t:finish(2)
        end)
    )
end)
