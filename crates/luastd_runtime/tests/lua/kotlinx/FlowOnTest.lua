-- Port of kotlinx.coroutines' FlowOnTest.
-- flow_on is implemented (context switching); dispatcher cases are not-applicable.
-- kotlin: kotlinx-coroutines-core/common/test/flow/operators/FlowOnTest.kt@1.11.0
---@diagnostic disable: await-in-sync
local flow = require("luastd.flow")
local async = require("luastd.async")
local luastd_test = require("luastd_test")

describe("FlowOnTest", function ()
    -- adapted: use coroutine names and verify metadata changes keep collection
    -- on the same Lua coroutine, including across a suspension.
    it("testFlowOn", function ()
        async.with_context(async.context(async.coroutine_name("collector")), function ()
            local thread = coroutine.running()
            local source = flow.new(function (emit)
                assert.is_equal(thread, coroutine.running())
                assert.is_equal("worker", async.current_context():coroutine_name())
                emit(1)
                assert.is_equal("worker", async.current_context():coroutine_name())
            end):flow_on(async.context(async.coroutine_name("worker")))
            local result = source:on_each(function ()
                async.yield()
                assert.is_equal(thread, coroutine.running())
                assert.is_equal("collector", async.current_context():coroutine_name())
            end):single()
            assert.is_equal(1, result)
        end)
    end)

    -- not-applicable: dispatcher/context-optimization cases (no dispatchers).
    pending("testFlowOnAndOperators")
    pending("testFlowOnThrowingSource")
    pending("testFlowOnThrowingOperator")
    -- adapted: a downstream failure restores the name for both upstream cleanup
    -- and the caller that catches the failure.
    it("testFlowOnDownstreamOperator", function ()
        local failure = luastd_test.TestException()
        local cleanup_context
        local source = flow.new(function (emit)
            async.finally(function () emit(1) end, function ()
                cleanup_context = async.current_context():coroutine_name()
            end)
        end):flow_on(async.context(async.coroutine_name("worker")))
        async.with_context(async.context(async.coroutine_name("collector")), function ()
            local err = luastd_test.expect_error(pcall(function ()
                    source:collect(function () error(failure, 0) end)
                end))
            assert.is_true(rawequal(failure, err))
            assert.is_equal("worker", cleanup_context)
            assert.is_equal("collector", async.current_context():coroutine_name())
        end)
    end)

    -- not-applicable: the test uses a Kotlin dispatcher and launchIn callback.
    pending("testFlowOnThrowingConsumer")
    it("testFlowOnWithJob", function ()
        local context = async.current():coroutine_context()
        local err = luastd_test.expect_error(pcall(function () flow.of_one(1):flow_on(context) end))
        assert.is_equal("InvalidArgument", err.kind)
    end)

    -- not-applicable: these cases require Kotlin dispatcher/atomic-start semantics.
    pending("testFlowOnCancellation")
    pending("testFlowOnCancellationHappensBefore")
    pending("testIndependentOperatorContext")
    pending("testMultipleFlowOn")
    pending("testTimeoutExceptionUpstream")
    pending("testTimeoutExceptionDownstream")
    pending("testCancellation")
    pending("testAtomicStart")
    pending("testException")
    pending("testIllegalArgumentException")
    pending("testCancelledFlowOn")
end)
