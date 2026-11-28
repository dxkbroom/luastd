-- kotlin: kotlinx-coroutines-core/common/test/selects/SelectDeferredTest.kt@1.11.0
local async = require("luastd.async")
local luastd_test = require("luastd_test")
local runtest = luastd_test.runtest

describe("SelectDeferredTest", function ()
    it(
        "testSimpleReturnsImmediately",
        runtest(function (t)
            local deferred = async.async(function ()
                t:expect(2)
                return 42
            end)
            t:expect(1)
            local result = async.select(async.on_await(deferred, function (value)
                    t:expect(3)
                    assert.is_equal(42, value)
                    return "done"
                end))
            assert.is_equal("done", result)
            t:finish(4)
        end)
    )

    -- adapted: verify that the handler can suspend in the selecting coroutine.
    it(
        "testSimpleWithYield",
        runtest(function ()
            local deferred = async.async(function () return 42 end)
            local selecting_thread = coroutine.running()
            assert.is_equal(
                42,
                async.select(async.on_await(deferred, function (value)
                        async.yield()
                        assert.is_equal(selecting_thread, coroutine.running())
                        return value
                    end))
            )
        end)
    )

    it(
        "testSelectIncompleteLazy",
        runtest(function ()
            local deferred = async.async_lazy(function () return 42 end)
            assert.is_false(deferred:is_active())
            assert.is_equal(42, async.select(async.on_await(deferred, function (value) return value end)))
            assert.is_true(deferred:is_completed())
        end)
    )

    -- adapted: use a gate to keep the first deferred pending while the second wins.
    it(
        "testSelectTwo",
        runtest(function ()
            local gate = async.channel(1)
            local slow = async.async(function () return gate:receive() end)
            local fast = async.async(function () return "fast" end)
            local result = async.select(
                async.on_await(slow, function () error("unready deferred won") end),
                async.on_await(fast, function (value) return value end)
            )
            assert.is_equal("fast", result)
            gate:send("slow")
            assert.is_equal("slow", async.await(slow))
        end)
    )

    -- adapted: a supervisor keeps a failed deferred separate from the selector.
    it(
        "testSelectFailure",
        runtest(function ()
            async.supervisor_scope(function ()
                local failure = luastd_test.TestException()
                local failed = async.async(function () error(failure, 0) end)
                local ok = async.async(function () return 42 end)
                async.join_all(failed, ok)
                local err = luastd_test.expect_error(pcall(function ()
                        async.select(
                            async.on_await(failed, function () error("failed handler ran") end),
                            async.on_await(ok, function (value) return value end)
                        )
                    end))
                assert.is_true(rawequal(failure, err))
            end)
        end)
    )

    -- adapted: the cancelled input raises JobCancelled without cancelling the caller.
    it(
        "testSelectCancel",
        runtest(function ()
            local deferred = async.completable_deferred()
            local canceller = async.launch(function () deferred:cancel() end)
            local err = luastd_test.expect_error(pcall(function ()
                    async.select(async.on_await(deferred, function () error("cancelled handler ran") end))
                end))
            assert.is_equal("JobCancelled", err.kind)
            async.join(canceller)
        end)
    )

    it(
        "testSelectIncomplete",
        runtest(function ()
            local deferred = async.async(function () return { value = "done" } end)
            assert.is_false(deferred:is_completed())
            assert.is_true(deferred:is_active())
            local result = async.select(async.on_await(deferred, function (value) return value end))
            assert.is_equal("done", result.value)
        end)
    )

    -- adapted: join before selecting to reach the completed fast path.
    it(
        "testSelectIncompleteFastPath",
        runtest(function ()
            local deferred = async.async(function () return { value = "done" } end)
            async.join(deferred)
            assert.is_true(deferred:is_completed())
            assert.is_false(deferred:is_active())
            local result = async.select(async.on_await(deferred, function (value) return value end))
            assert.is_equal("done", result.value)
        end)
    )
end)
