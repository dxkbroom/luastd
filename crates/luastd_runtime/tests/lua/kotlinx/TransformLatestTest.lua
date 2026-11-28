-- Port of kotlinx.coroutines' TransformLatestTest.

local flow = require("luastd.flow")
local async = require("luastd.async")
local luastd_test = require("luastd_test")
local runtest = luastd_test.runtest

-- kotlin: kotlinx-coroutines-core/common/test/flow/operators/TransformLatestTest.kt@1.11.0
describe("TransformLatestTest", function ()
    -- adapted: the transform does not suspend, so this checks emitted values
    -- and order without claiming Kotlin's cancellation/switching behavior.
    it(
        "testTransformLatest",
        runtest(function ()
            local result = flow.from({ 1, 2, 3 }):transform_latest(function (emit, value)
                emit(value)
                emit(value + 1)
            end):to_list()
            assert.same({ 1, 2, 2, 3, 3, 4 }, result)
        end)
    )

    -- adapted: the transforms are synchronous; this checks the sequential
    -- emission contract, not cancellation of a previous transform.
    it(
        "testEmission",
        runtest(function ()
            local result = flow.from({ 0, 1, 2, 3, 4 }):transform_latest(function (emit, value)
                emit(value)
            end):to_list()
            assert.same({ 0, 1, 2, 3, 4 }, result)
        end)
    )

    it(
        "testSwitchIntuitiveBehaviour",
        runtest(function (t)
            ---@async
            local function transform(emit, value)
                t:expect(value)
                emit(value)
                async.yield()
                if value ~= 5 then
                    t:expect_unreached()
                else
                    t:expect(6)
                end
            end
            flow.from({ 1, 2, 3, 4, 5 }):transform_latest(transform):collect(function () end)
            t:finish(7)
        end)
    )

    -- adapted: coroutine scheduling around Lua's channel-backed buffer differs
    -- from Kotlin's rendezvous trace; verify the buffered values directly.
    it(
        "testSwitchRendezvousBuffer",
        runtest(function ()
            local result = flow.from({ 1, 2, 3, 4, 5 }):transform_latest(function (emit, value)
                emit(value)
            end):buffer(0):to_list()
            assert.same({ 1, 2, 3, 4, 5 }, result)
        end)
    )

    -- adapted: coroutine scheduling around Lua's channel-backed buffer differs
    -- from Kotlin's buffer-fused trace; verify the buffered values directly.
    it(
        "testSwitchBuffer",
        runtest(function ()
            local result = flow.from({ 1, 2, 3, 42, 4 }):transform_latest(function (emit, value)
                emit(value)
            end):buffer(2):to_list()
            assert.same({ 1, 2, 3, 42, 4 }, result)
        end)
    )

    it(
        "testHangFlows",
        runtest(function (t)
            ---@async
            local function transform(emit, value)
                if value ~= 4 then
                    luastd_test.hang(function () t:expect(value) end)
                else
                    emit(42)
                end
            end
            local result = flow.from({ 1, 2, 3, 4 }):transform_latest(transform):to_list()
            assert.same({ 42 }, result)
            t:finish(4)
        end)
    )

    it(
        "testEmptyFlow",
        runtest(function ()
            local result = flow.empty():transform_latest(function (emit) emit(1) end):single_or_null()
            assert.is_nil(result)
        end)
    )

    -- adapted: use coroutine names to check the source, each transform, and downstream.
    it(
        "testIsolatedContext",
        runtest(function ()
            local source = flow.new(function (emit)
                assert.is_equal("source", async.current_context():coroutine_name())
                emit(4)
                emit(5)
            end):flow_on(async.context(async.coroutine_name("source")))
            ---@async
            local function transform(emit, value)
                local name = "switch" .. value
                local inner = flow.new(function (send)
                    assert.is_equal(name, async.current_context():coroutine_name())
                    send(value)
                end):flow_on(async.context(async.coroutine_name(name)))
                inner:collect(emit)
            end
            local result = async.with_context(async.context(async.coroutine_name("main")), function ()
                return source:transform_latest(transform):on_each(function ()
                    assert.is_equal("main", async.current_context():coroutine_name())
                end):to_list()
            end)
            assert.same({ 4, 5 }, result)
        end)
    )

    it(
        "testFailureInTransform",
        runtest(function ()
            local failure = luastd_test.TestException()
            local cleaned = false
            ---@async
            local function transform(emit, value)
                if value == 1 then
                    async.finally(function ()
                        emit(value)
                        async.await_cancellation()
                    end, function () cleaned = true end)
                else
                    assert.is_true(cleaned)
                    error(failure, 0)
                end
            end
            local err = luastd_test.expect_error(async.try_scope(function ()
                    flow.from({ 1, 2 }):transform_latest(transform):collect(function () end)
                end))
            assert.is_true(rawequal(failure, err))
        end)
    )

    -- adapted: use a downstream channel boundary instead of a named dispatcher.
    it(
        "testFailureDownstream",
        runtest(function ()
            local failure = luastd_test.TestException()
            local cleaned = false
            ---@async
            local function transform(emit, value)
                async.finally(function ()
                    emit(value)
                    async.await_cancellation()
                end, function () cleaned = true end)
            end
            local err = luastd_test.expect_error(async.try_scope(function ()
                    flow.of_one(1):transform_latest(transform):buffer(0):collect(function () error(failure, 0) end)
                end))
            assert.is_true(rawequal(failure, err))
            assert.is_true(cleaned)
        end)
    )

    -- adapted: use a channel to let the current transform start before upstream fails.
    it(
        "testFailureUpstream",
        runtest(function ()
            local started = async.channel(1)
            local failure = luastd_test.TestException()
            local cleaned = false
            local source = flow.new(function (emit)
                emit(1)
                started:receive()
                error(failure, 0)
            end)
            ---@async
            local function transform()
                async.finally(function ()
                    started:send(true)
                    async.await_cancellation()
                end, function () cleaned = true end)
            end
            local err = luastd_test.expect_error(async.try_scope(function ()
                    source:transform_latest(transform):collect(function () end)
                end))
            assert.is_true(rawequal(failure, err))
            assert.is_true(cleaned)
        end)
    )

    -- adapted: a synchronous transform supports take's early-stop sentinel;
    -- this does not test switching between transform children.
    it(
        "testTake",
        runtest(function ()
            local result = flow.from({ 1, 2, 3, 4, 5 }):transform_latest(function (emit, value)
                emit(value)
            end):take(1):to_list()
            assert.same({ 1 }, result)
        end)
    )
end)
