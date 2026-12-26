defmodule Gemini.AttemptTest do
  use ExUnit.Case, async: false

  alias Gemini.Attempt
  alias Gemini.Streaming.UnifiedManager

  setup do
    parent = self()
    :meck.new(Gemini.Client.HTTPStreaming, [:non_strict])
    :meck.new(Gemini.Auth.MultiAuthCoordinator, [:non_strict])

    :meck.expect(Gemini.Auth.MultiAuthCoordinator, :coordinate_auth, fn _, _ ->
      {:ok, :gemini, []}
    end)

    :meck.expect(Gemini.Auth.MultiAuthCoordinator, :get_credentials, fn _, _ -> {:ok, %{}} end)

    :meck.expect(Gemini.Client.HTTPStreaming, :stream_to_process, fn _, _, _, id, manager ->
      pid =
        spawn(fn ->
          send(parent, {:started, id, self()})

          receive do
            :finish ->
              send(manager, {:stream_event, id, :data})
              send(manager, {:stream_complete, id})

            :crash ->
              exit(:lost)
          end
        end)

      {:ok, pid}
    end)

    on_exit(fn -> :meck.unload() end)
    :ok
  end

  test "rejects unsupported proof before admission" do
    assert {:error, :unsupported_evidence} =
             Gemini.start_stream_attempt("secret", [],
               required_stop_evidence: [:transport_closed]
             )

    assert {:error, :invalid_control} =
             Gemini.generate_attempt("secret", [], execution_timeout_ms: -1)

    refute_received {:started, _, _}
  end

  test "a producer crash frees its slot and reports a bounded failure" do
    {:ok, h} = Gemini.start_stream_attempt("secret")
    assert_receive {:started, id, pid}, 1000
    send(pid, :crash)
    assert {:ok, receipt} = Attempt.await(h)
    assert receipt.decision == :failed
    assert receipt.cleanup.status == :clean
    assert [%{kind: :local_worker_exit}] = receipt.cleanup.achieved
    refute inspect(receipt) =~ "secret"
    assert {:error, :stream_not_found} = UnifiedManager.stream_status(id)
  end

  test "stopping one request leaves a sibling running and preserves the first decision" do
    {:ok, a} = Gemini.start_stream_attempt("first")
    assert_receive {:started, _, first}, 1000
    {:ok, b} = Gemini.start_stream_attempt("second")
    assert_receive {:started, _, second}, 1000
    assert {:error, :timeout} = Attempt.await(a, 0)
    assert {:ok, :accepted} = Attempt.cancel(a)
    assert {:ok, receipt} = Attempt.close(a)
    assert receipt.decision == :cancelled
    assert receipt.cleanup.status == :clean
    refute Process.alive?(first)
    assert Process.alive?(second)
    send(second, :finish)
    id = b.attempt_id
    assert_receive {:gemini_attempt, ^id, {:event, :data}}
    assert_receive {:gemini_attempt, ^id, :complete}
    assert {:ok, %{decision: :completed}} = Attempt.await(b)
    assert {:ok, ^receipt} = Attempt.await(a)
  end

  test "loss of the owner triggers cleanup" do
    parent = self()

    owner =
      spawn(fn ->
        send(parent, Gemini.start_stream_attempt("owned"))

        receive do
          :done -> :ok
        end
      end)

    assert_receive {:ok, h}
    assert_receive {:started, _, pid}, 1000
    send(owner, :done)
    assert {:ok, %{decision: :owner_died, cleanup: %{status: :clean}}} = Attempt.await(h)
    refute Process.alive?(pid)
  end

  test "a late producer is stopped even after the caller times out" do
    parent = self()

    :meck.expect(Gemini.Client.HTTPStreaming, :stream_to_process, fn _, _, _, _, _ ->
      send(parent, {:admitted, self()})

      receive do
        :continue ->
          pid = spawn(fn -> Process.sleep(:infinity) end)
          send(parent, {:late, pid})
          {:ok, pid}
      end
    end)

    {:ok, h} = Gemini.start_stream_attempt("delayed")
    assert_receive {:admitted, manager}, 1000
    result = Attempt.close(h, :consumer_closed, 5)
    send(manager, :continue)
    assert {:error, :timeout} = result
    assert_receive {:late, pid}
    assert {:ok, %{decision: :cancelled, cleanup: %{status: :clean}}} = Attempt.await(h)
    refute Process.alive?(pid)
  end

  test "unary payload is separate from the receipt" do
    :meck.new(Gemini.APIs.Coordinator, [:passthrough])
    :meck.expect(Gemini.APIs.Coordinator, :generate_content, fn _, _ -> {:ok, "private"} end)
    {:ok, h} = Gemini.generate_attempt("hello")
    id = h.attempt_id
    assert_receive {:gemini_attempt, ^id, {:ok, "private"}}
    assert {:ok, %{decision: :completed} = receipt} = Attempt.await(h)
    refute inspect(receipt) =~ "private"
  end

  test "deadline interrupts a blocked unary worker" do
    :meck.new(Gemini, [:passthrough])
    :meck.expect(Gemini, :generate, fn _, _ -> Process.sleep(:infinity) end)
    {:ok, h} = Gemini.generate_attempt("slow", [], execution_timeout_ms: 50)
    assert {:ok, %{decision: :timed_out, cleanup: %{status: :clean}}} = Attempt.await(h)
  end
end
