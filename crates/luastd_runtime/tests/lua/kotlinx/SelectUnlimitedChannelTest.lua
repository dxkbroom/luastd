-- kotlin: kotlinx-coroutines-core/common/test/selects/SelectUnlimitedChannelTest.kt@1.11.0
local async = require("luastd.async")
local luastd_test = require("luastd_test")
local runtest = luastd_test.runtest

describe("SelectUnlimitedChannelTest", function ()
    it(
        "testSelectSendWhenClosed",
        runtest(function ()
            local channel = async.channel(async.UNLIMITED)
            channel:close()
            local err = luastd_test.expect_error(pcall(function ()
                    async.select(channel:on_send(1, function () error("closed send committed") end))
                end))
            assert.is_equal("ChannelClosed", err.kind)
        end)
    )
end)
