# Changelog

## v0.4.1

* Drain late `{ref, result}` messages on `:timeout` boundary races to prevent stray mailbox messages in callers.
* Use atomic `:erlang.spawn_opt/2` (`[:link, :monitor]`) for finite `:timeout` execution so immediate child exits always propagate their exact exit reason rather than `:noproc`.
* Handle `Tmp.Monitor` restart races during ETS registration so `Tmp.dir` never continues without an active watcher and ETS entry.
* Expand `:base_dir` via `Path.expand/1` so cleanup is unaffected by `File.cd!/1`.
* Validate `:prefix` (reject path separators, null bytes, and non-binaries) and enforce Erlang's maximum `:timeout` value (`4_294_967_295` ms).
* Enforce 90% minimum test coverage in Mix and CI, and expand tests for background retries and timeout edge cases.

## v0.4.0

* Re-architect `Tmp` to remove the singleton `Tmp.Monitor` mailbox bottleneck and `Tmp.Worker` GenServer.
* Run `function.(dir)` inline in the calling process when `:timeout` is `:infinity`, preserving `self()`, process dictionary, test stubs/allowances, and original exceptions/stacktraces.
* Clean up directories directly in the calling process on normal return and error paths, in parallel across all schedulers.
* Replace `Tmp.Monitor` per-call `GenServer.call` and `File.rm_rf!` with a lock-free ETS table (`write_concurrency: true`, `decentralized_counters: true`) for graceful shutdown cleanup.
* Add a per-call lightweight unlinked watcher with exponential retry backoff (`:cleanup_timeout`, default `60_000ms`) for brutal kills (`:kill`) and races with exiting OS subprocesses.
* Add standalone `Tmp.dir/1` and `Tmp.dir/2` that work without a supervisor.
* Kill timed-out work when `:timeout` expires instead of leaving it running.
* Increase random directory suffix entropy from 5 bytes to 8 bytes.
* Breaking: require Elixir `~> 1.14`, remove `Tmp.Worker`, raise `ArgumentError` (instead of `MatchError`) when a supervised module's monitor is not running, and run `function` in the caller process when `:timeout` is `:infinity`.

## v0.3.1

* Raise if no Monitor process running
* Update ex_doc to 0.36
* Update dependencies
* Add more tests
* Documentation updates

## v0.3.0

* Breaking: Tmp is no longer an application, it's now a supervisor that you can add to your application's supervision tree, see the updated README for more information.
* Breaking: Removed `keep` functionality. (If required it's best to handle this in your own code)

## v0.2.0


* Remove `:dirname` option in favor of always random dirnames, and add `:prefix` option instead.
* Remove usage of `keep.()` function and use `Tmp.keep()` instead to keep the temporary directory

