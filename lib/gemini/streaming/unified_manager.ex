defmodule Gemini.Streaming.UnifiedManager do
  @moduledoc """
  Unified streaming manager that supports multiple authentication strategies.

  This is the canonical streaming manager for the Gemini client, supporting concurrent
  usage of both Gemini API and Vertex AI authentication strategies within the same
  application.

  Features:
  - HTTP streaming with real-time event delivery
  - Multi-authentication strategy support via MultiAuthCoordinator
  - Per-stream authentication strategy selection
  - Concurrent usage of multiple auth strategies
  - Resource management and cleanup
  """

  use GenServer
  require Logger

  alias Altar.ADM.FunctionCall
  alias Gemini.Auth
  alias Gemini.Auth.MultiAuthCoordinator
  alias Gemini.Chat
  alias Gemini.Client.HTTPStreaming
  alias Gemini.Config
  alias Gemini.GovernedAuthority
  alias Gemini.RateLimiter
  alias Gemini.Streaming.ToolOrchestrator
  alias Gemini.Telemetry
  alias Gemini.Types.{Content, Part}

  @type stream_id :: String.t()
  @type subscriber_ref :: {pid(), reference()}
  @type auth_strategy :: :gemini | :vertex_ai | :governed_authority

  @governed_forbidden_options [
    :auth,
    :api_key,
    :project_id,
    :location,
    :access_token,
    :service_account,
    :service_account_key,
    :service_account_data,
    :quota_project_id,
    :base_url,
    :headers,
    :credential_materialization,
    :credential_headers,
    :credential_query_params,
    :account_namespace,
    :rate_limit_scope,
    :concurrency_key,
    :disable_rate_limiter
  ]

  @type stream_state :: %{
          stream_id: stream_id(),
          stream_pid: pid() | nil,
          producer_ref: reference() | nil,
          observer: pid() | nil,
          model: String.t(),
          request_body: map(),
          status: :starting | :active | :completed | :error | :stopped,
          error: term() | nil,
          started_at: DateTime.t(),
          subscribers: [subscriber_ref()],
          events_count: non_neg_integer(),
          last_event_at: DateTime.t() | nil,
          config: keyword(),
          auth_strategy: auth_strategy(),
          release_fn: nil | (atom(), map() | nil -> :ok)
        }

  @type manager_state :: %{
          streams: %{stream_id() => stream_state()},
          stream_counter: non_neg_integer(),
          max_streams: pos_integer(),
          default_timeout: pos_integer()
        }

  # Client API

  @doc """
  Start the unified streaming manager.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Start a new stream.

  ## API Variants

  ### New API: start_stream(model, request_body, opts)
  - `model`: The model to use for generation
  - `request_body`: The request body for content generation
  - `opts`: Options including auth strategy and other config

  ### Legacy API: start_stream(contents, opts, subscriber_pid)
  - `contents`: Content to stream (string or list of Content structs)
  - `opts`: Generation options (model, generation_config, etc.)
  - `subscriber_pid`: Process to receive stream events

  ## Options
  - `:auth`: Authentication strategy (`:gemini` or `:vertex_ai`)
  - `:timeout`: Request timeout in milliseconds
  - Other options passed to the streaming request

  ## Examples

      # New API with Gemini auth
      {:ok, stream_id} = UnifiedManager.start_stream(
        Gemini.Config.get_model(:flash_lite_latest),
        %{contents: [%{parts: [%{text: "Hello"}]}]},
        auth: :gemini
      )

      # Legacy API
      {:ok, stream_id} = UnifiedManager.start_stream("Hello", [model: Gemini.Config.get_model(:flash_lite_latest)], self())
  """
  def start_stream(model, request_body, opts \\ [])

  @spec start_stream(String.t(), map(), keyword()) :: {:ok, stream_id()} | {:error, term()}
  def start_stream(model, request_body, opts)
      when is_binary(model) and is_map(request_body) and is_list(opts) do
    GenServer.call(__MODULE__, {:start_stream, model, request_body, opts})
  end

  @spec start_stream(term(), keyword(), pid()) :: {:ok, stream_id()} | {:error, term()}
  def start_stream(contents, opts, subscriber_pid)
      when is_list(opts) and is_pid(subscriber_pid) do
    # Convert to the new API format
    model = Keyword.get(opts, :model, Gemini.Config.default_model())

    # Build request body from contents
    request_body =
      case contents do
        contents when is_binary(contents) ->
          %{contents: [%{parts: [%{text: contents}]}]}

        contents when is_list(contents) ->
          %{contents: contents}

        contents ->
          contents
      end

    start_stream(model, request_body, opts, subscriber_pid)
  end

  @spec start_stream(String.t(), map(), keyword(), pid()) ::
          {:ok, stream_id()} | {:error, term()}
  def start_stream(model, request_body, opts, subscriber_pid)
      when is_binary(model) and is_map(request_body) and is_list(opts) and
             is_pid(subscriber_pid) do
    GenServer.call(
      __MODULE__,
      {:start_stream, model, request_body, opts, subscriber_pid}
    )
  end

  @doc false
  def start_observed(model, body, opts, observer) do
    GenServer.call(
      __MODULE__,
      {:start_stream, model, body, opts, {:attempt, observer}},
      :infinity
    )
  end

  @doc """
  Subscribe to a stream to receive events.
  """
  @spec subscribe(stream_id(), pid()) :: :ok | {:error, term()}
  def subscribe(stream_id, subscriber_pid \\ self()) do
    GenServer.call(__MODULE__, {:subscribe, stream_id, subscriber_pid})
  end

  @doc """
  Unsubscribe from a stream.
  """
  @spec unsubscribe(stream_id(), pid()) :: :ok | {:error, term()}
  def unsubscribe(stream_id, subscriber_pid \\ self()) do
    GenServer.call(__MODULE__, {:unsubscribe, stream_id, subscriber_pid})
  end

  @doc """
  Stop a stream.
  """
  @spec stop_stream(stream_id()) :: :ok | {:error, term()}
  def stop_stream(stream_id) do
    GenServer.call(__MODULE__, {:stop_stream, stream_id})
  end

  @doc """
  Get the status of a stream.
  """
  @spec stream_status(stream_id()) :: {:ok, atom()} | {:error, term()}
  def stream_status(stream_id) do
    GenServer.call(__MODULE__, {:stream_status, stream_id})
  end

  @doc """
  List all active streams.
  """
  @spec list_streams() :: [stream_id()]
  def list_streams do
    GenServer.call(__MODULE__, :list_streams)
  end

  @doc """
  Subscribe to stream events.
  """
  @spec subscribe_stream(stream_id(), pid()) :: :ok | {:error, term()}
  def subscribe_stream(stream_id, subscriber_pid \\ self()) do
    subscribe(stream_id, subscriber_pid)
  end

  @doc """
  Get stream information.
  """
  @spec get_stream_info(stream_id()) :: {:ok, map()} | {:error, term()}
  def get_stream_info(stream_id) do
    GenServer.call(__MODULE__, {:get_stream_info, stream_id})
  end

  @doc """
  Get manager statistics.
  """
  @spec get_stats() :: map()
  def get_stats do
    GenServer.call(__MODULE__, :get_stats)
  end

  # GenServer Callbacks

  @impl true
  def init(opts) do
    max_streams = Keyword.get(opts, :max_streams, 100)
    default_timeout = Keyword.get(opts, :default_timeout, Config.timeout())

    Logger.info("Unified streaming manager started with max_streams: #{max_streams}")

    state = %{
      streams: %{},
      stream_counter: 0,
      max_streams: max_streams,
      default_timeout: default_timeout
    }

    {:ok, state}
  end

  @impl true
  def handle_call({:start_stream, model, request_body, opts}, _from, state) do
    if max_streams_reached?(state) do
      {:reply, {:error, :max_streams_reached}, state}
    else
      start_stream_with_opts(model, request_body, opts, nil, state)
    end
  end

  @impl true
  def handle_call(
        {:start_stream, model, request_body, opts, subscriber_pid},
        _from,
        state
      ) do
    if max_streams_reached?(state) do
      {:reply, {:error, :max_streams_reached}, state}
    else
      start_stream_with_opts(model, request_body, opts, subscriber_pid, state)
    end
  end

  @impl true
  def handle_call({:subscribe, stream_id, subscriber_pid}, _from, state) do
    case visible_stream(state, stream_id) do
      nil ->
        {:reply, {:error, :stream_not_found}, state}

      %{observer: pid} when is_pid(pid) ->
        {:reply, {:error, :owned_stream}, state}

      stream_state ->
        # Create monitor reference for the subscriber
        monitor_ref = Process.monitor(subscriber_pid)
        subscriber_ref = {subscriber_pid, monitor_ref}

        # Check if already subscribed
        if subscriber_already_exists?(stream_state.subscribers, subscriber_pid) do
          # Demonitor the new reference since subscriber already exists
          try do
            Process.demonitor(monitor_ref, [:flush])
          catch
            :error, :noproc -> :ok
          end

          {:reply, :ok, state}
        else
          updated_stream = %{
            stream_state
            | subscribers: [subscriber_ref | stream_state.subscribers]
          }

          new_state = put_in(state.streams[stream_id], updated_stream)
          {:reply, :ok, new_state}
        end
    end
  end

  @impl true
  def handle_call({:unsubscribe, stream_id, subscriber_pid}, _from, state) do
    case visible_stream(state, stream_id) do
      nil ->
        {:reply, {:error, :stream_not_found}, state}

      stream_state ->
        {updated_subscribers, demonitor_refs} =
          remove_subscriber(stream_state.subscribers, subscriber_pid)

        # Demonitor removed references (ignore if already removed)
        Enum.each(demonitor_refs, fn ref ->
          try do
            Process.demonitor(ref, [:flush])
          catch
            :error, :noproc -> :ok
          end
        end)

        updated_stream = %{stream_state | subscribers: updated_subscribers}

        # If no subscribers left, stop the stream
        new_state =
          if updated_subscribers == [] do
            finalize_stream(stream_state, state, :stopped)
          else
            put_in(state.streams[stream_id], updated_stream)
          end

        {:reply, :ok, new_state}
    end
  end

  @impl true
  def handle_call({:stop_stream, stream_id}, _from, state) do
    case visible_stream(state, stream_id) do
      nil ->
        {:reply, {:error, :stream_not_found}, state}

      stream_state ->
        Enum.each(stream_state.subscribers, fn {subscriber_pid, _ref} ->
          send(subscriber_pid, {:stream_cancelled, stream_id})
        end)

        new_state = finalize_stream(stream_state, state, :stopped)
        {:reply, :ok, new_state}
    end
  end

  @impl true
  def handle_call({:stream_status, stream_id}, _from, state) do
    case visible_stream(state, stream_id) do
      nil -> {:reply, {:error, :stream_not_found}, state}
      stream_state -> {:reply, {:ok, stream_state.status}, state}
    end
  end

  @impl true
  def handle_call(:list_streams, _from, state) do
    stream_ids = for {id, %{status: status}} <- state.streams, status != :stopped, do: id
    {:reply, stream_ids, state}
  end

  @impl true
  def handle_call({:get_stream_info, stream_id}, _from, state) do
    case visible_stream(state, stream_id) do
      nil ->
        {:reply, {:error, :stream_not_found}, state}

      stream_state ->
        info = %{
          stream_id: stream_state.stream_id,
          status: stream_state.status,
          model: stream_state.model,
          subscribers_count: length(stream_state.subscribers),
          started_at: stream_state.started_at
        }

        {:reply, {:ok, info}, state}
    end
  end

  @impl true
  def handle_call(:get_stats, _from, state) do
    streams_by_status =
      state.streams
      |> Enum.group_by(fn {_id, stream} -> stream.status end)
      |> Map.new(fn {status, streams} -> {status, length(streams)} end)

    total_subscribers =
      state.streams
      |> Enum.reduce(0, fn {_id, stream}, acc ->
        acc + length(stream.subscribers)
      end)

    stats = %{
      total_streams: map_size(state.streams),
      max_streams: state.max_streams,
      streams_by_status: streams_by_status,
      total_subscribers: total_subscribers
    }

    {:reply, stats, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    state =
      Enum.reduce(state.streams, state, fn {_id, stream}, acc ->
        cond do
          stream.producer_ref == ref ->
            producer_down(stream, acc)

          {pid, ref} in stream.subscribers ->
            subscriber_down(stream, pid, ref, acc)

          true ->
            acc
        end
      end)

    {:noreply, state}
  end

  def handle_info({:force_stop, id, ref}, state) do
    case state.streams[id] do
      %{producer_ref: ^ref, stream_pid: pid} -> Process.exit(pid, :kill)
      _ -> :ok
    end

    {:noreply, state}
  end

  # Handle streaming events from the HTTP streaming process
  @impl true
  def handle_info({:stream_event, stream_id, event}, state) do
    case visible_stream(state, stream_id) do
      nil ->
        Logger.warning("Received event for unknown stream: #{stream_id}")
        {:noreply, state}

      %{status: :active} = stream_state ->
        # Update stream state
        updated_stream = %{
          stream_state
          | events_count: stream_state.events_count + 1,
            last_event_at: DateTime.utc_now()
        }

        # Forward event to all subscribers
        Enum.each(stream_state.subscribers, fn {subscriber_pid, _ref} ->
          send(subscriber_pid, {:stream_event, stream_id, event})
        end)

        new_state = put_in(state.streams[stream_id], updated_stream)
        {:noreply, new_state}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:stream_complete, stream_id}, state) do
    case Map.get(state.streams, stream_id) do
      nil ->
        {:noreply, state}

      %{status: :active} = stream_state ->
        updated_stream =
          stream_state
          |> scrub_transient_authority()

        # Update status and notify subscribers
        updated_stream = %{updated_stream | status: :completed}

        Enum.each(stream_state.subscribers, fn {subscriber_pid, _ref} ->
          send(subscriber_pid, {:stream_complete, stream_id})
        end)

        new_state = put_in(state.streams[stream_id], updated_stream)
        {:noreply, new_state}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:stream_error, stream_id, error}, state) do
    case Map.get(state.streams, stream_id) do
      nil ->
        {:noreply, state}

      %{status: :active} = stream_state ->
        safe_error =
          Telemetry.redact(
            error,
            Keyword.get(stream_state.config, :redaction_values, [])
          )

        updated_stream =
          stream_state
          |> scrub_transient_authority()

        # Update status and notify subscribers
        updated_stream = %{updated_stream | status: :error, error: safe_error}

        Enum.each(stream_state.subscribers, fn {subscriber_pid, _ref} ->
          send(subscriber_pid, {:stream_error, stream_id, safe_error})
        end)

        new_state = put_in(state.streams[stream_id], updated_stream)
        {:noreply, new_state}

      _ ->
        {:noreply, state}
    end
  end

  # Private helper functions

  defp start_stream_with_opts(model, request_body, opts, subscriber_pid, state) do
    auth_strategy =
      if Keyword.has_key?(opts, :governed_authority) do
        :governed_authority
      else
        Keyword.get(opts, :auth, Gemini.Config.current_api_type())
      end

    with :ok <- validate_auth_strategy(auth_strategy),
         {:ok, prepared_opts} <-
           prepare_stream_opts(auth_strategy, model, request_body, opts) do
      init_and_start_stream(
        model,
        request_body,
        prepared_opts,
        auth_strategy,
        subscriber_pid,
        state
      )
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp prepare_stream_opts(:governed_authority, model, request_body, opts) do
    with :ok <- validate_governed_stream_opts(opts),
         :ok <- validate_governed_stream_retries(opts),
         :ok <- validate_governed_stream_mode(opts),
         :ok <- validate_explicit_governed_model(model, opts),
         {:ok, authority} <- governed_authority(opts),
         :ok <- validate_governed_request_body(request_body) do
      {:ok,
       opts
       |> Keyword.put(:governed_authority, authority)
       |> Keyword.put(:account_namespace, GovernedAuthority.account_namespace(authority))
       |> Keyword.put(:rate_limit_scope, GovernedAuthority.rate_limit_scope(authority))
       |> Keyword.put(:governed_context, GovernedAuthority.refs(authority))
       |> Keyword.put(
         :credential_query_names,
         GovernedAuthority.credential_query_names(authority)
       )
       |> Keyword.put(:redaction_values, GovernedAuthority.secret_values(authority))
       |> Keyword.put(:disable_rate_limiter, false)
       |> Keyword.put(:max_retries, 0)
       |> Keyword.put(:model, model)}
    end
  end

  defp prepare_stream_opts(_auth_strategy, _model, _request_body, opts), do: {:ok, opts}

  defp governed_authority(opts) do
    {:ok, GovernedAuthority.new!(Keyword.fetch!(opts, :governed_authority))}
  rescue
    error in [ArgumentError, KeyError] ->
      {:error, {:invalid_governed_authority, error.message}}
  end

  defp validate_governed_request_body(request_body) do
    GovernedAuthority.validate_request_body!(request_body)
  rescue
    error in ArgumentError -> {:error, {:invalid_governed_request, error.message}}
  end

  defp validate_explicit_governed_model(model, opts) do
    case Keyword.fetch(opts, :model) do
      {:ok, configured_model} when is_binary(configured_model) ->
        if normalize_model(configured_model) == normalize_model(model),
          do: :ok,
          else: {:error, :governed_model_mismatch}

      _missing_or_invalid ->
        {:error, :governed_model_required}
    end
  end

  defp validate_governed_stream_retries(opts) do
    case Keyword.get(opts, :max_retries, 0) do
      0 -> :ok
      _other -> {:error, :governed_stream_retries_forbidden}
    end
  end

  defp validate_governed_stream_mode(opts) do
    if Keyword.get(opts, :auto_execute_tools, false),
      do: {:error, :governed_auto_tool_stream_forbidden},
      else: :ok
  end

  defp init_and_start_stream(
         model,
         request_body,
         opts,
         auth_strategy,
         subscriber_pid,
         state
       ) do
    stream_id = generate_stream_id(state.stream_counter)

    observer =
      case subscriber_pid do
        {:attempt, pid} -> pid
        _ -> nil
      end

    subscribers = initial_subscribers(observer || subscriber_pid)

    stream_state = %{
      stream_id: stream_id,
      stream_pid: nil,
      observer: observer,
      producer_ref: nil,
      model: model,
      request_body: request_body,
      status: :starting,
      error: nil,
      started_at: DateTime.utc_now(),
      subscribers: subscribers,
      events_count: 0,
      last_event_at: nil,
      config: opts,
      auth_strategy: auth_strategy,
      release_fn: nil
    }

    case admit_stream(stream_state, opts) do
      {:ok, stream_pid, release_fn} ->
        ref = Process.monitor(stream_pid)

        updated_stream = %{
          stream_state
          | stream_pid: stream_pid,
            producer_ref: ref,
            status: :active,
            release_fn: release_fn
        }

        new_state = %{
          state
          | streams: Map.put(state.streams, stream_id, updated_stream),
            stream_counter: state.stream_counter + 1
        }

        {:reply, {:ok, stream_id}, new_state}

      {:error, reason} ->
        demonitor_subscribers(subscribers)
        {:reply, {:error, reason}, state}
    end
  end

  defp initial_subscribers(nil), do: []

  defp initial_subscribers(subscriber_pid) when is_pid(subscriber_pid) do
    [{subscriber_pid, Process.monitor(subscriber_pid)}]
  end

  defp demonitor_subscribers(subscribers) do
    Enum.each(subscribers, fn {_pid, ref} ->
      Process.demonitor(ref, [:flush])
    end)
  end

  defp admit_stream(%{observer: nil} = stream, opts), do: start_stream_backend(stream, opts)

  defp admit_stream(stream, opts) do
    with {:ok, ref} <- Gemini.Attempt.reserve(stream.observer),
         {:ok, pid, _release} = started <- start_stream_backend(stream, opts) do
      send(stream.observer, {:bound, ref, stream.stream_id, pid})
      started
    end
  end

  defp start_stream_backend(stream_state, opts) do
    if Keyword.get(opts, :auto_execute_tools, false) do
      start_auto_tool_stream(stream_state)
    else
      start_stream_process(stream_state)
    end
  end

  # Keep the permit until DOWN while preserving stop_stream/1's public removal.
  defp visible_stream(state, id) do
    case state.streams[id] do
      %{status: :stopped} -> nil
      stream -> stream
    end
  end

  defp max_streams_reached?(state) do
    map_size(state.streams) >= state.max_streams
  end

  @spec validate_auth_strategy(term()) :: :ok | {:error, String.t()}
  defp validate_auth_strategy(:gemini), do: :ok
  defp validate_auth_strategy(:vertex_ai), do: :ok
  defp validate_auth_strategy(:governed_authority), do: :ok

  defp validate_auth_strategy(strategy),
    do: {:error, "Invalid auth strategy: #{inspect(strategy)}"}

  @spec generate_stream_id(non_neg_integer()) :: stream_id()
  defp generate_stream_id(counter) do
    timestamp = System.system_time(:microsecond)
    "stream_#{counter}_#{timestamp}"
  end

  @spec start_stream_process(stream_state()) :: {:ok, pid(), function()} | {:error, term()}
  defp start_stream_process(stream_state) do
    start_fn = fn -> stream_request_with_auth(stream_state) end

    with {:ok, {result, release_fn}} <-
           RateLimiter.execute_streaming(
             start_fn,
             stream_state.model,
             Keyword.put(stream_state.config, :non_blocking, true)
           ) do
      handle_stream_start_result(result, release_fn)
    end
  end

  @spec start_auto_tool_stream(stream_state()) :: {:ok, pid(), function()} | {:error, term()}
  defp start_auto_tool_stream(stream_state) do
    # Convert request body to Chat struct for the orchestrator
    chat = request_body_to_chat(stream_state.request_body, stream_state.config)

    # Start the tool orchestrator
    # Note: The orchestrator will send events to self() (UnifiedManager)
    # which will then forward them to subscribers
    start_fn = fn ->
      ToolOrchestrator.start_link(
        stream_state.stream_id,
        self(),
        chat,
        stream_state.auth_strategy,
        stream_state.config
      )
    end

    with {:ok, {result, release_fn}} <-
           RateLimiter.execute_streaming(
             start_fn,
             stream_state.model,
             Keyword.put(stream_state.config, :non_blocking, true)
           ) do
      handle_stream_start_result(result, release_fn)
    end
  end

  @spec request_body_to_chat(map(), keyword()) :: Chat.t()
  defp request_body_to_chat(request_body, config) do
    # Extract contents from request body and convert to Content structs
    contents =
      case Map.get(request_body, :contents, []) do
        contents when is_list(contents) ->
          Enum.map(contents, &convert_api_content_to_struct/1)

        _ ->
          []
      end

    # Create chat with history and options
    chat = Chat.new(config)
    %{chat | history: contents}
  end

  @spec convert_api_content_to_struct(map()) :: Content.t()
  defp convert_api_content_to_struct(%{role: role, parts: parts}) do
    converted_parts = Enum.map(parts, &convert_api_part_to_struct/1)
    %Content{role: role, parts: converted_parts}
  end

  @spec convert_api_part_to_struct(map()) :: Part.t()
  defp convert_api_part_to_struct(part) do
    cond do
      Map.has_key?(part, :text) ->
        %Part{text: part.text}

      Map.has_key?(part, :functionCall) ->
        case FunctionCall.new(part.functionCall) do
          {:ok, function_call} ->
            %Part{function_call: function_call}

          {:error, _} ->
            %Part{text: ""}
        end

      Map.has_key?(part, :functionResponse) ->
        # functionResponse parts are stored as raw maps
        part

      true ->
        %Part{text: ""}
    end
  end

  @spec get_streaming_url_and_headers(stream_state(), auth_strategy(), [{String.t(), String.t()}]) ::
          {:ok, String.t(), [{String.t(), String.t()}]} | {:error, term()}
  defp get_streaming_url_and_headers(stream_state, auth_strategy, auth_headers) do
    # Get credentials for URL building (we need to get them again for the URL builder)
    with {:ok, credentials} <-
           MultiAuthCoordinator.get_credentials(auth_strategy, stream_state.config),
         base_url when is_binary(base_url) <- Auth.get_base_url(auth_strategy, credentials) do
      path =
        Auth.build_path(
          auth_strategy,
          stream_state.model,
          "streamGenerateContent",
          credentials
        )

      url = "#{base_url}/#{path}"
      {:ok, url, ensure_content_type_header(auth_headers)}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp stream_request_with_auth(stream_state) do
    case stream_state.auth_strategy do
      :governed_authority -> stream_request_with_governed_authority(stream_state)
      auth_strategy -> stream_request_with_auth_strategy(stream_state, auth_strategy)
    end
  end

  defp stream_request_with_governed_authority(stream_state) do
    with authority <-
           GovernedAuthority.new!(Keyword.fetch!(stream_state.config, :governed_authority)),
         url <- governed_streaming_url(authority, stream_state.model) do
      streaming_opts =
        Keyword.take(stream_state.config, [
          :timeout,
          :max_retries,
          :max_backoff_ms,
          :connect_timeout,
          :method,
          :add_sse_params,
          :model,
          :governed_context,
          :credential_query_names,
          :redaction_values
        ])

      start_stream_to_process(
        url,
        ensure_content_type_header(GovernedAuthority.headers(authority)),
        stream_state,
        streaming_opts
      )
    end
  end

  defp stream_request_with_auth_strategy(stream_state, auth_strategy) do
    case MultiAuthCoordinator.coordinate_auth(auth_strategy, stream_state.config) do
      {:ok, auth_strategy, headers} ->
        case get_streaming_url_and_headers(stream_state, auth_strategy, headers) do
          {:ok, url, final_headers} ->
            streaming_opts =
              Keyword.take(stream_state.config, [
                :timeout,
                :max_retries,
                :max_backoff_ms,
                :connect_timeout,
                :method,
                :add_sse_params
              ])

            start_stream_to_process(url, final_headers, stream_state, streaming_opts)

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, "Auth failed: #{reason}"}
    end
  end

  defp validate_governed_stream_opts(opts) do
    case Enum.find(@governed_forbidden_options, &Keyword.has_key?(opts, &1)) do
      nil -> :ok
      key -> {:error, {:governed_authority_forbidden_option, key}}
    end
  end

  defp governed_streaming_url(%GovernedAuthority{base_url: base_url} = authority, model) do
    normalized_model = normalize_model(model)

    unless Regex.match?(~r/\Amodels\/[A-Za-z0-9._-]+\z/, normalized_model) do
      raise ArgumentError, "governed stream requires an explicit provider model identifier"
    end

    url =
      String.trim_trailing(base_url, "/") <>
        "/" <> normalized_model <> ":streamGenerateContent"

    append_query_params(url, GovernedAuthority.query_params(authority))
  end

  defp normalize_model("models/" <> _model = model), do: model
  defp normalize_model(model), do: "models/#{model}"

  defp append_query_params(url, []), do: url

  defp append_query_params(url, params) do
    encoded =
      Enum.map_join(params, "&", fn {key, value} ->
        URI.encode_www_form(key) <> "=" <> URI.encode_www_form(value)
      end)

    url <> "?" <> encoded
  end

  defp start_stream_to_process(url, final_headers, stream_state, []) do
    HTTPStreaming.stream_to_process(
      url,
      final_headers,
      stream_state.request_body,
      stream_state.stream_id,
      self()
    )
  end

  defp start_stream_to_process(url, final_headers, stream_state, streaming_opts) do
    HTTPStreaming.stream_to_process(
      url,
      final_headers,
      stream_state.request_body,
      stream_state.stream_id,
      self(),
      streaming_opts
    )
  end

  defp handle_stream_start_result({:ok, stream_pid}, release_fn),
    do: {:ok, stream_pid, release_fn}

  defp handle_stream_start_result({:error, reason}, _release_fn), do: {:error, reason}
  defp handle_stream_start_result(other, release_fn), do: {:ok, other, release_fn}

  defp ensure_content_type_header(headers) do
    if List.keyfind(headers, "Content-Type", 0) do
      headers
    else
      [{"Content-Type", "application/json"} | headers]
    end
  end

  defp subscriber_down(stream, pid, ref, acc) do
    remaining = List.delete(stream.subscribers, {pid, ref})

    if remaining == [] or stream.observer == pid do
      finalize_stream(stream, acc, :stopped)
    else
      put_in(acc.streams[stream.stream_id].subscribers, remaining)
    end
  end

  defp producer_down(stream, state) do
    if stream.status == :active do
      for {pid, _} <- stream.subscribers,
          do: send(pid, {:stream_error, stream.stream_id, :producer_down})
    end

    status = if stream.status == :active, do: :error, else: stream.status
    release_stream_resources(stream, status)
    demonitor_subscribers(stream.subscribers)
    if stream.observer, do: send(stream.observer, {:released, stream.stream_id})
    %{state | streams: Map.delete(state.streams, stream.stream_id)}
  end

  defp finalize_stream(stream, state, status) do
    stop_stream_process(stream.stream_pid)
    Process.send_after(self(), {:force_stop, stream.stream_id, stream.producer_ref}, 1000)
    demonitor_subscribers(stream.subscribers)
    put_in(state.streams[stream.stream_id], %{stream | status: status, subscribers: []})
  end

  defp release_stream_resources(stream_state, status, usage \\ nil) do
    case Map.get(stream_state, :release_fn) do
      nil ->
        stream_state

      release_fn ->
        release_fn.(status, usage)
        %{stream_state | release_fn: nil}
    end
  end

  defp scrub_transient_authority(stream_state) do
    %{
      stream_state
      | config: Keyword.drop(stream_state.config, [:governed_authority, :redaction_values])
    }
  end

  @spec stop_stream_process(pid() | nil) :: :ok
  defp stop_stream_process(nil), do: :ok

  defp stop_stream_process(stream_pid) when is_pid(stream_pid) do
    if Process.alive?(stream_pid) do
      Process.exit(stream_pid, :shutdown)
    end

    :ok
  end

  @spec subscriber_already_exists?([subscriber_ref()], pid()) :: boolean()
  defp subscriber_already_exists?(subscribers, pid) do
    Enum.any?(subscribers, fn {subscriber_pid, _ref} -> subscriber_pid == pid end)
  end

  @spec remove_subscriber([subscriber_ref()], pid()) :: {[subscriber_ref()], [reference()]}
  defp remove_subscriber(subscribers, target_pid) do
    Enum.reduce(subscribers, {[], []}, fn {pid, ref} = subscriber, {keep, demonitor} ->
      if pid == target_pid do
        {keep, [ref | demonitor]}
      else
        {[subscriber | keep], demonitor}
      end
    end)
  end
end
