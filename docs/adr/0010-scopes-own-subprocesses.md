---
status: accepted
---

# Scopes own subprocesses

A subprocess belongs to the scope that launches it, including the implicit
runtime root. Scope exit closes its process pipes and terminates and reaps
any remaining direct children before publishing the scope's result. This
lets a host replace a search or leave a screen without waiting for an
abandoned command or its output consumer.

Use `async.with_timeout` around launch, I/O, and waiting when those operations
share a deadline. A timeout while waiting on a process owned by an outer
scope interrupts the waiter and leaves the child under its original owner.
An exit status describes the operating system's child result. The scope
reports its deadline through the existing `Timeout` error.
