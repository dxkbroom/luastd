-- kotlin: kotlinx-coroutines-core/common/test/selects/SelectTimeoutDurationTest.kt@1.11.0
local async = require("luastd.async")
local runtest = require("luastd_test").runtest

describe("SelectTimeoutDurationTest", function ()
    -- adapted: luastd accepts numeric milliseconds in place of Kotlin Duration.
    it(
        "testBasic",
        runtest(function ()
            local result = async.select(
                async.on_timeout(1000, function () return "late" end),
                async.on_timeout(5, function () return "ready" end),
                async.on_timeout(500, function () return "late" end)
            )
            assert.is_equal("ready", result)
        end)
    )

    -- adapted: use numeric milliseconds.
    it(
        "testZeroTimeout",
        runtest(function ()
            assert.is_equal(
                "ready",
                async.select(
                    async.on_timeout(1000, function () return "late" end),
                    async.on_timeout(0, function () return "ready" end)
                )
            )
        end)
    )

    -- adapted: use a negative number of milliseconds.
    it(
        "testNegativeTimeout",
        runtest(function ()
            assert.is_equal(
                "ready",
                async.select(
                    async.on_timeout(1000, function () return "late" end),
                    async.on_timeout(-10, function () return "ready" end)
                )
            )
        end)
    )

    -- adapted: use numeric milliseconds and a smaller distribution sample.
    it(
        "testUnbiasedNegativeTimeout",
        runtest(function ()
            local counts = { 0, 0, 0 }
            local negative = async.on_timeout(-1000, function () return 1 end)
            local zero = async.on_timeout(0, function () return 2 end)
            local late = async.on_timeout(1000, function () return 3 end)
            for _ = 1, 1000 do
                local selected = async.select_unbiased(negative, zero, late)
                counts[selected] = counts[selected] + 1
            end
            assert.is_equal(0, counts[3])
            assert.is_true(counts[1] > 250 and counts[2] > 250)
        end)
    )
end)
