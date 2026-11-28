-- Port of kotlinx.coroutines' ZipTest.
local async = require("luastd.async")
local flow = require("luastd.flow")
local luastd_test = require("luastd_test")
local runtest = luastd_test.runtest

---@param values  table<integer, string | integer>
---@param cleanup fun()
local function hanging_source(values, cleanup)
    return flow.new(function (emit)
        async.finally(function ()
            for _, value in ipairs(values) do
                emit(value)
            end
            async.await_cancellation()
        end, cleanup)
    end)
end

-- kotlin: kotlinx-coroutines-core/common/test/flow/operators/ZipTest.kt@1.11.0
describe("ZipTest", function ()
    it(
        "testZip",
        runtest(function ()
            local first = flow.from({ "a", "b", "c" })
            local second = flow.from({ 1, 2, 3 })
            local result = first:zip(second, function (a, b) return a .. b end):to_list()
            assert.same({ "a1", "b2", "c3" }, result)
        end)
    )

    it(
        "testUnevenZip",
        runtest(function ()
            local first = flow.from({ "a", "b", "c", "d", "e" })
            local second = flow.from({ 1, 2, 3 })
            local forward = first:zip(second, function (a, b) return a .. b end):to_list()
            local reverse = second:zip(first, function (a, b) return b .. a end):to_list()
            assert.same({ "a1", "b2", "c3" }, forward)
            assert.same({ "a1", "b2", "c3" }, reverse)
        end)
    )

    it(
        "testEmptyFlows",
        runtest(function ()
            local result = flow.empty():zip(flow.empty(), function (a, b) return a .. b end):to_list()
            assert.same({}, result)
        end)
    )

    it(
        "testEmpty",
        runtest(function ()
            local result = flow.empty():zip(flow.from({ 1 }), function (a, _b) return a end):to_list()
            assert.same({}, result)
        end)
    )

    it(
        "testEmptyOther",
        runtest(function ()
            local result = flow.from({ "a" }):zip(flow.empty(), function (a, _b) return a end):to_list()
            assert.same({}, result)
        end)
    )

    -- adapted: a callback-built flow emits nil directly; Kotlin's String? plus
    -- rendering is represented with Lua's literal "null".
    it(
        "testNulls",
        runtest(function ()
            local first = flow.new(function (emit)
                emit("a")
                emit(nil)
                emit(nil)
                emit("d")
            end)
            local result = first:zip(flow.from({ 1, 2, 3 }), function (value, number)
                return (value == nil and "null" or value) .. tostring(number)
            end):to_list()
            assert.same({ "a1", "null2", "null3" }, result)
        end)
    )

    -- adapted: a callback-built flow emits nil directly; Kotlin's String plus
    -- rendering is represented with Lua's literal "null".
    it(
        "testNullsOther",
        runtest(function ()
            local second = flow.new(function (emit)
                emit(1)
                emit(nil)
                emit(nil)
                emit(2)
            end)
            local result = flow.from({ "a", "b", "c" }):zip(second, function (value, number)
                return value .. (number == nil and "null" or tostring(number))
            end):to_list()
            assert.same({ "a1", "bnull", "cnull" }, result)
        end)
    )

    -- adapted: check the paired output and cleanup of the input that stays open.
    it(
        "testCancelWhenFlowIsDone",
        runtest(function ()
            local closed = false
            local live = hanging_source({ "a", "b" }, function () closed = true end)
            local result = flow.from({ "1", "2" }):zip(live, function (a, b) return a .. b end):to_list()
            assert.same({ "1a", "2b" }, result)
            assert.is_true(closed)
        end)
    )

    -- adapted: verify that a third emission blocks and is cancelled.
    it(
        "testCancelWhenFlowIsDone2",
        runtest(function ()
            local closed, accepted_third = false, false
            local left = flow.new(function (emit)
                async.finally(function ()
                    emit("1")
                    emit("2")
                    emit("3")
                    accepted_third = true
                end, function () closed = true end)
            end)
            local result = left:zip(flow.from({ "a", "b" }), function (a, b) return a .. b end):to_list()
            assert.same({ "1a", "2b" }, result)
            assert.is_false(accepted_third)
            assert.is_true(closed)
        end)
    )

    it(
        "testCancelWhenFlowIsDoneReversed",
        runtest(function ()
            local closed = false
            local live = hanging_source({ "1", "2" }, function () closed = true end)
            local finite = flow.new(function (emit)
                emit("a")
                emit("b")
                async.yield()
            end)
            local result = finite:zip(live, function (a, b) return a .. b end):to_list()
            assert.same({ "a1", "b2" }, result)
            assert.is_true(closed)
        end)
    )

    -- adapted: assert names at each boundary without relying on dispatcher order.
    it(
        "testContextIsIsolatedReversed",
        runtest(function ()
            local function named_source(value, source_name, operator_name)
                return flow.new(function (emit)
                    assert.is_equal(source_name, async.current_context():coroutine_name())
                    emit(value)
                    assert.is_equal(source_name, async.current_context():coroutine_name())
                end):flow_on(async.context(async.coroutine_name(source_name))):on_each(function ()
                    assert.is_equal(operator_name, async.current_context():coroutine_name())
                end):flow_on(async.context(async.coroutine_name(operator_name)))
            end
            local first = named_source("a", "first", "with")
            local second = named_source(1, "second", "nested")
            local result = async.with_context(async.context(async.coroutine_name("main")), function ()
                return first:zip(second, function (a, b)
                    assert.is_equal("main", async.current_context():coroutine_name())
                    return a .. b
                end):single()
            end)
            assert.is_equal("a1", result)
        end)
    )

    -- adapted: assert cleanup of both inputs without relying on dispatcher order.
    it(
        "testErrorInDownstreamCancelsUpstream",
        runtest(function ()
            local left_closed, right_closed = false, false
            local left = hanging_source({ "a" }, function () left_closed = true end)
            local right = hanging_source({ 1 }, function () right_closed = true end)
            local failure = luastd_test.TestException()
            local err = luastd_test.expect_error(async.try_scope(function ()
                    left:zip(right):collect(function () error(failure, 0) end)
                end))
            assert.is_true(rawequal(failure, err))
            assert.is_true(left_closed and right_closed)
        end)
    )

    -- adapted: observe the original error and sibling cleanup without flow_on.
    it(
        "testErrorCancelsSibling",
        runtest(function ()
            local left_closed = false
            local left = hanging_source({ "a" }, function () left_closed = true end)
            local failure = luastd_test.TestException()
            local right = flow.new(function (emit)
                emit(1)
                error(failure, 0)
            end)
            local err = luastd_test.expect_error(async.try_scope(function ()
                    left:zip(right):collect(function () end)
                end))
            assert.is_true(rawequal(failure, err))
            assert.is_true(left_closed)
        end)
    )

    -- adapted: observe cancellation by joining the collector job (ADR 0005).
    it(
        "testCancellationUpstream",
        runtest(function ()
            local right_closed, delivered = false, false
            local left = flow.new(function (emit)
                emit(1)
                async.current():cancel()
                async.ensure_active()
            end)
            local right = hanging_source({ 1 }, function () right_closed = true end)
            local collector = async.launch(function ()
                left:zip(right):collect(function () delivered = true end)
            end)
            async.join(collector)
            assert.is_true(collector:is_cancelled())
            assert.is_true(delivered and right_closed)
        end)
    )

    -- adapted: cancel at a downstream suspension and join the collector (ADR 0005).
    it(
        "testCancellationDownstream",
        runtest(function ()
            local left_closed, right_closed = false, false
            local left = hanging_source({ "a" }, function () left_closed = true end)
            local right = hanging_source({ 1 }, function () right_closed = true end)
            local collector = async.launch(function ()
                ---@async
                local function cancel_collection()
                    async.current():cancel()
                    async.yield()
                end
                left:zip(right):collect(cancel_collection)
            end)
            async.join(collector)
            assert.is_true(collector:is_cancelled())
            assert.is_true(left_closed and right_closed)
        end)
    )

    it(
        "testCancellationOfCollector",
        runtest(function ()
            local closed = false
            local left = hanging_source({ "1" }, function () closed = true end)
            local right = flow.new(function (emit)
                emit("2")
                async.yield()
            end)
            local result = left:zip(right, function (a, b) return a .. b end):to_list()
            assert.same({ "12" }, result)
            assert.is_true(closed)
        end)
    )
end)
