defmodule Tmp.Monitor do
  @moduledoc """
  Tracks active temporary directories in a lock-free ETS table so they are
  removed when the supervisor terminates.

  Started automatically by modules that `use Tmp`. Direct use is not needed.
  """

  use GenServer

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options) do
    name = Keyword.fetch!(options, :name)
    GenServer.start_link(__MODULE__, name, name: name)
  end

  @doc false
  @spec ensure_running!(atom()) :: :ok
  def ensure_running!(table) when is_atom(table) do
    if :ets.whereis(table) == :undefined do
      raise not_running_error(table)
    end

    :ok
  end

  @doc false
  @spec register(atom(), reference(), Path.t()) :: :ok
  def register(table, ref, path) when is_atom(table) do
    :ets.insert(table, {ref, path})
    :ok
  rescue
    ArgumentError ->
      try do
        :ets.insert(table, {ref, path})
        :ok
      rescue
        ArgumentError ->
          raise not_running_error(table)
      end
  end

  defp not_running_error(table) do
    %ArgumentError{
      message:
        "Tmp monitor #{inspect(table)} is not running. " <>
          "Add its Tmp module to your supervision tree or call Tmp.dir/1,2 directly."
    }
  end

  @doc false
  @spec unregister(atom() | nil, reference()) :: :ok
  def unregister(nil, _ref), do: :ok

  def unregister(table, ref) when is_atom(table) do
    :ets.delete(table, ref)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl GenServer
  def init(name) do
    Process.flag(:trap_exit, true)

    table =
      :ets.new(name, [
        :named_table,
        :public,
        :set,
        write_concurrency: true,
        decentralized_counters: true
      ])

    {:ok, table}
  end

  @impl GenServer
  def terminate(_reason, table) do
    table
    |> :ets.tab2list()
    |> Enum.each(fn {_ref, dir} -> File.rm_rf(dir) end)

    :ok
  end
end
