-- kotlin: kotlinx-coroutines-core/common/test/flow/sharing/SharedFlowScenarioTest.kt@1.11.0
local async = require("luastd.async")
local flow = require("luastd.flow")
local runtest = require("luastd_test").runtest

describe("SharedFlowScenarioTest", function ()
    ---@async
    ---@param scope     luastd.async.Scope
    ---@param shared    luastd.flow.SharedFlow<integer>
    ---@param on_value? async fun(value: integer)
    local function subscribe(scope, shared, on_value)
        local values = async.channel(16)
        local ready = async.channel(1)
        local job = scope:launch(function ()
            shared:on_subscription(function () ready:send(true) end):collect(function (value)
                if on_value then on_value(value) end
                values:send(value)
            end)
        end)
        ready:receive()
        return job, values
    end

    ---@async
    local function cancel_subscriber(shared, job)
        job:cancel()
        async.join(job)
        assert.is_equal(0, shared.subscription_count)
    end

    -- adapted: verifies replay and extra-buffer values with one paused collector;
    -- it does not exercise queued emitters or cancellation ordering.
    it(
        "testReplay1Extra2",
        runtest(function (t, scope)
            t:expect(1)
            local shared = flow.mutable_shared_flow(1, 2)
            for value = 1, 4 do
                shared:emit(value)
            end
            assert.same({ 4 }, shared.replay_cache)

            local entered = async.channel(1)
            local release = async.channel(0)
            local job, values = subscribe(scope, shared, function (value)
                if value == 4 then
                    entered:send(true)
                    release:receive()
                end
            end)
            assert.is_true(entered:receive())
            shared:emit(5)
            shared:emit(6)
            shared:emit(7)
            assert.same({ 7 }, shared.replay_cache)
            shared:reset_replay_cache()
            assert.same({}, shared.replay_cache)

            release:send(true)
            assert.same({ 4, 5, 6, 7 }, {
                values:receive(),
                values:receive(),
                values:receive(),
                values:receive()
            })
            shared:emit(8)
            assert.same({ 8 }, shared.replay_cache)
            assert.is_equal(8, values:receive())
            cancel_subscriber(shared, job)
            t:finish(2)
        end)
    )

    -- adapted: verifies replay replacement, reset idempotence, and live delivery;
    -- this leaves queued-emitter suspension to the dedicated deferred cases.
    it(
        "testReplay1",
        runtest(function (t, scope)
            t:expect(1)
            local shared = flow.mutable_shared_flow(1)
            shared:emit(0)
            shared:emit(1)
            shared:emit(2)
            assert.same({ 2 }, shared.replay_cache)
            shared:reset_replay_cache()
            assert.same({}, shared.replay_cache)
            shared:reset_replay_cache()
            assert.same({}, shared.replay_cache)
            shared:emit(3)
            shared:emit(4)
            assert.same({ 4 }, shared.replay_cache)

            local job, values = subscribe(scope, shared)
            assert.is_equal(4, values:receive())
            shared:emit(5)
            assert.same({ 5 }, shared.replay_cache)
            assert.is_equal(5, values:receive())
            shared:reset_replay_cache()
            assert.same({}, shared.replay_cache)
            cancel_subscriber(shared, job)
            t:finish(2)
        end)
    )

    -- adapted: no-subscriber DROP_OLDEST replay retains the final two values;
    -- the active subscriber check covers ordinary delivery, not overflow races.
    it(
        "testReplay2Extra2DropOldest",
        runtest(function (t, scope)
            t:expect(1)
            local shared = flow.mutable_shared_flow(2, 2, "DROP_OLDEST")
            for value = 0, 4 do
                shared:emit(value)
            end
            assert.same({ 3, 4 }, shared.replay_cache)

            local job, values = subscribe(scope, shared)
            assert.is_equal(3, values:receive())
            assert.is_equal(4, values:receive())
            shared:emit(5)
            assert.same({ 4, 5 }, shared.replay_cache)
            assert.is_equal(5, values:receive())
            shared:reset_replay_cache()
            assert.same({}, shared.replay_cache)
            cancel_subscriber(shared, job)
            t:finish(2)
        end)
    )

    -- adapted: use barriers to hold the slow subscriber while the fast one
    -- waits for a queued emission.
    it(
        "testResumeFastSubscriberOnResumedEmitter",
        runtest(function (_, scope)
            local shared = flow.mutable_shared_flow(1)
            local entered = async.channel(1)
            local release = async.channel(1)
            local fast, fast_values = subscribe(scope, shared)
            local slow, slow_values = subscribe(scope, shared, function (value)
                if value == 0 then
                    entered:send(true)
                    release:receive()
                end
            end)
            shared:emit(0)
            entered:receive()
            assert.is_equal(0, fast_values:receive())
            shared:emit(1)
            assert.is_equal(1, fast_values:receive())
            local emitter = scope:launch(function () shared:emit(2) end)
            async.yield()
            assert.is_false(emitter:is_completed())
            assert.is_false((fast_values:try_receive()))
            release:send(true)
            assert.is_equal(2, fast_values:receive())
            async.join(emitter)
            for value = 0, 2 do
                assert.is_equal(value, slow_values:receive())
            end
            fast:cancel()
            async.join(fast)
            cancel_subscriber(shared, slow)
        end)
    )

    ---@async
    ---@param scope luastd.async.Scope
    local function check_queued_emitters(scope, extra)
        local shared = flow.mutable_shared_flow(1, extra)
        local entered = async.channel(1)
        local slow = subscribe(scope, shared, function (value)
            if value == 0 then
                entered:send(true)
                async.await_cancellation()
            end
        end)
        local fast, values = subscribe(scope, shared)
        shared:emit(0)
        entered:receive()
        assert.is_equal(0, values:receive())
        local capacity = 1 + extra
        for value = 1, capacity do
            shared:emit(value)
            assert.is_equal(value, values:receive())
        end
        local emitters = {}
        for index = 1, 3 do
            local emitter = scope:launch(function () shared:emit(capacity + index) end)
            emitters[index] = emitter
            async.yield()
            assert.is_false(emitter:is_completed())
        end
        assert.is_false(shared:try_emit(100))
        if extra > 0 then emitters[2]:cancel() end
        slow:cancel()
        async.join(slow)
        assert.is_equal(capacity + 1, values:receive())
        if extra == 0 then assert.is_equal(capacity + 2, values:receive()) end
        assert.is_equal(capacity + 3, values:receive())
        for _, emitter in ipairs(emitters) do
            async.join(emitter)
        end
        assert.is_false((values:try_receive()))
        assert.same({ capacity + 3 }, shared.replay_cache)
        cancel_subscriber(shared, fast)
        assert.is_equal(capacity + 3, shared:first())
    end

    -- adapted: use a fast subscriber to observe the order of resumed emits.
    it(
        "testSuspendedConcurrentEmitAndCancelSubscriberReplay1",
        runtest(function (_, scope)
            check_queued_emitters(scope, 0)
        end)
    )

    -- adapted: cancel the middle emitter before cancelling the slow subscriber.
    it(
        "testSuspendedConcurrentEmitAndCancelSubscriberReplay1ExtraBuffer1",
        runtest(function (_, scope)
            check_queued_emitters(scope, 1)
        end)
    )
end)
