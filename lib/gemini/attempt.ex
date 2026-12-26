defmodule Gemini.Attempt do
  @moduledoc """
  An owned HTTP request. The caller receives `{:gemini_attempt, attempt_id, message}`.
  Unary messages are the result of `Gemini.generate/2`. SSE messages are
  `{:event, event}`, then `:complete` or `{:error, reason}`. Use await/2 for the
  decision and cleanup evidence, including cancellation and owner loss.

  Controls are `:execution_timeout_ms` (default `:infinity`), `:cleanup_timeout_ms`
  (default 5,000) and `:required_stop_evidence` (only `[:local_worker_exit]`).
  A clean receipt proves local worker exit. It cannot establish remote cancellation,
  socket closure or billing cessation. Receipts expire after 30 seconds.
  """
  use GenServer

  alias Gemini.APIs.Coordinator

  @enforce_keys [:pid, :attempt_id, :execution_id]
  defstruct @enforce_keys

  @doc false
  def start(kind, contents, opts, controls) do
    defaults = [
      execution_timeout_ms: :infinity,
      cleanup_timeout_ms: 5000,
      required_stop_evidence: [:local_worker_exit]
    ]

    with true <- Keyword.keyword?(controls),
         {:ok, config} <- Keyword.validate(controls, defaults),
         true <-
           config[:execution_timeout_ms] == :infinity or duration?(config[:execution_timeout_ms]),
         true <- duration?(config[:cleanup_timeout_ms]) do
      cond do
        config[:required_stop_evidence] != [:local_worker_exit] ->
          {:error, :unsupported_evidence}

        opts[:auto_execute_tools] ->
          {:error, :unsupported_auto_tools}

        true ->
          id = new_id()
          execution = new_id()

          {:ok, pid} =
            GenServer.start(__MODULE__, {self(), id, execution, config, kind, contents, opts})

          {:ok, %__MODULE__{pid: pid, attempt_id: id, execution_id: execution}}
      end
    else
      _ -> {:error, :invalid_control}
    end
  end

  defp duration?(ms), do: is_integer(ms) and ms in 1..4_294_967_295
  defp new_id, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  @doc "Request local cancellation. Acceptance does not establish cleanup."
  def cancel(handle, reason \\ :user_requested, timeout \\ 5000),
    do: call(handle.pid, {:cancel, reason}, timeout)

  @doc "Wait for settlement without changing the decision."
  def await(handle, timeout \\ 5000), do: call(handle.pid, :await, timeout)

  @doc "Cancel and await within one caller timeout. Cleanup continues after a timeout."
  def close(handle, reason \\ :user_requested, timeout \\ 5000),
    do: call(handle.pid, {:close, reason}, timeout)

  @doc false
  def reserve(observer), do: call(observer, :reserve, 5000)

  defp call(pid, request, timeout) do
    GenServer.call(pid, request, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :observer_lost}
  end

  @impl true
  def init({owner, id, execution, config, kind, contents, opts}) do
    Process.flag(:trap_exit, true)

    if config[:execution_timeout_ms] != :infinity,
      do: Process.send_after(self(), :deadline, config[:execution_timeout_ms])

    state = %{
      owner: owner,
      owner_ref: Process.monitor(owner),
      id: id,
      execution: execution,
      cleanup_ms: config[:cleanup_timeout_ms],
      worker: nil,
      worker_ref: nil,
      manager_ref: nil,
      stream: nil,
      decision: nil,
      receipt: nil,
      waiters: []
    }

    {:ok, state, {:continue, {kind, contents, opts}}}
  end

  @impl true
  def handle_continue({kind, contents, opts}, state) do
    observer = self()

    run = fn ->
      result = run_request(kind, contents, opts, observer)
      send(observer, {:result, self(), result})
    end

    {pid, ref} = :erlang.spawn_opt(run, [:link, :monitor])
    {:noreply, %{state | worker: pid, worker_ref: ref}}
  end

  defp run_request(:unary, contents, opts, _observer), do: Gemini.generate(contents, opts)

  defp run_request(:stream, contents, opts, observer) do
    case Coordinator.start_observed_stream(contents, opts, observer) do
      {:ok, _} -> :bound
      error -> error
    end
  end

  @impl true
  def handle_call(:reserve, {manager, _}, %{decision: nil, manager_ref: nil} = s) do
    ref = Process.monitor(manager)
    {:reply, {:ok, ref}, %{s | manager_ref: ref, worker: nil}}
  end

  def handle_call(:reserve, _, s), do: {:reply, {:error, :cancelled}, s}

  def handle_call({:cancel, reason}, _, s) do
    ack = if s.decision, do: :rejected, else: :accepted
    {:reply, {:ok, ack}, decide(s, :cancelled, reason)}
  end

  def handle_call({:close, reason}, from, s), do: wait(decide(s, :cancelled, reason), from)
  def handle_call(:await, from, s), do: wait(s, from)

  defp wait(%{receipt: nil} = s, from), do: {:noreply, %{s | waiters: [from | s.waiters]}}
  defp wait(s, _), do: {:reply, {:ok, s.receipt}, s}

  @impl true
  def handle_info(:expire, s), do: {:stop, :normal, s}

  def handle_info({:bound, ref, id, pid}, %{manager_ref: ref, stream: nil} = s)
      when is_reference(ref) do
    if s.decision, do: Process.exit(pid, :kill)
    {:noreply, %{s | worker: pid, stream: id}}
  end

  def handle_info(_, %{receipt: receipt} = s) when not is_nil(receipt), do: {:noreply, s}
  def handle_info({:result, _, :bound}, s), do: {:noreply, %{s | worker_ref: nil}}

  def handle_info({:result, _, result}, s) do
    decision = if match?({:ok, _}, result), do: :completed, else: :failed
    {:noreply, finish(s, result, decision)}
  end

  def handle_info({:stream_event, id, event}, %{stream: id, decision: nil} = s) do
    deliver(s, {:event, event})
    {:noreply, s}
  end

  def handle_info({:stream_complete, id}, %{stream: id} = s),
    do: {:noreply, finish(s, :complete, :completed)}

  def handle_info({:stream_error, id, error}, %{stream: id} = s),
    do: {:noreply, finish(s, {:error, error}, :failed)}

  def handle_info({:stream_cancelled, id}, %{stream: id} = s),
    do: {:noreply, decide(s, :cancelled, :user_requested)}

  def handle_info({:released, id}, %{stream: id} = s), do: {:noreply, settle(s, :clean)}

  def handle_info({:DOWN, ref, _, _, _}, %{owner_ref: ref} = s),
    do: {:noreply, decide(s, :owner_died, :owner_died)}

  def handle_info({:DOWN, ref, _, _, _}, %{manager_ref: ref} = s) do
    if s.worker, do: Process.exit(s.worker, :kill)
    {:noreply, settle(decide(s, :failed, :coordinator_lost), :partial)}
  end

  def handle_info({:DOWN, ref, _, _, reason}, %{worker_ref: ref} = s) do
    cond do
      s.stream -> {:noreply, s}
      s.manager_ref && reason != :normal -> {:noreply, decide(s, :failed, :other)}
      true -> {:noreply, settle(decide(s, :failed, :other), :clean)}
    end
  end

  def handle_info(:deadline, s), do: {:noreply, decide(s, :timed_out, :execution_deadline)}

  def handle_info(:force, s) do
    if s.worker, do: Process.exit(s.worker, :kill)
    {:noreply, s}
  end

  def handle_info(:cleanup_timeout, s), do: {:noreply, settle(s, :timed_out)}
  def handle_info(_, s), do: {:noreply, s}

  defp deliver(s, message), do: send(s.owner, {:gemini_attempt, s.id, message})

  defp finish(%{decision: nil} = s, message, decision) do
    deliver(s, message)
    decide(s, decision, nil)
  end

  defp finish(s, _, _), do: s

  defp decide(%{decision: nil} = s, decision, reason) do
    if decision in [:cancelled, :owner_died, :timed_out] and is_pid(s.worker),
      do: Process.exit(s.worker, :shutdown)

    Process.send_after(self(), :force, min(1000, div(s.cleanup_ms, 2)))
    Process.send_after(self(), :cleanup_timeout, s.cleanup_ms)

    label =
      case reason do
        nil ->
          nil

        r
        when r in [
               :user_requested,
               :consumer_closed,
               :execution_deadline,
               :owner_died,
               :coordinator_lost,
               :revoked
             ] ->
          Atom.to_string(r)

        _ ->
          "other"
      end

    %{s | decision: {decision, label, System.system_time(:millisecond)}}
  end

  defp decide(s, _, _), do: s

  defp settle(s, status) do
    {decision, reason, at} = s.decision
    now = System.system_time(:millisecond)

    evidence = %{
      kind: :local_worker_exit,
      resource_id: s.id,
      attempt_id: s.id,
      observer: "gemini_ex",
      observed_at_ms: now
    }

    clean = status == :clean

    receipt = %{
      attempt_id: s.id,
      execution_id: s.execution,
      decision: decision,
      reason: reason,
      decided_at_ms: at,
      settled_at_ms: now,
      unresolved_children: [],
      interrupt_ack: if(decision in [:completed, :failed], do: :not_requested, else: :accepted),
      usage: %{confidence: :unknown, input_tokens: nil, output_tokens: nil},
      cleanup: %{
        status: status,
        required: [:local_worker_exit],
        achieved: if(clean, do: [evidence], else: []),
        unresolved: if(clean, do: [], else: [s.id]),
        error_codes: []
      }
    }

    Enum.each(s.waiters, &GenServer.reply(&1, {:ok, receipt}))
    Process.send_after(self(), :expire, 30_000)
    %{s | receipt: receipt, waiters: [], worker: nil}
  end
end
