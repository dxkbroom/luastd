-- Port of kotlinx.coroutines' FlowScopeTest.
-- Cancellation/scope semantics differ in the single-threaded runtime.
-- kotlin: kotlinx-coroutines-core/common/test/flow/internal/FlowScopeTest.kt@1.11.0
describe("FlowScopeTest", function ()
    -- not-applicable: Kotlin's internal flowScope propagates child cancellation
    -- based on exception identity and lets callers catch cancellation. Lua
    -- tests the cancellation of individual operators under ADR 0005.
    pending("testCancellation")
    pending("testCancellationWithChildCancelled")
    pending("testCancellationWithSuspensionPoint")
    pending("testNestedScopes")
end)
