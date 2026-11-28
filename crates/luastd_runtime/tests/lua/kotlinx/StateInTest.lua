local async = require("luastd.async")
local flow = require("luastd.flow")
local luastd_test = require("luastd_test")
local runtest = luastd_test.runtest
local background_failure = luastd_test.TestException()

-- kotlin: kotlinx-coroutines-core/common/test/flow/sharing/StateInTest.kt@1.11.0
describe("StateInTest", function ()
    it(
        "testOperatorFusion",
        runtest(function ()
            local state = flow.of_one("OK"):state_in(async.current())
            local context = async.context(async.coroutine_name("fusion"))
            local method = "set_value"
            assert.is_nil(state[method])
            assert.is_true(rawequal(state, state:cancellable()))
            assert.is_true(rawequal(state, state:distinct_until_changed()))
            assert.is_true(rawequal(state, state:flow_on(context)))
            assert.is_true(rawequal(state, state:conflate()))
            assert.is_true(rawequal(state, state:buffer(async.CONFLATED)))
            assert.is_true(rawequal(state, state:buffer(0)))
            assert.is_true(rawequal(state, state:buffer(nil, "DROP_OLDEST")))
            assert.is_true(rawequal(state, state:buffer(0, "DROP_OLDEST")))
            assert.is_true(rawequal(state, state:buffer(1, "DROP_OLDEST")))
        end)
    )

    -- adapted: state_in without an initial value waits for the first upstream emission;
    -- this flow completes immediately after producing the value, so no sharing Job is exposed.
    it(
        "testUpstreamCompletedNoInitialValue",
        runtest(function (t)
            local state = flow.of_one("OK"):state_in(async.current())
            assert.is_equal("OK", state.value)
            t:finish(1)
        end)
    )

    -- adapted: an upstream failure before the first value is returned to the waiting caller;
    -- Kotlin reports it through the sharing coroutine's exception handler.
    it(
        "testUpstreamFailedNoInitialValue",
        runtest(function (t)
            local failure = require("luastd_test").TestException()
            local source = flow.new(function () error(failure, 0) end)
            local ok, err = pcall(function () source:state_in(async.current()) end)
            assert.is_false(ok)
            assert.is_true(err == failure)
            t:finish(1)
        end)
    )

    -- adapted: eager state_in with an explicit nil initial value returns immediately;
    -- a scheduler yield lets the launched upstream update the value.
    it(
        "testUpstreamCompletedWithInitialValue",
        runtest(function (t)
            local state = flow.of_one("OK"):state_in(async.current(), nil)
            assert.is_nil(state.value)
            async.yield()
            assert.is_equal("OK", state.value)
            t:finish(1)
        end)
    )

    -- adapted: the supervisor reports the sharing failure and the state
    -- retains the last published value.
    it(
        "testUpstreamFailedWithInitialValue",
        runtest({ unhandled = { function (err) return rawequal(background_failure, err) end } }, function ()
            async.supervisor_scope(function (owner)
                local release = async.channel(1)
                local source = flow.new(function (emit)
                    emit("OK")
                    release:receive()
                    error(background_failure, 0)
                end)
                local state = source:state_in(owner, "initial")
                assert.is_equal("initial", state.value)
                assert.is_equal("OK", state:first(function (value) return value == "OK" end))
                release:send(true)
                assert.is_equal("OK", state.value)
            end)
        end)
    )

    -- adapted: an eager state with an explicit initial value survives a failure
    -- before the first emission and reports the original error to its owner.
    it(
        "testUpstreamFailedImmediatelyWithInitialValue",
        runtest({ unhandled = { function (err) return rawequal(background_failure, err) end } }, function ()
            local state = async.supervisor_scope(function (owner)
                local source = flow.new(function () error(background_failure, 0) end)
                return source:state_in(owner, "initial")
            end)
            assert.is_equal("initial", state.value)
        end)
    )

    -- adapted: the no-initial overload suspends through the first upstream emission.
    it(
        "testSubscriptionByFirstSuspensionInStateFlow",
        runtest(function (t)
            local state = flow.of_one(1):state_in(async.current())
            assert.is_equal(1, state.value)
            t:finish(1)
        end)
    )

    -- not-applicable: Kotlin asserts catchable CancellationException propagation, while ADR 0005
    -- makes cancellation uncatchable and StateIn has no separate canceled-scope cause surface.
    pending("testRethrowsCEOnCancelledScope")

    it(
        "testThrowsNoSuchElementExceptionOnEmptyFlow",
        runtest(function (t)
            local err = luastd_test.expect_error(pcall(function () flow.empty():state_in(async.current()) end))
            assert.is_equal("NoSuchElementException", err.kind)
            assert.is_true(async.is_active())
            t:finish(1)
        end)
    )
end)
