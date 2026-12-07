defmodule Tmp do
  @moduledoc """
  Temporary directories that are monitored and automatically removed.

  `Tmp.dir/1` and `Tmp.dir/2` run your function in the calling process (unless
  `:timeout` is set) and remove the directory immediately when the function
  returns or raises.

  A lightweight, unlinked watcher process monitors the caller so the directory
  is still removed if the caller is brutally killed (`:kill`) or if an external
  process briefly races with `File.rm_rf/1`.

  ## Standalone usage

  No supervisor is required for basic use:

      Tmp.dir(fn tmp_dir_path ->
        file_path = Path.join(tmp_dir_path, "my_file")
        File.write!(file_path, "hello")
        {:ok, :done}
      end)

  ## Supervised usage

  Define a module with `use Tmp` to set defaults (such as `:base_dir`) and track
  active directories in an ETS table for cleanup when the supervisor stops:

      defmodule MyApp.Tmp do
        use Tmp, base_dir: "/tmp/my_app"
      end

  Add it to your supervision tree:

      children = [
        MyApp.Tmp
      ]

  Use it in your code:

      MyApp.Tmp.dir(fn tmp_dir_path ->
        :ok = Path.join(tmp_dir_path, "my_file") |> File.touch()
        {:ok, :done}
      end)
  """

  @default_cleanup_timeout 60_000
  @max_timeout 4_294_967_295
  @initial_retry_delay_ms 10
  @max_retry_delay_ms 250

  @type option ::
          {:base_dir, Path.t() | nil}
          | {:prefix, String.t() | nil}
          | {:timeout, timeout()}
          | {:cleanup_timeout, non_neg_integer()}

  defmacro __using__(opts) do
    default_options = Keyword.take(opts, [:base_dir, :prefix, :timeout, :cleanup_timeout])

    quote do
      use Supervisor

      @default_options unquote(default_options)

      def start_link(opts \\ []) do
        Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
      end

      @impl Supervisor
      def init(_opts) do
        children = [
          {Tmp.Monitor, name: Module.concat(__MODULE__, Monitor)}
        ]

        Supervisor.init(children, strategy: :one_for_one)
      end

      @doc """
      Creates a temporary directory under this module's configured defaults,
      passes its path to `function`, and removes the directory afterwards.

      See `Tmp.dir/2` for available options.
      """
      def dir(function, options \\ []) when is_function(function, 1) and is_list(options) do
        Tmp.dir(__MODULE__, function, Keyword.merge(@default_options, options))
      end
    end
  end

  @doc """
  Creates a temporary directory, passes its path to `function`, and removes the
  directory afterwards.

  Equivalent to `dir(function, [])`. See `dir/2` for details and options.
  """
  @spec dir((Path.t() -> result)) :: result when result: term()
  def dir(function) when is_function(function, 1) do
    run_dir(nil, function, [])
  end

  @doc """
  Creates a temporary directory, passes its path to `function`, and removes the
  directory afterwards.

  Accepts either `(function, options)` for standalone use without a supervisor,
  or `(module, function)` to track the directory under a supervised module that
  uses `Tmp`.

  ## Examples

      Tmp.dir(fn tmp_dir_path ->
        :ok = Path.join(tmp_dir_path, "my_file") |> File.touch()
        1 + 1
      end, prefix: "job")

      Tmp.dir(MyApp.Tmp, fn tmp_dir_path ->
        :ok = Path.join(tmp_dir_path, "my_file") |> File.touch()
      end)

  ## Options

    * `:base_dir` - Parent directory where the temporary directory is created.
      Defaults to `System.tmp_dir!/0` (or the `:base_dir` configured in `use Tmp`).
      Only the created temporary subdirectory is removed.

    * `:prefix` - Optional string prefix for the directory name. Defaults to `nil`.

    * `:timeout` - Maximum time in milliseconds for `function` to complete.
      Defaults to `:infinity`. When `:infinity`, `function` runs in the calling
      process. When a non-negative integer is given, `function` runs in a linked
      child process that is killed on timeout.

    * `:cleanup_timeout` - Maximum time in milliseconds for the background
      watcher to retry removal if `File.rm_rf/1` fails due to a concurrent
      writer (such as an exiting OS subprocess). Defaults to `60_000`.
  """
  @spec dir((Path.t() -> result), [option()]) :: result when result: term()
  @spec dir(module(), (Path.t() -> result)) :: result when result: term()
  def dir(function, options) when is_function(function, 1) and is_list(options) do
    run_dir(nil, function, options)
  end

  def dir(module, function) when is_atom(module) and is_function(function, 1) do
    run_dir(Module.concat(module, Monitor), function, [])
  end

  @doc """
  Creates a temporary directory tracked by `module`'s monitor, passes its path
  to `function`, and removes the directory afterwards.

  See `dir/2` for available options.
  """
  @spec dir(module(), (Path.t() -> result), [option()]) :: result when result: term()
  def dir(module, function, options)
      when is_atom(module) and is_function(function, 1) and is_list(options) do
    run_dir(Module.concat(module, Monitor), function, options)
  end

  defp run_dir(table, function, options) do
    if table, do: Tmp.Monitor.ensure_running!(table)

    base_dir = (Keyword.get(options, :base_dir) || System.tmp_dir!()) |> Path.expand()
    prefix = Keyword.get(options, :prefix)
    timeout = Keyword.get(options, :timeout, :infinity)
    cleanup_timeout = Keyword.get(options, :cleanup_timeout, @default_cleanup_timeout)

    validate_prefix!(prefix)
    validate_timeout!(timeout)
    validate_cleanup_timeout!(cleanup_timeout)

    path = Path.join(base_dir, dirname(prefix))
    ref = make_ref()
    owner = self()

    # Spawn before mkdir_p so a brutal :kill at any point still triggers cleanup.
    watcher = spawn(fn -> watch(owner, ref, path, table, cleanup_timeout) end)

    if table do
      try do
        Tmp.Monitor.register(table, ref, path)
      rescue
        e in ArgumentError ->
          send(watcher, {ref, :done})
          reraise e, __STACKTRACE__
      end
    end

    case File.mkdir_p(path) do
      :ok ->
        try do
          execute(function, path, timeout)
        after
          finish(watcher, ref, path, table)
        end

      {:error, reason} ->
        Tmp.Monitor.unregister(table, ref)
        send(watcher, {ref, :done})

        raise File.Error,
          reason: reason,
          action: "make directory (with -p)",
          path: IO.chardata_to_string(path)
    end
  end

  defp execute(function, path, :infinity), do: function.(path)

  defp execute(function, path, timeout) do
    parent = self()
    ref = make_ref()

    {pid, mon_ref} =
      :erlang.spawn_opt(
        fn ->
          result =
            try do
              {:ok, function.(path)}
            catch
              kind, reason -> {:caught, kind, reason, __STACKTRACE__}
            end

          send(parent, {ref, result})
        end,
        [:link, :monitor]
      )

    receive do
      {^ref, {:ok, value}} ->
        cleanup_child(pid, mon_ref)
        value

      {^ref, {:caught, kind, reason, stacktrace}} ->
        cleanup_child(pid, mon_ref)
        :erlang.raise(kind, reason, stacktrace)

      {:DOWN, ^mon_ref, :process, ^pid, reason} ->
        drain_exit(pid)
        exit(reason)
    after
      timeout ->
        Process.unlink(pid)
        Process.exit(pid, :kill)
        receive do: ({:DOWN, ^mon_ref, :process, ^pid, _} -> :ok)
        drain_exit(pid)
        drain_result(ref)
        exit({:timeout, {__MODULE__, :dir, [timeout]}})
    end
  end

  defp cleanup_child(pid, mon_ref) do
    Process.unlink(pid)
    Process.demonitor(mon_ref, [:flush])
    drain_exit(pid)
  end

  defp drain_exit(pid) do
    receive do
      {:EXIT, ^pid, _} -> :ok
    after
      0 -> :ok
    end
  end

  defp drain_result(ref) do
    receive do
      {^ref, _} -> :ok
    after
      0 -> :ok
    end
  end

  defp finish(watcher, ref, path, table) do
    case remove_now(path) do
      :ok ->
        Tmp.Monitor.unregister(table, ref)
        send(watcher, {ref, :done})

      {:error, _reason} ->
        send(watcher, {ref, :retry})
    end
  end

  defp watch(owner, ref, path, table, cleanup_timeout) do
    mon_ref = Process.monitor(owner)

    receive do
      {^ref, :done} ->
        Process.demonitor(mon_ref, [:flush])
        :ok

      {^ref, :retry} ->
        Process.demonitor(mon_ref, [:flush])
        remove_with_retry(path, cleanup_timeout)
        Tmp.Monitor.unregister(table, ref)

      {:DOWN, ^mon_ref, :process, ^owner, _reason} ->
        remove_with_retry(path, cleanup_timeout)
        Tmp.Monitor.unregister(table, ref)
    end
  end

  defp remove_now(path) do
    case File.rm_rf(path) do
      {:ok, _} -> :ok
      {:error, reason, _file} -> {:error, reason}
    end
  end

  defp remove_with_retry(path, cleanup_timeout) do
    deadline = System.monotonic_time(:millisecond) + cleanup_timeout
    do_remove_with_retry(path, deadline, @initial_retry_delay_ms)
  end

  defp do_remove_with_retry(path, deadline, delay) do
    case remove_now(path) do
      :ok ->
        :ok

      {:error, _reason} ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining > 0 do
          Process.sleep(min(delay, remaining))
          do_remove_with_retry(path, deadline, min(delay * 2, @max_retry_delay_ms))
        else
          :error
        end
    end
  end

  defp validate_prefix!(nil), do: :ok

  defp validate_prefix!(prefix) when is_binary(prefix) do
    if String.contains?(prefix, ["/", "\\", <<0>>]) do
      raise ArgumentError,
            "invalid :prefix option (must not contain path separators or null bytes): #{inspect(prefix)}"
    end

    :ok
  end

  defp validate_prefix!(other) do
    raise ArgumentError, "invalid :prefix option: #{inspect(other)}"
  end

  defp validate_timeout!(:infinity), do: :ok
  defp validate_timeout!(ms) when is_integer(ms) and ms >= 0 and ms <= @max_timeout, do: :ok

  defp validate_timeout!(other) do
    raise ArgumentError, "invalid :timeout option: #{inspect(other)}"
  end

  defp validate_cleanup_timeout!(ms) when is_integer(ms) and ms >= 0, do: :ok

  defp validate_cleanup_timeout!(other) do
    raise ArgumentError, "invalid :cleanup_timeout option: #{inspect(other)}"
  end

  @doc false
  def dirname(nil), do: rand_dirname()
  def dirname(""), do: rand_dirname()
  def dirname(prefix) when is_binary(prefix), do: prefix <> "-" <> rand_dirname()

  @doc false
  def rand_dirname do
    sec = Integer.to_string(:os.system_time(:second))
    rand = 8 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

    sec <> "-" <> rand
  end
end
