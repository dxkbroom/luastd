-- Port of kotlinx.coroutines' OnEmptyTest.

local async = require("luastd.async")
local flow = require("luastd.flow")
local luastd_test = require("luastd_test")
local runtest = luastd_test.runtest

-- kotlin: kotlinx-coroutines-core/common/test/flow/operators/OnEmptyTest.kt@1.11.0
describe("OnEmptyTest", function ()
    it(
        "testOnEmptyInvoked",
        runtest(function ()
            local result = flow.empty():on_empty(function (emit) emit(1) end):to_list()
            assert.same({ 1 }, result)
        end)
    )

    it(
        "testOnEmptyNotInvoked",
        runtest(function ()
            local invoked = false
            local r = flow.from({ 1 }):on_empty(function () invoked = true end):to_list()
            assert.is_false(invoked)
            assert.is_equal(1, #r)
        end)
    )

    it(
        "testOnEmptyNotInvokedOnError",
        runtest(function ()
            local failure = luastd_test.TestException()
            local invoked = false
            local source = flow.new(function () error(failure, 0) end):on_empty(function () invoked = true end)
            local ok, err = pcall(function () source:to_list() end)
            assert.is_false(ok)
            assert.is_true(rawequal(failure, err))
            assert.is_false(invoked)
        end)
    )

    -- adapted: cancellation bypasses the callback and runs the upstream
    -- structured child's cancellation hook before collection joins.
    it(
        "testOnEmptyNotInvokedOnCancellation",
        runtest(function (t)
            local invoked = false
            local job = async.launch(function ()
                local source = flow.new(function ()
                    async.scope(function (scope)
                        local child = scope:launch(function () async.await_cancellation() end)
                        child:on_cancel(function () t:expect(4) end)
                        t:expect(2)
                        async.await_cancellation()
                    end)
                end):on_empty(function () invoked = true end)
                source:collect(function () t:expect_unreached() end)
            end)
            t:expect(1)
            async.yield()
            t:expect(3)
            job:cancel()
            async.join(job)
            assert.is_false(invoked)
            t:finish(5)
        end)
    )

    -- adapted: the callback is reached on the empty path and suspends until
    -- collector cancellation; its post-suspension emission must not run.
    it(
        "testOnEmptyCancellation",
        runtest(function (t)
            local callback_invoked = false
            local collected = false
            local job = async.launch(function ()
                flow.empty():on_empty(function ()
                    callback_invoked = true
                    t:expect(2)
                    async.await_cancellation()
                end):collect(function () collected = true end)
            end)
            job:on_cancel(function () t:expect(4) end)
            t:expect(1)
            async.yield()
            t:expect(3)
            job:cancel()
            async.join(job)
            assert.is_true(callback_invoked)
            assert.is_false(collected)
            t:finish(5)
        end)
    )

    it(
        "testTransparencyViolation",
        runtest(function ()
            local source = flow.empty():on_empty(function (emit)
                async.scope(function (scope)
                    scope:launch(function ()
                        local err = luastd_test.expect_error(pcall(emit, 1))
                        assert.is_equal("IllegalState", err.kind)
                    end)
                end)
            end)
            assert.is_nil(source:single_or_null())
        end)
    )
end)
