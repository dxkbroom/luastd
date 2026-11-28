---
status: accepted
---

# Use Kotlin coroutine tests to specify luastd async and Flow behavior

luastd uses kotlinx.coroutines 1.11.0 as a behavioral reference for structured
concurrency. We port behaviors that callers can observe and adapt the tests to
Lua values, explicit scopes, and the runtime's single-threaded executor. Cases
whose assertions depend on Kotlin-specific machinery receive a precise
`not-applicable` or `deprecated` reason. The port inventory has no deferred,
todo, or missing cases at the end of this review.

## Runtime model

[ADR 0002](0002-one-thread-per-lua-state.md) and
[ADR 0003](0003-runtime-owns-a-current-thread-executor.md) define one Lua thread
of execution at a time on a runtime-owned executor. Jobs may suspend and
interleave. Rust hosts can hand events to that executor from elsewhere and
invoke Lua callbacks on the Lua thread. Coroutine names are execution metadata
and work with this model.

A scope owns the lifetime of its children. An ordinary child failure cancels
the owning scope and siblings. A supervisor isolates sibling failures, and
unhandled launch failures are reported by the runtime. A failure in the body of
a supervisor scope still reaches its caller. Cancellation starts with the
owning job and reaches the affected work at cancellation points. Cleanup can
suspend through `async.finally`. Lua `pcall` and Flow's `catch` propagate the
current coroutine's cancellation under
[ADR 0005](0005-runtime-replaces-pcall-with-cancellation-aware-versions.md).
Ordinary failures retain their structured error identity under
[ADR 0006](0006-structured-errors-travel-as-mlua-errors.md).

Cancelling a channel drops its buffered values and ends ordinary iteration.
Cancelling the coroutine doing the iteration propagates coroutine cancellation.
An explicit ordinary close error still reaches the iterator after buffered
values have been consumed.

We use nested scopes for linked supervision. For example, a component can cancel
its own supervisor scope and run its cleanup while the parent remains active.
The detached `async.supervisor_job()` remains available for explicitly owned
background work. The parent-failure tests observe the original error at the
owning scope and observe child cancellation by joining its Job. That gives each
failure and cancellation an unambiguous place to be handled.

## Waiting on jobs and deferred results

`async.await_all(deferreds)` accepts a dense array. It validates the array
before starting work, starts its lazy deferreds, and waits for all inputs
concurrently. On success it returns the first value from each deferred in array
order, preserving the positions of `nil` results. A failed or cancelled input
can end the wait while earlier inputs are still pending. Scope ownership governs
what happens to the remaining jobs after failure. `async.join_all(...)` still
joins jobs in argument order, following Kotlin's `joinAll` contract. See
[ADR 0007](0007-one-canonical-form-per-operation.md) and
[ADR 0008](0008-wait-with-async-await-and-recover-with-try-forms.md).

```lua
local ready = async.completable_deferred()
local read = async.async_lazy(function ()
    async.await(ready)
    return "read"
end)
local open = async.async_lazy(function ()
    ready:complete(true)
    return "open"
end)

local first, second = async.await_all({ read, open })
```

Both jobs can now make progress when one waits for the other to start. The port
also covers completed deferreds, exceptional deferreds, duplicate inputs,
cancellation of the waiter, and ordered results.

## Selection

A `SelectClause<R...>` describes one operation and a handler. Constructing it
is synchronous. Selection registers the operations, chooses one winner,
withdraws the other registrations, and runs the selected handler in the
selecting Lua coroutine. The handler may suspend and its results become the
results of `select`. The same clause can be used in multiple selections, with
a fresh wait per invocation.

```lua
local result = async.select(
    shutdown:on_receive(function () return "stop" end),
    commands:on_receive(function (command) return handle(command) end),
    async.on_timeout(250, function () return "idle" end)
)
```

The supported operations are channel send, receive, and closure-reporting
receive, job join, deferred await, and timers. A zero or negative timer is
immediately ready. `select` checks ready clauses in argument order.
`select_unbiased` shuffles that order for each invocation. Closing a channel
wakes parked operations. A plain receive clause raises the close error after
the buffer drains, while `on_receive_catching` passes a closure result to its
handler. A cancelled selecting coroutine still follows ADR 0005.

Only the winning operation commits. A losing receive leaves the value
available. A losing send leaves no message behind. Two selectors on a
rendezvous channel can commit together, one sending and one receiving. Losing
registrations are withdrawn before the Lua handler runs, so closing a losing
channel during a suspended handler cannot invalidate the winner. Racing separate
jobs that perform normal sends or receives would allow more than one operation
to commit before the caller sees a result.

Lua libraries can return existing clauses from their own functions. A wrapper
around a receive can decode a message in the selected handler, which keeps the
decode and other effects after selection. Rust hosts can define a native clause
with `luastd_runtime::select_clause` and the `SelectWait` trait. The factory
creates a wait for each selection. `poll_commit` returns pending after
registering a wakeup and leaving the resource available. Readiness commits the
operation and supplies the handler's arguments or an error. Dropping a wait
withdraws its registration. The runtime can enforce these semantics for its own
channels, and host resources implement the same contract.

## Flow cancellation and context

Cold flows run per collection. `zip` pairs incrementally and stops once no
further pair is possible. For example, pairing two diagnostic labels with a
live sensor stream produces two readings and closes the sensor subscription
without waiting for a third reading. Source and downstream errors stop the
other work, and cleanup finishes before the collection returns. The pairing
preserves `nil` values.

`merge` owns independent inputs. When one input cancels itself, the other
inputs can keep producing. An ordinary source failure stops the merge and its
other inputs. The operator counts input completion even on cancellation.
The ports exercise early termination, sibling cleanup, and error identity for
`zip`, `merge`, and `transform_latest`. The concat port checks that a
suspended inner collection keeps later inner flows from starting. The identity
pipe ports observe cancellation from the lifetime handles at both ends.

A `flow_on` boundary applies the supplied coroutine name to its upstream
segment. At emission, the downstream callback sees its own name. Source cleanup
recovers the upstream name after a downstream error, and the caller recovers its
original name when collection ends. The existing Job and cancellation token
remain in force across the name change. A Flow context accepts coroutine names
and rejects a context containing a Job. This keeps lifetime ownership with the
collecting scope.

```kotlin
withContext(CoroutineName("render")) {
    messages.map { decode(it) }
        .flowOn(CoroutineName("decode"))
        .collect { render(it) }
}
```

```lua
async.with_context(async.context(async.coroutine_name("render")), function ()
    messages:map(decode)
        :flow_on(async.context(async.coroutine_name("decode")))
        :collect(render)
end)
```

`on_start` and `on_empty` both receive an emitter. The hook can emit from its
collecting coroutine, including across a suspension. Emission from a separately
launched coroutine raises `IllegalState` before the downstream collector is
entered. This protects sequential collectors from concurrent entry and lets
`on_empty` supply a fallback value through the same rule as `on_start`.

## Callback-backed flows

`flow.from_callback(register)` converts a multi-event callback subscription
into a cold Flow. The synchronous registration gets a non-suspending `push`
and a `close` function and returns a cleanup function. Each collection has its
own registration. A full 64-slot buffer is reported to the callback through
`push`. Explicit close drains accepted events, including `nil`, before
returning or raising the close cause. Completion, early termination, failure,
and cancellation all unregister once. Late callback invocations see the closed
subscription after cleanup begins.

```kotlin
val changes = callbackFlow {
    val unsubscribe = watcher.subscribe(
        onChange = { change -> trySend(change) },
        onClose = { close() }
    )
    awaitClose { unsubscribe() }
}
```

```lua
local changes = flow.from_callback(function (push, close)
    return watcher:subscribe(push, close)
end)
local next_change = changes:first()
```

Kotlin keeps the producer block open with `awaitClose`. luastd assigns that
wait and cleanup to the Flow adapter itself. Returning without cleanup raises
`IllegalState`. A registration that raises is responsible for releasing any
resources it acquired before raising.

## Sharing and backpressure

`share_in(scope, { replay = n, started = policy })` returns a read-only
SharedFlow. `state_in(scope, initial, started)` returns a read-only StateFlow
immediately and begins with the supplied state. The form `state_in(scope)`
waits for the first upstream value and fails if upstream is empty. The default
policy for both operators is eager.

`lazily()` starts at the first subscription. A collector can subscribe and
leave before the sharing job is scheduled and still trigger startup.
`while_subscribed(stop_timeout_ms, replay_expiration_ms)` starts when the
first subscriber arrives and stops after the last subscriber leaves and the
stop delay expires. A subscriber that returns during the grace period can reuse
the running producer. A restart waits for the prior producer's cleanup.
Replay expiry clears SharedFlow's replay cache and resets StateFlow to its
initial value. The sharing job belongs to the supplied scope and reports
ordinary failures through its owner. The last state or replay remains
available after an upstream failure.

For a Git status badge and sidebar, sharing gives both views one watcher and
one result stream. Each view manages its own collection job. A five-second
grace period bridges view switches, and an immediate replay expiry after stop
forces a refresh the next time a view subscribes.

```lua
local status = git_status_updates(repo):share_in(plugin_scope, {
    replay = 1,
    started = flow.sharing_started.while_subscribed(5000, 0),
})
```

SharedFlow uses a bounded sequence with per-subscriber positions. The replay
window and unread subscriber values can share storage. At capacity, the overflow
policy determines whether to suspend or drop. With `SUSPEND`, already-blocked
emitters are admitted in the order in which they began waiting. Cancellation
withdraws an emitter that has yet to commit. Consuming a value or removing a
subscriber can free capacity and admit the queued values. The rendezvous form
waits for its participating subscribers to take each emission. StateFlow
adds equality conflation, including the case where a collector skips over an
intermediate update and the latest value equals the last value it saw.

Upstream buffering and the sharing buffer have independent capacity. The
sharing APIs accept built-in policies. Arbitrary command flows based on
subscription counts would introduce a public extension protocol and additional
ownership and cleanup rules.

## Why some upstream tests do not apply

The index records status and rationale at the case level. These are the main
families of exclusions across the Kotlin inventory. A case may touch more than
one family.

- **Dispatcher and platform behavior.** Tests that require dispatcher objects,
  dispatcher switching, unconfined or undispatched execution, limited
  parallelism, cross-thread resumption, dispatcher-specific scheduling order,
  or a Kotlin compiler regression target machinery outside luastd's runtime
  model. Coroutine names replace dispatcher names in adapted tests where the
  observable contract is context isolation. True dispatcher migration remains
  a separate assertion.
- **Cancellation handling and ownership.** Kotlin code can catch
  `CancellationException`, continue in the same coroutine, and inspect or
  replace its cause. Some tests also require atomic startup, an exception chain
  on a cancelled deferred, or manually completing a linked Job. luastd scopes,
  cancellation points, `async.finally`, and joining a cancelled job cover the
  portable ownership behavior. The exact Kotlin exception-recovery and
  cause-chain assertions are outside ADR 0005.
- **Managed continuations and internal machinery.** Raw
  `suspendCancellableCoroutine` registration and resumption, continuation
  implementation lifecycles, internal flow-scope markers and abort exceptions,
  internal completion representations, and Kotlin's legacy select builders
  exercise Kotlin implementation contracts. Lua and Rust expose structured
  jobs, Flow operators and native select waits with their own lifetime rules.
- **Language-level surfaces.** Reified types, generic array specialization,
  Kotlin `Duration` conversion, Kotlin iterator and interface delegation
  protocols, and overload-resolution checks have language-specific
  assertions. Adaptations use Lua numbers, tables, opaque handles and result
  packs where those support the same behavior.
- **API boundaries for channels and flows.** Some tests require a particular
  builder, specialized overload, completion hook, user-managed continuation,
  or undelivered-element callback. Cases stay outside the portable contract
  when the assertion is specifically about that surface. For hot flows, the
  reviewed boundary includes custom sharing commands and implicit
  `buffer(...).shareIn(...)` fusion. Lua ports cover subscriber lifetime
  and backpressure through explicit policies and buffer settings.
- **Deprecated Kotlin APIs.** Deprecated tests retain their explicit
  `deprecated` status. Examples include legacy broadcast-channel surfaces and
  `Mutex.onLock`, which Kotlin deprecated without replacement.
  This status records the upstream API decision separately from applicability.

A Kotlin-only mechanism can still carry a portable requirement. For example,
a test named for a dispatcher may really need to check only that the collector
keeps its context. A test named for an exception handler may really need to
check that the owner gets the original error. In those cases we prefer a named
adaptation that asserts the Lua behavior and states the difference. Test names
and source ordering mirror the upstream inventory.

## Coverage and maintenance

The pinned [Kotlin test source](https://github.com/Kotlin/kotlinx.coroutines/tree/1.11.0/kotlinx-coroutines-core/common/test)
and the [Lua port directory](../../crates/luastd_runtime/tests/lua/kotlinx/)
are the source for the case inventory. At the end of the review the report
counted 375 direct ports, 517 adapted ports, 37 deprecated cases, and 378
not-applicable cases. It counted zero deferred, zero todo, and zero missing
cases. This records the disposition of the pinned inventory. The per-case
notes explain why each exclusion was made.

Use `mise run kotlin:check --check --deprecated` to verify the inventory and
`mise run kotlin:report --defer --todo --json` to inspect unresolved cases.
A future change to the runtime contract can make an exclusion suitable for a
port. A future upstream release can add cases or change the status of its own
APIs. Review those changes against the API and lifetime decisions recorded
here.
