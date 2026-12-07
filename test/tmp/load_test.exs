defmodule Tmp.LoadTest do
  use ExUnit.Case, async: true

  defmodule TestTmp do
    use Tmp
  end

  @job_count 10_000

  setup do
    start_supervised!({TestTmp, name: TestTmp})
    :ok
  end

  test "handles #{@job_count} concurrent jobs without bottleneck or leftover dirs" do
    monitor_pid = Process.whereis(Module.concat(TestTmp, Monitor))

    task_results =
      Task.async_stream(
        1..@job_count,
        fn _ ->
          TestTmp.dir(
            fn tmp_dir ->
              assert Path.basename(tmp_dir) =~ ~r/^load_test-\d+-[a-f0-9]{16}$/
              file_path = Path.join(tmp_dir, "test_file")
              File.write!(file_path, "test content")
              assert File.read!(file_path) == "test content"
              :ok
            end,
            prefix: "load_test"
          )
        end,
        max_concurrency: System.schedulers_online() * 2,
        timeout: :infinity
      )
      |> Enum.to_list()

    assert Enum.count(task_results) == @job_count
    assert Enum.all?(task_results, &match?({:ok, :ok}, &1))

    # Cleanup runs inline in each caller, so all directories are already gone
    # and Tmp.Monitor never accumulated a mailbox backlog.
    assert Path.wildcard(Path.join(System.tmp_dir!(), "load_test-*")) == []
    assert :ets.tab2list(Module.concat(TestTmp, Monitor)) == []
    assert Process.info(monitor_pid, :message_queue_len) == {:message_queue_len, 0}
  end
end
