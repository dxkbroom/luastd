-- Port of kotlinx.coroutines' OnStartTest.
local async = require("luastd.async")
local flow = require("luastd.flow")
local luastd_test = require("luastd_test")
local runtest = luastd_test.runtest

-- kotlin: kotlinx-coroutines-core/common/test/flow/operators/OnStartTest.kt@1.11.0
describe("OnStartTest", function ()
    it(
        "testEmitExample",
        runtest(function ()
            local result = flow.from({ "a", "b", "c" })
                :on_start(function (emit) emit("Begin") end)
                :to_list()
            assert.same({ "Begin", "a", "b", "c" }, result)
        end)
    )

    it(
        "testTransparencyViolation",
        runtest(function ()
            local source = flow.empty():on_start(function (emit)
                async.scope(function (scope)
                    scope:launch(function ()
                        local err = luastd_test.expect_error(pcall(emit, 1))
                        assert.is_equal("IllegalState", err.kind)
                    end)
                end)
            end)
            assert.is_nil(source:single_or_null())
        end)
    )
end)
