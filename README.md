# Tmp

[![test](https://github.com/preciz/tmp/actions/workflows/test.yml/badge.svg)](https://github.com/preciz/tmp/actions/workflows/test.yml)

Temporary directories that are monitored and automatically removed in Elixir.

## Design

- **No central bottleneck**: `Tmp.dir` runs your function in the calling process (unless `:timeout` is set) and removes the directory in parallel on return or error.
- **Safe against brutal kills and races**: A lightweight, unlinked watcher process monitors the caller so the directory is still removed if the caller receives `:kill`, or if an external OS subprocess briefly races with `File.rm_rf/1`.
- **Optional supervision**: Call `Tmp.dir/1,2` directly with zero setup, or `use Tmp` in a supervision tree to configure defaults and track active directories in a lock-free ETS table for shutdown cleanup.

## Installation

Add `tmp` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:tmp, "~> 0.4.1"}
  ]
end
```

## Standalone Usage

No supervisor is required:

```elixir
Tmp.dir(fn tmp_dir_path ->
  file_path = Path.join(tmp_dir_path, "my_file")
  File.write!(file_path, "hello")
  Enum.sum([1, 2, 3])
end)
# => 6
```

## Supervised Usage

Define a module with `use Tmp` to set defaults (such as `:base_dir`) and clean up any active directories when the supervisor stops:

```elixir
defmodule MyApp.Tmp do
  use Tmp, base_dir: "/tmp/my_app"
end
```

Add it to your supervision tree:

```elixir
children = [
  MyApp.Tmp
]
```

Use it in your code:

```elixir
MyApp.Tmp.dir(fn tmp_dir_path ->
  file_path = Path.join(tmp_dir_path, "my_file")
  File.touch!(file_path)
  2 + 2
end, prefix: "my_app")
# => 4
```

## Options

`Tmp.dir/2` and `MyApp.Tmp.dir/2` accept the following options:

- `:prefix` - Optional prefix for the temporary directory name. Defaults to `nil`.
- `:base_dir` - Parent directory for the temporary directory. Defaults to `System.tmp_dir!/0` (or the `:base_dir` configured in `use Tmp`).
- `:timeout` - Timeout in milliseconds for the function to finish. Defaults to `:infinity`. When `:infinity`, the function runs in the calling process. When an integer is given, the function runs in a linked child process that is killed on timeout.
- `:cleanup_timeout` - Maximum time in milliseconds for the background watcher to retry removal if `File.rm_rf/1` hits a transient race. Defaults to `60_000`.

## Docs

Documentation is available at [https://hexdocs.pm/tmp](https://hexdocs.pm/tmp).

## License

Tmp is [MIT licensed](LICENSE).
