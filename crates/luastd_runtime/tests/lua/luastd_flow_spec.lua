-- Cold flows.
---@diagnostic disable: await-in-sync

local async = require("luastd.async")
local flow = require("luastd.flow")
local luastd_test = require("luastd_test")

describe("luastd.flow", function ()
    describe("builders and terminals", function ()
        it(
            "a blocked shared emission can finish in a cancelled job's cleanup",
            luastd_test.runtest(function ()
                local shared = flow.mutable_shared_flow(1)
                local subscribed, release = async.channel(1), async.channel(1)
                local received = async.channel(2)
                local collector = async.launch(function ()
                    shared:on_subscription(function ()
                        subscribed:try_send(true)
                        release:receive()
                    end):collect(function (value) received:try_send(value) end)
                end)
                subscribed:receive()
                assert.is_true(shared:try_emit(1))
                local started, cleaning = async.channel(1), async.channel(1)
                local emitter = async.launch(function ()
                    async.finally(function ()
                        started:try_send(true)
                        async.await_cancellation()
                    end,
                        function ()
                            cleaning:try_send(true)
                            shared:emit(2)
                        end)
                end)
                started:receive()
                emitter:cancel()
                cleaning:receive()
                release:send(true)
                async.join(emitter)
                assert.is_equal(1, received:receive())
                assert.is_equal(2, received:receive())
                collector:cancel()
                async.join(collector)
            end)
        )

        it("flow.from + to_list", function ()
            local r = flow.from({ 1, 2, 3 }):to_list()
            assert.is_equal(3, #r)
            assert.is_equal(1, r[1])
            assert.is_equal(3, r[3])
        end)

        it("flow.new + collect", function ()
            local acc = {}
            flow.new(function (emit)
                emit(1)
                emit(2)
                emit(3)
            end):collect(function (v) table.insert(acc, v) end)
            assert.is_equal(3, #acc)
            assert.is_equal(2, acc[2])
        end)

        it(
            "state_in resets to its initial value after replay expires",
            luastd_test.runtest(function ()
                local scenario = async.launch(function (owner)
                    local stopped = async.channel(1)
                    local upstream = flow.new(function (emit)
                        async.finally(function ()
                            emit("update")
                            async.await_cancellation()
                        end, function () stopped:try_send(true) end)
                    end)
                    local state = upstream:state_in(owner, "initial", flow.sharing_started.while_subscribed(0, 10))
                    assert.is_equal("update", state:first(function (value) return value == "update" end))
                    assert.is_true(stopped:receive())
                    while state.value ~= "initial" do
                        async.delay(1)
                    end
                    assert.same({ "initial" }, state.replay_cache)
                    owner:cancel()
                end)
                async.join(scenario)
            end)
        )

        it("from_callback registers per collection and unregisters after first", function ()
            local registrations, cleanups = 0, 0
            local source = flow.from_callback(function (push)
                registrations = registrations + 1
                assert.is_true((push(registrations)))
                return function ()
                    cleanups = cleanups + 1
                    local ok, err = push(-1)
                    assert.is_false(ok)
                    assert.is_equal("ChannelClosed", err and err.kind)
                end
            end)
            assert.is_equal(0, registrations)
            assert.is_equal(1, source:first())
            assert.is_equal(1, cleanups)
            assert.is_equal(2, source:first())
            assert.is_equal(2, cleanups)
        end)

        it("from_callback unregisters when an idle collector is cancelled", function ()
            local registered = async.channel(1)
            local cleanups = 0
            local source = flow.from_callback(function ()
                registered:try_send(true)
                return function () cleanups = cleanups + 1 end
            end)
            local collector = async.launch(function () source:collect(function () end) end)
            registered:receive()
            collector:cancel()
            async.join(collector)
            assert.is_equal(1, cleanups)
        end)

        it("from_callback unregisters after a downstream failure", function ()
            local cleanups = 0
            local failure = luastd_test.TestException()
            local source = flow.from_callback(function (push)
                assert.is_true((push(1)))
                return function () cleanups = cleanups + 1 end
            end)
            local ok, err = pcall(function ()
                source:collect(function () error(failure, 0) end)
            end)
            assert.is_false(ok)
            assert.is_true(rawequal(failure, err))
            assert.is_equal(1, cleanups)
        end)

        it("from_callback reports a full buffer and drains accepted values before a close error", function ()
            local count = 0
            local failure = luastd_test.TestException()
            local source = flow.from_callback(function (push, close)
                for i = 1, 63 do
                    assert.is_true((push(i)))
                end
                assert.is_true((push(nil)))
                local ok, err = push(65)
                assert.is_false(ok)
                assert.is_equal("ChannelFull", err and err.kind)
                assert.is_true(close(failure))
                return function () end
            end)
            local ok, err = pcall(function ()
                source:collect(function (value)
                    count = count + 1
                    if count == 64 then assert.is_nil(value) end
                end)
            end)
            assert.is_false(ok)
            assert.is_true(rawequal(failure, err))
            assert.is_equal(64, count)
        end)

        it("first", function ()
            assert.is_equal(2, flow.from({ 2, 3, 4 }):first())
        end)

        it("count", function ()
            assert.is_equal(3, flow.from({ 1, 2, 3 }):count())
        end)

        it("fold", function ()
            assert.is_equal(10, flow.from({ 1, 2, 3, 4 }):fold(0, function (a, v) return a + v end))
        end)
    end)

    describe("deferred operators", function ()
        it("flat_map_concat", function ()
            local r = flow.from({ 1, 2 }):flat_map_concat(function (x)
                return flow.from({ x, x * 10 })
            end):to_list()
            assert.is_equal(4, #r)
            assert.is_equal(1, r[1])
            assert.is_equal(10, r[2])
            assert.is_equal(2, r[3])
            assert.is_equal(20, r[4])
        end)

        it("scan", function ()
            local r = flow.from({ 1, 2, 3 }):scan(0, function (a, v) return a + v end):to_list()
            assert.is_equal(4, #r)
            assert.is_equal(0, r[1])
            assert.is_equal(6, r[4])
        end)

        it("retry", function ()
            local attempts = 0
            local r = flow.new(function (emit)
                attempts = attempts + 1
                if attempts == 1 then error("boom") end
                emit(42)
            end):retry(1):to_list()
            assert.is_equal(1, #r)
            assert.is_equal(42, r[1])
        end)

        it("retry predicates do not retry downstream failures", function ()
            local attempts = 0
            local predicate_calls = 0
            local r = flow.new(function (emit)
                attempts = attempts + 1
                emit(attempts)
                if attempts < 2 then error("retry me", 0) end
            end):retry(2, function (err)
                predicate_calls = predicate_calls + 1
                return err == "retry me"
            end):to_list()
            assert.is_equal(2, #r)
            assert.is_equal(2, attempts)
            assert.is_equal(1, predicate_calls)

            local downstream_calls = 0
            local ok = pcall(function ()
                flow.of_one(1):retry(5):map(function ()
                    downstream_calls = downstream_calls + 1
                    error("downstream failure")
                end):to_list()
            end)
            assert.is_false(ok)
            assert.is_equal(1, downstream_calls)
        end)

        it("retry_when receives zero-based attempt numbers", function ()
            local attempts = 0
            local observed = {}
            local r = flow.new(function (emit)
                attempts = attempts + 1
                if attempts < 3 then error("retry me", 0) end
                emit(42)
            end):retry_when(function (err, attempt)
                assert.is_equal("retry me", err)
                table.insert(observed, attempt)
                return attempt < 2
            end):to_list()
            assert.is_equal(3, attempts)
            assert.is_equal(2, #observed)
            assert.is_equal(0, observed[1])
            assert.is_equal(1, observed[2])
            assert.is_equal(42, r[1])
        end)

        it("chunked", function ()
            local r = flow.from({ 1, 2, 3, 4, 5 }):chunked(2):to_list()
            assert.is_equal(3, #r)
            assert.is_equal(2, #r[1])
            assert.is_equal(5, r[3][1])
        end)

        it("zip", function ()
            local r = flow.from({ 1, 2, 3 }):zip(flow.from({ 10, 20, 30 }), function (a, b) return a + b end):to_list()
            assert.is_equal(3, #r)
            assert.is_equal(11, r[1])
            assert.is_equal(33, r[3])
        end)

        it("zip stops both sources when first has a pair", function ()
            local cleaned = 0
            local source = flow.new(function (emit)
                async.finally(function ()
                    emit(1)
                    async.await_cancellation()
                end, function () cleaned = cleaned + 1 end)
            end)
            local first = source:zip(source, function (a, b) return a + b end):first()
            assert.is_equal(2, first)
            assert.is_equal(2, cleaned)
        end)

        it(
            "merge propagates a source failure and cancels its sibling",
            luastd_test.runtest(function ()
                local started = async.channel(1)
                local cleaned = false
                local waiting = flow.new(function ()
                    async.finally(function ()
                        started:send(true)
                        async.await_cancellation()
                    end, function () cleaned = true end)
                end)
                local failure = luastd_test.TestException()
                local failing = flow.new(function ()
                    started:receive()
                    error(failure, 0)
                end)
                local err = luastd_test.expect_error(async.try_scope(function ()
                        flow.merge({ waiting, failing }):collect(function () end)
                    end))
                assert.is_true(rawequal(failure, err))
                assert.is_true(cleaned)
            end)
        )

        it("combine", function ()
            local r = flow.from({ 1, 2 }):combine(flow.from({ 10, 20 }), function (a, b) return a + b end):to_list()
            assert.same({ 11, 12, 22 }, r)
        end)

        it("transform_while", function ()
            local r = flow.from({ 1, 2, 3, 4 }):transform_while(function (emit, v)
                if v > 2 then return false end
                emit(v)
                return true
            end):to_list()
            assert.is_equal(2, #r)
            assert.is_equal(1, r[1])
            assert.is_equal(2, r[2])
        end)

        it("conflate retains an ordered subset", function ()
            local r = flow.from({ 1, 2, 3 }):conflate():to_list()
            assert.is_true(#r >= 1 and #r <= 3)
            local previous = 0
            for _, value in ipairs(r) do
                assert.is_true(value > previous and value <= 3)
                previous = value
            end
        end)

        it("flat_map_latest", function ()
            local r = flow.from({ 1, 2 }):flat_map_latest(function (x)
                return flow.from({ x, x * 10 })
            end):to_list()
            assert.is_equal(4, #r)
        end)
    end)

    describe("shared and state flow", function ()
        it("shared flow replays", function ()
            local sf = flow.mutable_shared_flow(1)
            sf:emit(42)
            local r = sf:take(1):to_list()
            assert.is_equal(1, #r)
            assert.is_equal(42, r[1])
        end)

        it("state flow value", function ()
            local sf = flow.mutable_state_flow(0)
            assert.is_equal(0, sf.value)
            sf.value = 5
            assert.is_equal(5, sf.value)
            sf:update(function (x)
                ---@cast x integer
                return x + 1
            end)
            assert.is_equal(6, sf.value)
            assert.is_true(sf:compare_and_set(6, 10))
            assert.is_equal(10, sf.value)
            assert.is_false(sf:compare_and_set(0, 1))
        end)
    end)

    describe("operators", function ()
        it("map", function ()
            local r = flow.from({ 1, 2, 3 }):map(function (x) return x * 2 end):to_list()
            assert.is_equal(3, #r)
            assert.is_equal(4, r[2])
        end)

        it("filter", function ()
            local r = flow.from({ 1, 2, 3, 4 }):filter(function (x) return x % 2 == 0 end):to_list()
            assert.is_equal(2, #r)
            assert.is_equal(2, r[1])
            assert.is_equal(4, r[2])
        end)

        it("take", function ()
            local r = flow.from({ 1, 2, 3, 4 }):take(2):to_list()
            assert.is_equal(2, #r)
            assert.is_equal(1, r[1])
            assert.is_equal(2, r[2])
        end)

        it("transform", function ()
            local r = flow.from({ 1, 2 }):transform(function (emit, x)
                emit(x)
                emit(x * 10)
            end):to_list()
            assert.is_equal(4, #r)
            assert.is_equal(1, r[1])
            assert.is_equal(10, r[2])
        end)

        it("distinct_until_changed", function ()
            local r = flow.from({ 1, 1, 2, 2, 3 }):distinct_until_changed():to_list()
            assert.is_equal(3, #r)
            assert.is_equal(1, r[1])
            assert.is_equal(2, r[2])
            assert.is_equal(3, r[3])
        end)

        it("distinct_until_changed with key", function ()
            local items = { { id = 1 }, { id = 1 }, { id = 2 } }
            local r = flow.from(items):distinct_until_changed(function (x) return x.id end):to_list()
            assert.is_equal(2, #r)
        end)

        it("chain", function ()
            local r = flow.from({ 1, 2, 3, 4, 5 })
                :filter(function (x) return x % 2 == 0 end)
                :map(function (x) return x * 10 end)
                :take(2)
                :to_list()
            assert.is_equal(2, #r)
            assert.is_equal(20, r[1])
            assert.is_equal(40, r[2])
        end)
    end)
end)
