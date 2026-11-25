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

    -- adapted: no single_or_null terminal exists; an empty result list verifies
    -- that the transform emits nothing for an empty source.
    it(
        "testEmptyFlow",
        runtest(function ()
            local result = flow.empty():transform_latest(function (emit) emit(1) end):to_list()
            assert.same({}, result)
        end)
    )

    -- defer: per-transform coroutine contexts are not represented by this operator.
    pending("testIsolatedContext")

    -- defer: these cases depend on failures and cancellation across concurrent
    -- transform/upstream/downstream coroutines.
    pending("testFailureInTransform")
    pending("testFailureDownstream")
    pending("testFailureUpstream")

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
