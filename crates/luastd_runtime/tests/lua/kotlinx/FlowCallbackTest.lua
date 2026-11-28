-- Port of kotlinx.coroutines' FlowCallbackTest.
local async = require("luastd.async")
local flow = require("luastd.flow")
local luastd_test = require("luastd_test")
local runtest = luastd_test.runtest

-- kotlin: kotlinx-coroutines-core/common/test/flow/channels/FlowCallbackTest.kt@1.11.0
describe("FlowCallbackTest", function ()
    -- adapted: registration must return cleanup. A callback retained after
    -- invalid registration can no longer publish values.
    it(
        "testClosedPrematurely",
        runtest(function ()
            local pushes = async.channel(1)
            local function register_without_cleanup(push)
                pushes:try_send(push)
            end
            ---@diagnostic disable-next-line: param-type-mismatch
            local source = flow.from_callback(register_without_cleanup)
            local failure = luastd_test.expect_error(pcall(function () source:to_list() end))
            assert.is_equal("IllegalState", failure.kind)
            local push = pushes:receive()
            local ok, err = push(1)
            assert.is_false(ok)
            assert.is_equal("ChannelClosed", err.kind)
        end)
    )

    -- adapted: returning cleanup arms it while the flow waits for callbacks.
    it(
        "testNotClosedPrematurely",
        runtest(function (t)
            local cleanups = 0
            local source = flow.from_callback(function (push, close)
                t:expect(1)
                async.launch(function ()
                    t:expect(2)
                    assert.is_true((push(1)))
                    assert.is_true(close())
                end)
                return function () cleanups = cleanups + 1 end
            end)
            assert.same({ 1 }, source:to_list())
            assert.is_equal(1, cleanups)
            t:finish(3)
        end)
    )
end)
