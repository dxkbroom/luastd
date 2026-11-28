-- kotlin: kotlinx-coroutines-core/common/test/flow/operators/FlatMapConcatTest.kt@1.11.0
local async = require("luastd.async")
local flow = require("luastd.flow")
local runtest = require("luastd_test").runtest

describe("FlatMapConcatTest", function ()
    -- adapted: wait for the first item before cancelling the collector.
    it(
        "testFlatMapConcurrency",
        runtest(function ()
            local received = async.channel(1)
            local started = 0
            local collector = async.launch(function ()
                local result = flow.from({ 1, 2, 3 }):flat_map_concat(function (value)
                    return flow.new(function (emit)
                        started = started + 1
                        emit(value)
                        async.await_cancellation()
                    end)
                end)
                result:collect(function (value) received:send(value) end)
            end)
            assert.is_equal(1, received:receive())
            assert.is_equal(1, started)
            collector:cancel()
            async.join(collector)
            assert.is_equal(1, started)
        end)
    )

    it(
        "testFlatMap",
        runtest(function ()
            local values = {}
            for i = 1, 100 do
                values[i] = i
            end
            local result = flow.from(values):flat_map_concat(function (value)
                local inner = {}
                for i = 1, value do
                    inner[i] = i
                end
                return flow.from(inner)
            end):to_list()
            assert.is_equal(5050, #result)
            local sum = 0
            for _, value in ipairs(result) do
                sum = sum + value
            end
            assert.is_equal(171700, sum)
            assert.is_equal(1, result[1])
            assert.is_equal(100, result[#result])
        end)
    )

    it(
        "testSingle",
        runtest(function ()
            local values = {}
            for i = 0, 99 do
                values[#values + 1] = i
            end
            local result = flow.from(values):flat_map_concat(function (value)
                if value == 99 then return flow.of_one(42) end
                return flow.empty()
            end):single()
            assert.is_equal(42, result)
        end)
    )

    -- adapted: Lua arrays cannot represent embedded nils reliably; collect and
    -- assert each emission position directly, including nil values.
    it(
        "testNulls",
        runtest(function ()
            local source = flow.new(function (emit)
                emit(1)
                emit(nil)
                emit(2)
            end)
            local count = 0
            source:flat_map_concat(function ()
                return flow.new(function (emit)
                    emit(1)
                    emit(nil)
                    emit(nil)
                    emit(2)
                end)
            end):collect(function (value)
                count = count + 1
                local position = (count - 1) % 4
                if position == 0 then
                    assert.is_equal(1, value)
                elseif position == 3 then
                    assert.is_equal(2, value)
                else
                    assert.is_nil(value)
                end
            end)
            assert.is_equal(12, count)
        end)
    )

    -- adapted: use coroutine names to check mapper and inner collection context.
    it(
        "testContext",
        runtest(function ()
            local captured = {}
            local source = flow.of_one(1):flow_on(async.context(async.coroutine_name("source")))
            local mapped = source:flat_map_concat(function (value)
                captured[#captured + 1] = async.current_context():coroutine_name()
                return flow.new(function (emit)
                    captured[#captured + 1] = async.current_context():coroutine_name()
                    emit(value)
                end)
            end)
            assert.is_equal(1, mapped:flow_on(async.context(async.coroutine_name("one"))):single())
            assert.is_equal(1, mapped:flow_on(async.context(async.coroutine_name("two"))):single())
            assert.same({ "one", "one", "two", "two" }, captured)
        end)
    )

    -- adapted: check the effective coroutine name at each boundary.
    it(
        "testIsolatedContext",
        runtest(function ()
            local source = flow.of_one(1):flow_on(async.context(async.coroutine_name("source")))
            local inner = source:flat_map_concat(function (value)
                return flow.new(function (emit)
                    assert.is_equal("inner", async.current_context():coroutine_name())
                    emit(value)
                end)
            end):flow_on(async.context(async.coroutine_name("inner")))
            local outer = inner:flat_map_concat(function (value)
                return flow.new(function (emit)
                    assert.is_equal("outer", async.current_context():coroutine_name())
                    emit(value)
                end)
            end):flow_on(async.context(async.coroutine_name("outer")))
            assert.is_equal(1, outer:single())
        end)
    )
end)
