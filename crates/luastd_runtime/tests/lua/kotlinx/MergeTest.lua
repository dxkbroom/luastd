-- Port of kotlinx.coroutines' MergeTest.
---@diagnostic disable: await-in-sync

local async = require("luastd.async")
local flow = require("luastd.flow")
local runtest = require("luastd_test").runtest

local function named_source(name)
    return flow.new(function (emit)
        emit(async.current_context():coroutine_name())
    end):flow_on(async.context(async.coroutine_name(name)))
end

-- kotlin: kotlinx-coroutines-core/common/test/flow/operators/MergeTest.kt@1.11.0
describe("MergeTest", function ()
    it("testMerge", function ()
        local r = flow.merge({ flow.from({ 1, 2 }), flow.from({ 3, 4 }) }):to_list()
        assert.is_equal(4, #r)
    end)

    it("testSingle", function ()
        local r = flow.merge({ flow.from({ 1, 2 }) }):to_list()
        assert.is_equal(2, #r)
        assert.is_equal(1, r[1])
    end)

    -- adapted: collect into a counted table so a nil emission has a position.
    it(
        "testNulls",
        runtest(function ()
            local values, count = {}, 0
            flow.merge({ flow.of_one(1), flow.of_one(nil), flow.of_one(2) }):collect(function (value)
                count = count + 1
                values[count] = value
            end)
            assert.is_equal(3, count)
            assert.is_equal(1, values[1])
            assert.is_nil(values[2])
            assert.is_equal(2, values[3])
        end)
    )

    -- adapted: verify the source coroutine name under a differently named merge.
    it(
        "testContext",
        runtest(function ()
            local result = flow.merge({ named_source("source") })
                :flow_on(async.context(async.coroutine_name("merge")))
                :to_list()
            assert.same({ "source" }, result)
        end)
    )

    local function expect_surviving_source(buffered)
        local closed = false
        local cancelled = flow.new(function (emit)
            async.finally(function ()
                emit(1)
                async.yield()
                async.current():cancel()
                async.ensure_active()
            end, function () closed = true end)
        end)
        local surviving = flow.new(function (emit)
            for _ = 1, 5 do
                emit(1)
                async.yield()
            end
        end)
        local merged = flow.merge({ cancelled, surviving })
        if buffered then merged = merged:buffer(0) end
        assert.same({ 1, 1, 1, 1, 1, 1 }, merged:to_list())
        assert.is_true(closed)
    end

    -- adapted: explicitly cancel the producing Lua job (ADR 0005).
    it("testOneSourceCancelled", runtest(function () expect_surviving_source(false) end))

    -- adapted: add a separate downstream buffer to exercise non-fused collection.
    it("testOneSourceCancelledNonFused", runtest(function () expect_surviving_source(true) end))

    -- adapted: check the context of each source without assuming interleaving.
    it(
        "testIsolatedContext",
        runtest(function ()
            local result = flow.merge({ named_source("one"), named_source("two") })
                :flow_on(async.context(async.coroutine_name("merge")))
                :to_list()
            table.sort(result)
            assert.same({ "one", "two" }, result)
        end)
    )
end)
