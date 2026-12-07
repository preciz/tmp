defmodule TmpTest do
  use ExUnit.Case, async: true

  defmodule TestTmp do
    use Tmp
  end

  setup do
    start_supervised!({TestTmp, name: TestTmp})
    :ok
  end

  defp wait_until(fun, timeout_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(10)
        do_wait_until(fun, deadline)
      else
        false
      end
    end
  end

  defp write_until(dir, deadline, n) do
    if System.monotonic_time(:millisecond) < deadline do
      File.write(Path.join(dir, "file-#{n}"), "x")
      Process.sleep(5)
      write_until(dir, deadline, n + 1)
    end
  end

  test "deletes dir immediately before returning" do
    {file_path, tmp_dir_path} =
      TestTmp.dir(
        fn tmp_dir_path ->
          assert String.starts_with?(Path.basename(tmp_dir_path), "test_delete_dir-")
          file_path = Path.join(tmp_dir_path, "my_file")
          :ok = File.touch(file_path)
          assert File.exists?(file_path)
          {file_path, tmp_dir_path}
        end,
        prefix: "test_delete_dir"
      )

    refute File.exists?(file_path)
    refute File.exists?(tmp_dir_path)
  end

  test "returns the value from the function" do
    assert 4 == TestTmp.dir(fn _ -> 2 + 2 end, prefix: "test_return_value")
  end

  test "runs function in the calling process when timeout is :infinity" do
    caller = self()
    Process.put(:tmp_test_marker, :present)

    {inside_pid, marker, dir} =
      TestTmp.dir(
        fn tmp_dir_path ->
          assert File.exists?(tmp_dir_path)
          assert Path.dirname(tmp_dir_path) == System.tmp_dir!()
          {self(), Process.get(:tmp_test_marker), tmp_dir_path}
        end,
        prefix: "test_caller_context"
      )

    assert inside_pid == caller
    assert marker == :present
    refute File.exists?(dir)
  end

  test "works standalone without a supervisor" do
    dir =
      Tmp.dir(
        fn path ->
          file = Path.join(path, "standalone.txt")
          File.write!(file, "ok")
          assert File.read!(file) == "ok"
          path
        end,
        prefix: "standalone"
      )

    assert String.starts_with?(Path.basename(dir), "standalone-")
    refute File.exists?(dir)
  end

  test "works standalone with 1-arity Tmp.dir/1" do
    dir =
      Tmp.dir(fn path ->
        assert File.exists?(path)
        path
      end)

    refute File.exists?(dir)
  end

  test "deletes dir and preserves original exception on raise" do
    parent = self()

    assert_raise RuntimeError, "boom", fn ->
      TestTmp.dir(
        fn dir ->
          send(parent, {:dir, dir})
          File.touch!(Path.join(dir, "a"))
          raise "boom"
        end,
        prefix: "test_raise"
      )
    end

    assert_receive {:dir, dir}
    refute File.exists?(dir)
  end

  test "deletes dir and preserves throw" do
    parent = self()

    thrown =
      catch_throw(
        TestTmp.dir(
          fn dir ->
            send(parent, {:dir, dir})
            throw(:my_ball)
          end,
          prefix: "test_throw"
        )
      )

    assert thrown == :my_ball
    assert_receive {:dir, dir}
    refute File.exists?(dir)
  end

  test "runs successfully when base_dir does not exist" do
    uid = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
    base_dir = Path.join(System.tmp_dir!(), uid)

    assert :ok ==
             TestTmp.dir(fn path -> File.touch(Path.join(path, "a")) end,
               base_dir: base_dir,
               prefix: "test_base_dir"
             )

    File.rmdir!(base_dir)
  end

  test "raises File.Error and cleans up ETS entry when base_dir is a file" do
    uid = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
    file_as_base = Path.join(System.tmp_dir!(), "tmp_file_base_#{uid}")
    File.write!(file_as_base, "")

    try do
      assert_raise File.Error, fn ->
        TestTmp.dir(fn _ -> :ok end, base_dir: file_as_base, prefix: "bad_base")
      end

      assert :ets.tab2list(Module.concat(TestTmp, Monitor)) == []
    after
      File.rm(file_as_base)
    end
  end

  test "removes directory when caller is brutally killed" do
    test_pid = self()

    pid =
      spawn(fn ->
        TestTmp.dir(
          fn tmp_dir_path ->
            File.write!(Path.join(tmp_dir_path, "data"), "123")
            send(test_pid, {:tmp_dir_path, tmp_dir_path})
            Process.sleep(:infinity)
          end,
          prefix: "test_parent_exit"
        )
      end)

    assert_receive {:tmp_dir_path, tmp_dir_path}
    assert File.exists?(tmp_dir_path)
    assert Process.alive?(pid)

    Process.exit(pid, :kill)

    assert wait_until(fn -> not File.exists?(tmp_dir_path) end)
    assert wait_until(fn -> :ets.tab2list(Module.concat(TestTmp, Monitor)) == [] end)
  end

  test "removes directory and keeps monitor alive when a straggler writes during cleanup" do
    test_pid = self()
    monitor_pid = Process.whereis(Module.concat(TestTmp, Monitor))

    pid =
      spawn(fn ->
        TestTmp.dir(
          fn dir ->
            send(test_pid, {:dir, dir})
            Process.sleep(:infinity)
          end,
          prefix: "test_straggler",
          cleanup_timeout: 5_000
        )
      end)

    assert_receive {:dir, dir}

    deadline = System.monotonic_time(:millisecond) + 250
    straggler = Task.async(fn -> write_until(dir, deadline, 1) end)

    Process.exit(pid, :kill)
    Task.await(straggler)

    assert wait_until(fn -> not File.exists?(dir) end)
    assert Process.whereis(Module.concat(TestTmp, Monitor)) == monitor_pid
    assert Process.info(monitor_pid, :message_queue_len) == {:message_queue_len, 0}
  end

  test "retries removal in background when normal cleanup races with a straggler" do
    monitor_pid = Process.whereis(Module.concat(TestTmp, Monitor))
    parent = self()

    dir =
      TestTmp.dir(
        fn dir ->
          deadline = System.monotonic_time(:millisecond) + 200
          straggler = Task.async(fn -> write_until(dir, deadline, 1) end)
          send(parent, {:straggler, straggler})
          dir
        end,
        prefix: "test_normal_straggler",
        cleanup_timeout: 5_000
      )

    assert_receive {:straggler, straggler}
    Task.await(straggler)

    assert wait_until(fn -> not File.exists?(dir) end)
    assert Process.whereis(Module.concat(TestTmp, Monitor)) == monitor_pid
  end

  test "retries removal in background when initial rm_rf fails" do
    {dir, locked_dir} =
      TestTmp.dir(
        fn dir ->
          locked_dir = Path.join(dir, "locked")
          File.mkdir_p!(locked_dir)
          File.write!(Path.join(locked_dir, "file"), "x")
          File.chmod!(locked_dir, 0o500)
          {dir, locked_dir}
        end,
        prefix: "test_retry_rm_rf",
        cleanup_timeout: 5_000
      )

    try do
      assert File.exists?(dir)
      Process.sleep(30)
      assert File.exists?(dir)

      File.chmod!(locked_dir, 0o700)

      assert wait_until(fn -> not File.exists?(dir) end)
      assert wait_until(fn -> :ets.tab2list(Module.concat(TestTmp, Monitor)) == [] end)
    after
      if File.exists?(locked_dir), do: File.chmod(locked_dir, 0o700)
      File.rm_rf(dir)
    end
  end

  test "stops retrying and unregisters when cleanup_timeout expires" do
    {dir, locked_dir} =
      TestTmp.dir(
        fn dir ->
          locked_dir = Path.join(dir, "locked")
          File.mkdir_p!(locked_dir)
          File.write!(Path.join(locked_dir, "file"), "x")
          File.chmod!(locked_dir, 0o500)
          {dir, locked_dir}
        end,
        prefix: "test_cleanup_timeout",
        cleanup_timeout: 20
      )

    try do
      assert wait_until(fn -> :ets.tab2list(Module.concat(TestTmp, Monitor)) == [] end)
      assert File.exists?(dir)
    after
      File.chmod(locked_dir, 0o700)
      File.rm_rf(dir)
    end
  end

  test "two Tmp Supervisors can be started and used independently" do
    defmodule TestTmp1 do
      use Tmp
    end

    defmodule TestTmp2 do
      use Tmp
    end

    start_supervised!({TestTmp1, name: TestTmp1})
    start_supervised!({TestTmp2, name: TestTmp2})

    tmp1_dir =
      TestTmp1.dir(
        fn path ->
          assert File.exists?(path)
          path
        end,
        prefix: "test_tmp1"
      )

    tmp2_dir =
      TestTmp2.dir(
        fn path ->
          assert File.exists?(path)
          path
        end,
        prefix: "test_tmp2"
      )

    assert tmp1_dir != tmp2_dir
    refute File.exists?(tmp1_dir)
    refute File.exists?(tmp2_dir)
  end

  test "temporary directory name has correct format with prefix" do
    TestTmp.dir(
      fn tmp_dir_path ->
        dir_name = Path.basename(tmp_dir_path)
        assert String.starts_with?(dir_name, "test_prefix-")
        [prefix, timestamp, random] = String.split(dir_name, "-")
        assert prefix == "test_prefix"
        {timestamp_int, ""} = Integer.parse(timestamp)
        assert is_integer(timestamp_int)
        assert String.match?(random, ~r/^[a-f0-9]{16}$/)
      end,
      prefix: "test_prefix"
    )
  end

  test "respects timeout option, kills timed-out work, and removes directory" do
    parent = self()

    reason =
      catch_exit(
        TestTmp.dir(
          fn dir ->
            send(parent, {:timed_out_task, self(), dir})
            Process.sleep(:infinity)
          end,
          timeout: 50,
          prefix: "test_timeout"
        )
      )

    assert {:timeout, {Tmp, :dir, [50]}} = reason
    assert_receive {:timed_out_task, task_pid, dir}
    refute Process.alive?(task_pid)
    refute File.exists?(dir)
  end

  test "timeout option returns value and leaves no stray EXIT when caller traps exits" do
    Process.flag(:trap_exit, true)

    assert :ok == TestTmp.dir(fn _ -> :ok end, timeout: 1_000, prefix: "test_timeout_ok")

    refute_receive {:EXIT, _, _}, 50
  end

  test "timeout option preserves exceptions raised inside function" do
    assert_raise ArgumentError, "bad arg", fn ->
      TestTmp.dir(fn _ -> raise ArgumentError, "bad arg" end, timeout: 1_000)
    end
  end

  test "timeout option propagates exit and removes directory when child is brutally killed" do
    Process.flag(:trap_exit, true)
    parent = self()

    reason =
      catch_exit(
        TestTmp.dir(
          fn dir ->
            send(parent, {:dir, dir})
            Process.exit(self(), :kill)
            Process.sleep(:infinity)
          end,
          timeout: 1_000,
          prefix: "test_timeout_kill"
        )
      )

    assert reason == :killed
    assert_receive {:dir, dir}
    refute File.exists?(dir)
    refute_receive {:EXIT, _, _}, 50
  end

  test "timeout option propagates exact exit reason under concurrent immediate child kills" do
    results =
      1..100
      |> Task.async_stream(
        fn _ ->
          Process.flag(:trap_exit, true)

          reason =
            catch_exit(
              TestTmp.dir(
                fn _ ->
                  Process.exit(self(), :kill)
                  Process.sleep(:infinity)
                end,
                timeout: 1_000,
                prefix: "test_concurrent_kill"
              )
            )

          {reason, Process.info(self(), :messages)}
        end,
        max_concurrency: 20
      )
      |> Enum.to_list()

    assert Enum.all?(results, &match?({:ok, {:killed, {:messages, []}}}, &1))
  end

  test "timeout boundary race leaves no stray messages in caller mailbox" do
    Process.flag(:trap_exit, true)

    for i <- 1..200 do
      sleep_ms = rem(i, 3)
      timeout_ms = rem(i, 2)

      try do
        TestTmp.dir(
          fn dir ->
            File.write!(Path.join(dir, "f"), "v")
            if sleep_ms > 0, do: Process.sleep(sleep_ms)
            :done
          end,
          timeout: timeout_ms,
          prefix: "test_timeout_race"
        )
      catch
        :exit, {:timeout, {Tmp, :dir, [^timeout_ms]}} -> :ok
      end
    end

    Process.sleep(50)
    assert Process.info(self(), :messages) == {:messages, []}
  end

  test "uses base_dir option when provided" do
    custom_base_dir = Path.join(System.tmp_dir!(), "custom_base_dir")
    File.mkdir_p!(custom_base_dir)

    dir =
      TestTmp.dir(
        fn tmp_dir_path ->
          assert String.starts_with?(tmp_dir_path, custom_base_dir)
          assert File.exists?(tmp_dir_path)
          tmp_dir_path
        end,
        base_dir: custom_base_dir,
        prefix: "test_custom_base_dir"
      )

    refute File.exists?(dir)
  end

  test "expands relative base_dir to an absolute path" do
    uid = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
    abs_base = Path.join(System.tmp_dir!(), "tmp_rel_base_#{uid}")
    File.mkdir_p!(abs_base)

    ups = File.cwd!() |> Path.split() |> tl() |> Enum.map(fn _ -> ".." end)
    rel_base = Path.join(ups ++ [Path.relative_to(abs_base, "/")])
    assert Path.type(rel_base) == :relative

    try do
      dir =
        TestTmp.dir(
          fn tmp_dir_path ->
            assert Path.type(tmp_dir_path) == :absolute
            assert Path.dirname(tmp_dir_path) == abs_base
            assert File.exists?(tmp_dir_path)
            tmp_dir_path
          end,
          base_dir: rel_base,
          prefix: "test_rel_base"
        )

      refute File.exists?(dir)
    after
      File.rm_rf(abs_base)
    end
  end

  test "uses base_dir from use Tmp when set" do
    defmodule CustomBaseDirTmp do
      use Tmp, base_dir: Path.join(System.tmp_dir!(), "custom_base_dir_module")
    end

    start_supervised!(CustomBaseDirTmp)

    dir =
      CustomBaseDirTmp.dir(
        fn tmp_dir_path ->
          assert String.starts_with?(
                   tmp_dir_path,
                   Path.join(System.tmp_dir!(), "custom_base_dir_module")
                 )

          assert File.exists?(tmp_dir_path)
          tmp_dir_path
        end,
        prefix: "test_custom_base_dir_module"
      )

    refute File.exists?(dir)
  end

  test "dirname generates correct format with nil, empty, and non-empty prefix" do
    assert String.match?(Tmp.dirname(nil), ~r/^\d+-[a-f0-9]{16}$/)
    assert String.match?(Tmp.dirname(""), ~r/^\d+-[a-f0-9]{16}$/)
    assert String.match?(Tmp.dirname("test"), ~r/^test-\d+-[a-f0-9]{16}$/)
  end

  test "rand_dirname generates unique names" do
    names = for _ <- 1..1_000, do: Tmp.rand_dirname()
    assert length(Enum.uniq(names)) == 1_000
  end

  test "raises ArgumentError when monitor process does not exist" do
    defmodule FakeModule do
    end

    assert_raise ArgumentError, ~r/is not running/, fn ->
      Tmp.dir(FakeModule, fn _ -> :ok end)
    end
  end

  test "validates prefix, timeout, and cleanup_timeout options" do
    for bad_prefix <- ["foo/bar", "../escape", "foo\\bar", "foo\0bar", :atom] do
      assert_raise ArgumentError, ~r/invalid :prefix/, fn ->
        Tmp.dir(fn _ -> :ok end, prefix: bad_prefix)
      end
    end

    assert :ok == Tmp.dir(fn _ -> :ok end, timeout: 4_294_967_295)

    assert_raise ArgumentError, ~r/invalid :timeout/, fn ->
      Tmp.dir(fn _ -> :ok end, timeout: -1)
    end

    assert_raise ArgumentError, ~r/invalid :timeout/, fn ->
      Tmp.dir(fn _ -> :ok end, timeout: 4_294_967_296)
    end

    assert_raise ArgumentError, ~r/invalid :cleanup_timeout/, fn ->
      Tmp.dir(fn _ -> :ok end, cleanup_timeout: :infinity)
    end
  end
end
