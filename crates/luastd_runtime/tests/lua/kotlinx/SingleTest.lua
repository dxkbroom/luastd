-- kotlin: kotlinx-coroutines-core/common/test/flow/terminal/SingleTest.kt@1.11.0
local async = require("luastd.async")
local flow = require("luastd.flow")
local runtest = require("luastd_test").runtest
local luastd_test = require("luastd_test")

describe("SingleTest", function ()
    it(
        "testSingle",
        runtest(function ()
            local source = flow.of_one(239)
            assert.is_equal(239, source:single())
            assert.is_equal(239, source:single_or_null())
        end)
    )

    -- adapted: luastd's single() raises a string error instead of
    -- IllegalArgumentException; single_or_null() still returns nil on multiples.
    it(
        "testMultipleValues",
        runtest(function ()
            local source = flow.from({ 239, 240 })
            local ok = pcall(function () source:single() end)
            assert.is_false(ok)
            assert.is_nil(source:single_or_null())
        end)
    )

    -- adapted: single() raises a string error instead of NoSuchElementException.
    it(
        "testNoValues",
        runtest(function ()
            local source = flow.empty()
            local ok = pcall(function () source:single() end)
            assert.is_false(ok)
            assert.is_nil(source:single_or_null())
        end)
    )

    it(
        "testException",
        runtest(function ()
            local failure = luastd_test.TestException()
            local source = flow.new(function () error(failure) end)
            for _, terminal in ipairs({ "single", "single_or_null" }) do
                local ok, err = pcall(function () source[terminal](source) end)
                assert.is_false(ok)
                assert.is_true(rawequal(failure, err))
            end
        end)
    )

    it(
        "testExceptionAfterValue",
        runtest(function ()
            local failure = luastd_test.TestException()
            local source = flow.new(function (emit)
                emit(1)
                error(failure)
            end)
            for _, terminal in ipairs({ "single", "single_or_null" }) do
                local ok, err = pcall(function () source[terminal](source) end)
                assert.is_false(ok)
                assert.is_true(rawequal(failure, err))
            end
        end)
    )

    it(
        "testNullableSingle",
        runtest(function ()
            assert.is_equal(1, flow.of_one(1):single())
            assert.is_nil(flow.of_one(nil):single())
            local ok = pcall(function () flow.empty():single() end)
            assert.is_false(ok)

            assert.is_equal(1, flow.of_one(1):single_or_null())
            assert.is_nil(flow.of_one(nil):single_or_null())
            assert.is_nil(flow.empty():single_or_null())
        end)
    )

    -- adapted: Lua tables serve as reference objects; failures still identify
    -- multiple values, while single_or_null() represents both cases as nil.
    it(
        "testBadClass",
        runtest(function ()
            local instance = {}
            local source = flow.of_one(instance)
            assert.is_true(rawequal(instance, source:single()))
            assert.is_true(rawequal(instance, source:single_or_null()))

            local multiple = flow.from({ instance, {} })
            local ok = pcall(function () multiple:single() end)
            assert.is_false(ok)
            assert.is_nil(multiple:single_or_null())
        end)
    )

    it(
        "testSingleNoWait",
        runtest(function ()
            local source = flow.new(function (emit)
                emit(1)
                emit(2)
                async.await_cancellation()
            end)
            assert.is_nil(source:single_or_null())
        end)
    )
end)
