defmodule Tmp.MonitorTest do
  use ExUnit.Case

  defmodule TestTmp do
    use Tmp

    def terminate_monitor do
      Supervisor.terminate_child(__MODULE__, Tmp.Monitor)
    end
  end

  setup do
    start_supervised!({TestTmp, name: TestTmp})
    :ok
  end

  test "deletes all tracked dirs in terminate/2 when monitor stops" do
    pid = self()

    worker =
      spawn(fn ->
        TestTmp.dir(
          fn dir ->
            send(pid, {:tmp_dir, dir})
            Process.sleep(:infinity)
          end,
          prefix: "test_monitor_terminate"
        )
      end)

    assert_receive {:tmp_dir, dir}
    assert File.exists?(dir)

    :ok = TestTmp.terminate_monitor()

    refute File.exists?(dir)
    Process.exit(worker, :kill)
  end

  test "register/3 raises ArgumentError when monitor is not running" do
    assert_raise ArgumentError, ~r/is not running/, fn ->
      Tmp.Monitor.register(Tmp.MonitorTest.NonExistentMonitor, make_ref(), "/tmp/nonexistent")
    end
  end
end
