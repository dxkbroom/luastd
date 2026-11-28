---@meta luastd.flow

--- Cold flows: lazily-computed asynchronous streams. Nothing runs until a
--- terminal operator collects the flow.
---@class luastd.flow.Flow<T = unknown>
local Flow = {}

---@class luastd.flow
local flow = {}

--- Build a flow whose `body` receives an `emit` function and may suspend.
---@generic T
---@param body async fun(emit: async fun(value: T))
---@return luastd.flow.Flow<T>
function flow.new(body) end

--- Register independently for each collection on the runtime's Lua thread.
--- The registration function runs synchronously and returns an unsubscribe
--- function, which runs once when collection ends. A registration that raises
--- must release any resources it acquired.
---
--- `push` never waits. It returns `false, err` if the 64-slot buffer is full
--- or the subscription has closed. `close` drains accepted values before
--- ending collection, then raises `cause` if one was supplied.
---@generic T
---@param register fun(push: fun(value: T): (boolean, luastd.Error?), close: fun(cause?: luastd.Error): boolean): fun()
---@return luastd.flow.Flow<T>
function flow.from_callback(register) end

--- Build a flow from a table of values.
---@generic T
---@param values table<integer, T>
---@return luastd.flow.Flow<T>
function flow.from(values) end

--- Build an empty flow.
---@generic T
---@return luastd.flow.Flow<T>
function flow.empty() end

--- Build a flow that emits a single value.
---@generic T
---@param value T
---@return luastd.flow.Flow<T>
function flow.of_one(value) end

---@alias luastd.flow.SharingCommand "START" | "STOP" | "STOP_AND_RESET_REPLAY_CACHE"

--- A policy that maps a subscription-count StateFlow to sharing commands.
---@class luastd.flow.SharingStarted
---@field kind                 "eagerly" | "lazily" | "while_subscribed"
---@field stop_timeout_ms      integer?
---@field replay_expiration_ms number?
---@operator eq(luastd.flow.SharingStarted): boolean
local SharingStarted = {}

---@param subscription_count luastd.flow.StateFlow<integer>
---@return luastd.flow.Flow<luastd.flow.SharingCommand>
function SharingStarted:command(subscription_count) end

--- Constructors for built-in sharing policies. `while_subscribed` defaults to
--- an immediate stop and an infinite replay-cache expiration.
---@class luastd.flow.SharingStartedFactory
local sharing_started = {}

---@return luastd.flow.SharingStarted
function sharing_started.eagerly() end

---@return luastd.flow.SharingStarted
function sharing_started.lazily() end

---@param stop_timeout_ms?      integer
---@param replay_expiration_ms? number  Non-negative integer milliseconds or `math.huge`.
---@return luastd.flow.SharingStarted
function sharing_started.while_subscribed(stop_timeout_ms, replay_expiration_ms) end

---@type luastd.flow.SharingStartedFactory
flow.sharing_started = sharing_started

--- Collect every value, calling `fn` for each.
---@async
---@param fn async fun(value: T)
function Flow:collect(fn) end

--- Collect every value with its zero-based index.
---@async
---@param fn async fun(index: integer, value: T)
function Flow:collect_indexed(fn) end

--- Pair each value with its zero-based index.
---@return luastd.flow.Flow<{ index: integer, value: T }>
function Flow:with_index() end

--- Collect all values into a new table or append them to `target`.
---@async
---@overload async fun(self: luastd.flow.Flow<T>): table<integer, T>
---@generic M: table<integer, T>
---@param target M
---@return M
function Flow:to_list(target) end

--- Collect all values into a set table, or add them to `target`.
---@async
---@overload async fun(self: luastd.flow.Flow<T>): table<T, true>
---@generic M: table<T, true>
---@param target M
---@return M
function Flow:to_set(target) end

--- The first value (or first matching `predicate`), then cancel upstream.
---@async
---@param predicate? async fun(value: T): boolean
---@return T
function Flow:first(predicate) end

--- The first value or first predicate match, returning nil if none exists.
---@async
---@param predicate? async fun(value: T): boolean
---@return T?
function Flow:first_or_null(predicate) end

--- Return the only emitted value, or nil when the flow is empty or emits more
--- than one value.
--- Stops collecting as soon as a second value is emitted.
---@async
---@return T?
function Flow:single_or_null() end

--- The single value (or single matching `predicate`).
---@async
---@param predicate? async fun(value: T): boolean
---@return T
function Flow:single(predicate) end

--- The last value.
---@async
---@return T
function Flow:last() end

--- The number of values.
---@async
---@return integer
function Flow:count() end

--- True if all values match.
---@async
---@param predicate async fun(value: T): boolean
---@return boolean
function Flow:all(predicate) end

--- True if any value matches.
---@async
---@param predicate async fun(value: T): boolean
---@return boolean
function Flow:any(predicate) end

--- True if no value matches.
---@async
---@param predicate async fun(value: T): boolean
---@return boolean
function Flow:none(predicate) end

--- Fold with an initial accumulator.
---@async
---@generic U
---@param initial U
---@param op      async fun(acc: U, value: T): U
---@return U
function Flow:fold(initial, op) end

--- Reduce (no initial; errors on empty).
---@async
---@param op async fun(acc: T, value: T): T
---@return T
function Flow:reduce(op) end

--- Build a map from transformed key/value pairs; later duplicate keys replace earlier values.
---@async
---@generic K, V
---@param transform async fun(value: T): K, V
---@return table<K, V>
function Flow:associate(transform) end

--- Add transformed key/value pairs to `target` and return that same table.
---@async
---@generic K, V, M: table<K, V>
---@param target    M
---@param transform async fun(value: T): K, V
---@return M
function Flow:associate_to(target, transform) end

--- Build a map keyed by each value's selected key; later duplicate keys replace earlier values.
---@async
---@generic K, V
---@overload fun(self: luastd.flow.Flow<T>, key_selector: async fun(value: T): K): table<K, T>
---@param key_selector     async fun(value: T): K
---@param value_transform? async fun(value: T): V
---@return table<K, V>
function Flow:associate_by(key_selector, value_transform) end

--- Add values keyed by a selector to `target` and return that same table.
---@async
---@generic K, V, M: table<K, V>
---@overload fun(self: luastd.flow.Flow<T>, target: M, key_selector: async fun(value: T): K): M
---@param target           M
---@param key_selector     async fun(value: T): K
---@param value_transform? async fun(value: T): V
---@return M
function Flow:associate_by_to(target, key_selector, value_transform) end

--- Build a map using each value as its key.
---@async
---@generic V
---@param value_transform async fun(value: T): V
---@return table<T, V>
function Flow:associate_with(value_transform) end

--- Add value-keyed transformed values to `target` and return that same table.
---@async
---@generic M: table<T, V>, V
---@param target          M
---@param value_transform async fun(value: T): V
---@return M
function Flow:associate_with_to(target, value_transform) end

--- Group values by a selected key, preserving source order inside each group.
---@async
---@generic K, V
---@overload fun(self: luastd.flow.Flow<T>, key_selector: async fun(value: T): K): table<K, table<integer, T>>
---@param key_selector     async fun(value: T): K
---@param value_transform? async fun(value: T): V
---@return table<K, table<integer, V>>
function Flow:group_by(key_selector, value_transform) end

--- Add values to groups in `target` and return that same table.
---@async
---@generic K, V, M: table<K, table<integer, V>>
---@overload fun(self: luastd.flow.Flow<T>, target: M, key_selector: async fun(value: T): K): M
---@param target           M
---@param key_selector     async fun(value: T): K
---@param value_transform? async fun(value: T): V
---@return M
function Flow:group_by_to(target, key_selector, value_transform) end

--- Transform each value.
---@generic U
---@param fn async fun(value: T): U
---@return luastd.flow.Flow<U>
function Flow:map(fn) end

--- Transform each value, dropping nil results.
---@generic U
---@param fn async fun(value: T): U?
---@return luastd.flow.Flow<U>
function Flow:map_not_null(fn) end

--- Keep values matching the predicate.
---@param predicate async fun(value: T): boolean
---@return luastd.flow.Flow<T>
function Flow:filter(predicate) end

--- Emit each upstream value and run `fn` with it (side effect).
---@param fn async fun(value: T)
---@return luastd.flow.Flow<T>
function Flow:on_each(fn) end

--- Run `fn` when the flow completes (err is nil on success).
---@param fn async fun(err: any?)
---@return luastd.flow.Flow<T>
function Flow:on_completion(fn) end

--- Run `fn` before collection starts. Its emitter runs in the collecting coroutine.
---@param fn async fun(emit: async fun(value: T))
---@return luastd.flow.Flow<T>
function Flow:on_start(fn) end

--- Run `fn` when the flow completes without emitting any value. Its emitter
--- can supply fallback values from the collecting coroutine.
---@param fn async fun(emit: async fun(value: T))
---@return luastd.flow.Flow<T>
function Flow:on_empty(fn) end

--- Take the first `n` values, then cancel upstream.
---@param n integer
---@return luastd.flow.Flow<T>
function Flow:take(n) end

--- Share this flow in `scope` as a read-only state flow.
--- With `initial`, return immediately and use eager sharing by default.
--- A policy that expires replay resets the state to `initial`.
--- Without an initial value, suspend until the first emission; empty upstream fails.
---@async
---@overload fun<T>(self: luastd.flow.Flow<T>, scope: luastd.async.Scope): luastd.flow.StateFlow<T>
---@generic T
---@param scope    luastd.async.Scope
---@param initial  T
---@param started? luastd.flow.SharingStarted
---@return luastd.flow.StateFlow<T>
function Flow:state_in(scope, initial, started) end

---@class luastd.flow.ShareOptions
---@field replay?  integer
---@field started? luastd.flow.SharingStarted

--- Share this flow in `scope` as a read-only shared flow.
--- The default policy is eager and the default replay count is zero.
---@param scope    luastd.async.Scope
---@param options? luastd.flow.ShareOptions
---@return luastd.flow.SharedFlow<T>
function Flow:share_in(scope, options) end

--- Drop the first `n` values.
---@param n integer
---@return luastd.flow.Flow<T>
function Flow:drop(n) end

--- Drop values while the predicate holds.
---@param predicate async fun(value: T): boolean
---@return luastd.flow.Flow<T>
function Flow:drop_while(predicate) end

--- Take values while the predicate holds.
---@param predicate async fun(value: T): boolean
---@return luastd.flow.Flow<T>
function Flow:take_while(predicate) end

--- Transform with full control over emission.
---@generic U
---@param fn async fun(emit: async fun(value: U), value: T)
---@return luastd.flow.Flow<U>
function Flow:transform(fn) end

--- Emit a value only after `ms` ms without a newer one. A zero timeout passes
--- every value through immediately, without coalescing synchronous emissions.
---@param ms number
---@return luastd.flow.Flow<T>
function Flow:debounce(ms) end

--- Raise a Timeout error if upstream is inactive for `ms` milliseconds.
--- The timeout restarts after each upstream value; `ms <= 0` fails before
--- upstream starts. An upstream error is forwarded unchanged.
---@param ms number
---@return luastd.flow.Flow<T>
function Flow:timeout(ms) end

--- Emit only values distinct from the previous.
---@generic K
---@overload fun(self: luastd.flow.Flow<T>): luastd.flow.Flow<T>
---@overload fun(self: luastd.flow.Flow<T>, key: nil, are_equal: fun(a: T, b: T): boolean): luastd.flow.Flow<T>
---@param key?       fun(value: T): K
---@param are_equal? fun(a: K, b: K): boolean
---@return luastd.flow.Flow<T>
function Flow:distinct_until_changed(key, are_equal) end

--- Apply the coroutine name to upstream. Downstream runs in its own context.
--- The context may not contain a Job.
---@param context luastd.async.CoroutineContext
---@return luastd.flow.Flow<T>
function Flow:flow_on(context) end

--- Check the current coroutine's cancellation state before each emission.
--- Already-cancellable builder flows are returned unchanged.
---@return luastd.flow.Flow<T>
function Flow:cancellable() end

--- Buffer upstream with a channel of capacity `cap` (default 64).
--- `async.CONFLATED` selects capacity one with `DROP_OLDEST`.
---@param cap?      integer
---@param overflow? "SUSPEND" | "DROP_OLDEST" | "DROP_LATEST"
---@return luastd.flow.Flow<T>
function Flow:buffer(cap, overflow) end

--- Catch an error from upstream and optionally emit recovery values.
---@generic U
---@param handler async fun(emit: async fun(value: U), err: any)
---@return luastd.flow.Flow<T | U>
function Flow:catch(handler) end

--- Run `inner` for each value and concatenate its emissions.
---@generic U
---@param fn async fun(value: T): luastd.flow.Flow<U>
---@return luastd.flow.Flow<U>
function Flow:flat_map_concat(fn) end

--- Run `inner` for each value and merge emissions.
---@generic U
---@param fn async fun(value: T): luastd.flow.Flow<U>
---@return luastd.flow.Flow<U>
function Flow:flat_map_merge(fn) end

--- Run `inner` for each value, cancelling the previous inner.
---@generic U
---@param fn async fun(value: T): luastd.flow.Flow<U>
---@return luastd.flow.Flow<U>
function Flow:flat_map_latest(fn) end

--- Transform with cancellation of the previous transform.
---@generic U
---@param fn async fun(emit: async fun(value: U), value: T)
---@return luastd.flow.Flow<U>
function Flow:transform_latest(fn) end

--- Transform while `fn` returns true.
---@generic U
---@param fn async fun(emit: async fun(value: U), value: T): boolean?
---@return luastd.flow.Flow<U>
function Flow:transform_while(fn) end

--- Emit running accumulator, starting with `initial`.
---@generic U
---@param initial U
---@param op      async fun(acc: U, value: T): U
---@return luastd.flow.Flow<U>
function Flow:scan(initial, op) end

--- Retry the flow up to `n` times on error.
---@param n?         integer
---@param predicate? async fun(cause: any): boolean Retry only when this returns true.
---@return luastd.flow.Flow<T>
function Flow:retry(n, predicate) end

--- Retry after upstream errors while `predicate(cause, attempt)` returns true.
--- The first attempt number is 0. Errors raised by downstream callbacks are never retried.
---@param predicate async fun(cause: any, attempt: integer): boolean
---@return luastd.flow.Flow<T>
function Flow:retry_when(predicate) end

--- Group values into chunks of `size`.
---@param size integer
---@return luastd.flow.Flow<table<integer, T>>
function Flow:chunked(size) end

--- Keep the latest value when the collector is slower than upstream.
---@return luastd.flow.Flow<T>
function Flow:conflate() end

--- Collect with cancellation of the previous collector when a new value arrives.
---@async
---@param fn async fun(value: T)
function Flow:collect_latest(fn) end

--- Pair values from two flows by index as they arrive. Cancel the remaining
--- input when no further pair is possible and wait for its cleanup.
---@generic U, R
---@overload fun(self: luastd.flow.Flow<T>, other: luastd.flow.Flow<U>): luastd.flow.Flow<{ T, U }>
---@param other      luastd.flow.Flow<U>
---@param transform? async fun(a: T, b: U): R
---@return luastd.flow.Flow<R>
function Flow:zip(other, transform) end

--- Combine latest values from two flows.
---@generic U, R
---@overload fun(self: luastd.flow.Flow<T>, other: luastd.flow.Flow<U>): luastd.flow.Flow<{ T, U }>
---@param other      luastd.flow.Flow<U>
---@param transform? async fun(a: T, b: U): R
---@return luastd.flow.Flow<R>
function Flow:combine(other, transform) end

--- Merge several flows into one. A cancelled input leaves other inputs running.
--- A failing input stops the merge and cancels its other inputs.
---@generic T
---@param flows luastd.flow.Flow<T>[]
---@return luastd.flow.Flow<T>
function flow.merge(flows) end

--- Merge another flow into this one.
---@param other luastd.flow.Flow<T>
---@return luastd.flow.Flow<T>
function Flow:merge(other) end

--- A hot flow that replays the last `replay` values to new subscribers.
---@class luastd.flow.SharedFlow<T = unknown>: luastd.flow.Flow<T>
local SharedFlow = {}

---@class luastd.flow.ReplayCache<T>: { [integer]: T }
---@field n? integer

--- Snapshot of the current replay buffer. `n` preserves its size when values are `nil`.
---@type luastd.flow.ReplayCache<T>
SharedFlow.replay_cache = {}

--- Number of active collectors.
---@type integer
SharedFlow.subscription_count = 0

--- Mutable shared flow surface; `share_in` returns only the read-only SharedFlow.
---@class luastd.flow.MutableSharedFlow<T = unknown>: luastd.flow.SharedFlow<T>
local MutableSharedFlow = {}

--- Emit a value to all subscribers. Blocked emitters are admitted in wait order.
---@async
---@param value T
function MutableSharedFlow:emit(value) end

--- Try to emit without suspending.
---@param value T
---@return boolean
function MutableSharedFlow:try_emit(value) end

--- Clear values available to future subscribers without changing active collectors.
function MutableSharedFlow:reset_replay_cache() end

--- Run `action` after a collector subscribes and before replayed values are delivered.
---@param action async fun(emit: async fun(value: T))
---@return luastd.flow.SharedFlow<T>
function SharedFlow:on_subscription(action) end

--- The underlying flow (for chaining).
---@return luastd.flow.Flow<T>
function SharedFlow:as_shared_flow() end

--- Create a mutable shared flow.
---@generic T
---@param replay?       integer
---@param extra_buffer? integer
---@param on_overflow?  "SUSPEND" | "DROP_OLDEST" | "DROP_LATEST"
---@return luastd.flow.MutableSharedFlow<T>
function flow.mutable_shared_flow(replay, extra_buffer, on_overflow) end

--- A read-only state flow holding a single state value.
---@class luastd.flow.StateFlow<T = unknown>: luastd.flow.SharedFlow<T>
local StateFlow = {}

--- The current state value.
---@type T
StateFlow.value = nil

--- A mutable state flow with one current state value.
---@class luastd.flow.MutableStateFlow<T = unknown>: luastd.flow.StateFlow<T>
local MutableStateFlow = {}

---@type T
MutableStateFlow.value = nil

--- Set the current value.
---@param value T
function MutableStateFlow:set_value(value) end

--- Update the state with `fn(old)`.
---@param fn fun(old: T): T
function MutableStateFlow:update(fn) end

--- Set the state if it equals `old`.
---@param old T
---@param new T
---@return boolean
function MutableStateFlow:compare_and_set(old, new) end

--- Create a mutable state flow seeded with `initial`.
---@generic T
---@param initial T
---@return luastd.flow.MutableStateFlow<T>
function flow.mutable_state_flow(initial) end

return flow
