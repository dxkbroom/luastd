-- Port of kotlinx.coroutines' ShareInTest.

local async = require("luastd.async")
local flow = require("luastd.flow")
local luastd_test = require("luastd_test")
local runtest = luastd_test.runtest
local failure = luastd_test.TestException()

-- kotlin: kotlinx-coroutines-core/common/test/flow/sharing/ShareInTest.kt@1.11.0
describe("ShareInTest", function ()
    -- adapted: the eager source is gated to finish before subscribers start;
    -- replay_cache and subscription_count verify all subscribers miss the value.
    it(
        "testReplay0Eager",
        runtest(function (t, scope)
            t:expect(1)
            local upstream_done = async.channel(0)
            local source = flow.new(function (emit)
                emit("OK")
                upstream_done:send(true)
            end)
            local shared = source:share_in(scope, { replay = 0 })
            assert.is_true(upstream_done:receive())
            async.yield()
            assert.same({}, shared.replay_cache)

            local seen = {}
            local subscribers = {}
            for i = 1, 10 do
                subscribers[i] = scope:launch(function ()
                    shared:collect(function (value)
                        seen[#seen + 1] = value
                        t:expect_unreached()
                    end)
                end)
            end
            while shared.subscription_count < 10 do
                async.yield()
            end
            assert.is_equal(10, shared.subscription_count)
            assert.same({}, seen)
            for _, subscriber in ipairs(subscribers) do
                subscriber:cancel()
                async.join(subscriber)
            end
            assert.is_equal(0, shared.subscription_count)
            t:finish(2)
        end)
    )

    ---@async
    local function check_lazy_replay(replay, scope)
        local release = async.channel(1)
        local started = false
        local source = flow.new(function (emit)
            started = true
            emit("OK")
            release:receive()
            emit("DONE")
        end)
        local shared = source:share_in(scope, { replay = replay, started = flow.sharing_started.lazily() })
        async.yield()
        assert.is_false(started)

        local subscribers, seen = {}, {}
        local first_value = async.channel(1)
        for i = 1, 10 do
            local ready = async.channel(1)
            local values = {}
            seen[i] = values
            subscribers[i] = scope:launch(function ()
                shared:on_subscription(function () ready:try_send(true) end):on_each(function (value)
                    values[#values + 1] = value
                    if i == 1 and value == "OK" then first_value:try_send(true) end
                end):take_while(function (value) return value ~= "DONE" end):collect(function () end)
            end)
            ready:receive()
            if i == 1 then first_value:receive() end
        end
        release:send(true)
        for i, job in ipairs(subscribers) do
            async.join(job)
            assert.same((i == 1 or replay == 1) and { "OK", "DONE" } or { "DONE" }, seen[i])
        end
    end

    -- adapted: use channels to register subscribers after the first emission.
    it("testReplay0Lazy", runtest(function (_, scope) check_lazy_replay(0, scope) end))

    -- adapted: use channels to register subscribers after the first emission.
    it("testReplay1Lazy", runtest(function (_, scope) check_lazy_replay(1, scope) end))

    -- adapted: verify that eager upstream completion leaves its replay value
    -- cached; a completion rendezvous replaces inspection of the sharing Job.
    it(
        "testUpstreamCompleted",
        runtest(function (t, scope)
            t:expect(1)
            local completed = async.channel(0)
            local source = flow.of_one("OK"):on_completion(function (err)
                assert.is_nil(err)
                completed:send(true)
            end)
            local shared = source:share_in(scope, { replay = 1 })
            assert.same({}, shared.replay_cache)
            assert.is_true(completed:receive())
            async.yield()
            assert.same({ "OK" }, shared.replay_cache)
            t:finish(2)
        end)
    )

    -- adapted: the supervisor reports the original error and replay stays intact.
    it(
        "testUpstreamFailed",
        runtest({ unhandled = { function (err) return rawequal(failure, err) end } }, function ()
            async.supervisor_scope(function (owner)
                local release = async.channel(1)
                local source = flow.new(function (emit)
                    emit("OK")
                    release:receive()
                    error(failure, 0)
                end)
                local shared = source:share_in(owner, { replay = 1 })
                assert.is_equal("OK", shared:first())
                release:send(true)
                assert.same({ "OK" }, shared.replay_cache)
            end)
        end)
    )

    -- adapted: use subscribers and cleanup barriers to observe start, stop and restart.
    it(
        "testWhileSubscribedBasic",
        runtest(function ()
            local scenario = async.launch(function (owner)
                local stopped = async.channel(1)
                local starts = 0
                local source = flow.new(function (emit)
                    starts = starts + 1
                    async.finally(function ()
                        emit(starts)
                        async.await_cancellation()
                    end, function () stopped:try_send(true) end)
                end)
                local shared = source:share_in(owner, { started = flow.sharing_started.while_subscribed() })
                async.yield()
                assert.is_equal(0, starts)
                local first_value = async.channel(1)
                local first = owner:launch(function () shared:collect(function (v) first_value:try_send(v) end) end)
                assert.is_equal(1, first_value:receive())
                local ready = async.channel(1)
                local second = owner:launch(function ()
                    shared:on_subscription(function () ready:try_send(true) end):collect(function () end)
                end)
                ready:receive()
                first:cancel()
                async.join(first)
                assert.is_false((stopped:try_receive()))
                second:cancel()
                async.join(second)
                assert.is_true(stopped:receive())
                assert.is_equal(2, shared:first())
                assert.is_true(stopped:receive())
                owner:cancel()
            end)
            async.join(scenario)
        end)
    )

    -- not-applicable: luastd exposes built-in sharing policies; these cases
    -- construct a Kotlin policy from an arbitrary subscription-count flow.
    pending("testWhileSubscribedCustomAtLeast1")
    pending("testWhileSubscribedCustomAtLeast2")

    -- adapted: cancel the registering collector from its subscription hook.
    it(
        "testShouldStart",
        runtest(function (_, scope)
            local started = async.channel(1)
            local source = flow.new(function (emit)
                emit(1)
                started:send(true)
            end)
            local shared = source:share_in(scope, { started = flow.sharing_started.lazily() })
            local subscriber = scope:launch(function ()
                shared:on_subscription(function ()
                    async.current():cancel()
                    async.ensure_active()
                end):collect(function () error("cancelled subscriber received a value") end)
            end)
            async.join(subscriber)
            assert.is_true(subscriber:is_cancelled())
            assert.is_true(started:receive())
            assert.is_equal(0, shared.subscription_count)
        end)
    )

    -- adapted: wait for the source after the first subscriber has already left.
    it(
        "testShouldStartScalar",
        runtest(function (_, scope)
            local updated = async.channel(1)
            local source = flow.new(function (emit)
                emit(239)
                updated:send(true)
            end)
            local shared = source:state_in(scope, 42, flow.sharing_started.lazily())
            assert.is_equal(42, shared:first())
            assert.is_true(updated:receive())
            assert.is_equal(239, shared:first())
        end)
    )

    -- adapted: a channel observes the initial value before the collector waits.
    it(
        "testSubscriptionByFirstSuspensionInSharedFlow",
        runtest(function (_, scope)
            local shared = flow.of_one(1):state_in(scope)
            local delivered = async.channel(1)
            local collector = scope:launch(function ()
                shared:collect(function (value)
                    assert.is_equal(1, shared.subscription_count)
                    delivered:send(value)
                    async.await_cancellation()
                end)
            end)
            assert.is_equal(1, delivered:receive())
            collector:cancel()
            async.join(collector)
            assert.is_equal(0, shared.subscription_count)
        end)
    )
end)
