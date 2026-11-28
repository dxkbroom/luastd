-- kotlin: kotlinx-coroutines-core/common/test/selects/SelectBiasTest.kt@1.11.0
local async = require("luastd.async")
local runtest = require("luastd_test").runtest

describe("SelectBiasTest", function ()
    ---@async
    local function check_order(select_clause, unbiased)
        local first = async.async(function () return 1 end)
        local second = async.async(function () return 2 end)
        async.join_all(first, second)
        local counts = { 0, 0 }
        local one = async.on_await(first, function (value) return value end)
        local two = async.on_await(second, function (value) return value end)
        for _ = 1, 1000 do
            local value = select_clause(one, two)
            counts[value] = counts[value] + 1
        end
        if unbiased then
            assert.is_true(counts[1] >= 250 and counts[2] >= 250)
        else
            assert.same({ 1000, 0 }, counts)
        end
    end

    -- adapted: join both inputs before testing clause priority.
    it("testBiased", runtest(function () check_order(async.select, false) end))

    -- adapted: sample shuffled ordering across already-ready inputs.
    it("testUnbiased", runtest(function () check_order(async.select_unbiased, true) end))
end)
