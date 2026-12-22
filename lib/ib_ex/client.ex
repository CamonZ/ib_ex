defmodule IbEx.Client do
  @moduledoc """
  Client server for sending or receiving messages to/from the IBKR
  Trader Workstation

  During init this server spawns a process for the `Connection`
  which asynchronously opens the TCP connection with the TWS.
  Once the connection is established the connection process sends a message
  to this server notifying it, which in turn makes this server start the
  API client initialization process.

  This happens by sending an `InitConnection.Request` request
  which is then replied with a
  `InitConnection.Response` message with the TWS server version and the TWS time.

  After the `InitConnection.Response` is received then we send the `StartApi.Request` message
  which the TWS server replies with:
  * Account number
  * Next valid ID (used as the order ID sequence for order placement)
  * Info messages regarding which data farms are connected

  ## Request IDs and order IDs

  TWS reports errors with one `id` field shared by requests and orders. The client keeps
  the two apart by range: order IDs follow the `NextValidId` sequence, request IDs come
  from a reserved range above it (see `IbEx.Client.Subscriptions`). An order ID is never
  handed out twice, even when several orders are placed before TWS sends a new
  `NextValidId`, or when TWS sends a lower one after a reconnect.

  """

  use GenServer

  # @connection_statuses [:disconnected, :connecting, :connected]

  defstruct connection: nil,
            optional_capabilities: "",
            client_id: 0,
            status: :disconnected,
            api_ready: false,
            server_version: nil,
            connection_timestamp: nil,
            managed_accounts: nil,
            next_valid_id: nil,
            last_order_id: nil,
            subscriptions_table_ref: nil,
            trace_messages: false,
            auto_reconnect: true

  alias IbEx.Client.Connection
  alias IbEx.Client.Constants
  alias IbEx.Client.Conversations
  alias IbEx.Client.Messages
  alias IbEx.Client.Messages.Responses
  alias IbEx.Client.Proto.Protobuf, as: Proto
  alias IbEx.Client.Subscriptions
  alias IbEx.Client.Types

  require Logger

  @default_timeout 5_000
  @terminal_order_statuses ~w(Filled Cancelled ApiCancelled Inactive)

  def connection_opened(pid) do
    GenServer.cast(pid, :connection_opened)
  end

  def connection_closed(pid) do
    GenServer.cast(pid, :connection_closed)
  end

  def process_message(pid, str) do
    GenServer.cast(pid, {:process_message, str})
  end

  def request(pid, proto_msg, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    GenServer.call(pid, {:request, proto_msg, opts}, timeout)
  end

  @doc """
  Sends a streaming request and delivers its responses to the caller as `{:ib_ex, ref, msg}`.

  ## Options for `PlaceOrderRequest`

  * `:order_id` -- send the order under this ID instead of allocating one. Use an ID from
    `reserve_order_id/1` for a new order, or the ID of an existing order to modify it. If the
    caller already holds the order's subscription, the same `ref` is returned.
  * `:cancel_on_exit` -- whether TWS is told to cancel the order when the subscriber dies
    (default: `true`)

  Returns `{:ok, ref}` or `{:error, reason}`.
  """
  def subscribe(pid, proto_msg, opts \\ []) do
    GenServer.call(pid, {:subscribe, self(), proto_msg, opts})
  end

  def unsubscribe(pid, subscription_ref) do
    GenServer.call(pid, {:unsubscribe, subscription_ref})
  end

  @doc """
  Registers the caller to receive `{:ib_ex, ref, msg}` messages for all
  globally-correlated responses associated with `request_module`.

  This is useful for conversations declared as `:bounded_stream` with
  `:global` correlation (e.g. `AccountDataRequest`) where the initial
  `Client.request` completes after the end marker but TWS continues
  sending streaming updates for the same response types.

  Returns `{:ok, subscription_ref}` on success.
  """
  @spec subscribe_global(pid(), module()) :: {:ok, reference()}
  def subscribe_global(pid, request_module) do
    GenServer.call(pid, {:subscribe_global, self(), request_module})
  end

  @doc """
  Registers the caller to receive `{:ib_ex, ref, msg}` messages for
  system-level IB notifications and errors (messages with `id == -1` or
  without a positive request ID, such as connectivity codes 1100/1101/1102
  and data farm status codes 2104/2106/2158).

  Multiple processes may subscribe independently; each receives its own
  `subscription_ref` and can unsubscribe with `unsubscribe/2`. Subscriptions
  are automatically cleaned up if the subscriber process exits.

  Returns `{:ok, subscription_ref}`.
  """
  @spec subscribe_system(GenServer.server()) :: {:ok, reference()}
  def subscribe_system(pid) do
    GenServer.call(pid, {:subscribe_system, self()})
  end

  @doc """
  Registers the caller to receive `{:ib_ex, ref, msg}` for all order activity on the connection.

  `msg` is one of:

  * `%Proto.OpenOrder{}`, `%Proto.OrderStatus{}`, `%Proto.OrderBound{}`, for any order TWS reports,
    including orders from other API clients or entered manually
  * `%Proto.ExecutionDetails{}` for live executions (responses to an execution request go to the requester)
  * `%Proto.CommissionAndFeesReport{}`
  * `{:error, %IbEx.Client.Types.Error{}}` for errors that carry an order ID
  * `{:connection, :up}` when the API session becomes ready and `{:connection, :down}` when it is lost

  Messages keep arriving after an order reaches a terminal status. A message already delivered to
  the caller through its own `PlaceOrderRequest` subscription is not delivered twice.

  Returns `{:ok, subscription_ref}`.
  """
  @spec subscribe_orders(GenServer.server()) :: {:ok, reference()}
  def subscribe_orders(pid) do
    GenServer.call(pid, {:subscribe_orders, self()})
  end

  @doc """
  Reserves the next order ID, to be passed as `:order_id` when placing an order.

  Lets a caller know the ID before the order is sent. A reserved ID is never handed out again.
  """
  @spec reserve_order_id(GenServer.server()) ::
          {:ok, integer()} | {:error, :not_connected | :not_ready | :order_id_out_of_range}
  def reserve_order_id(pid) do
    GenServer.call(pid, :reserve_order_id)
  end

  @doc """
  Returns the API client ID of this connection.

  Order IDs are only unique within a client ID.
  """
  @spec client_id(GenServer.server()) :: integer()
  def client_id(pid) do
    GenServer.call(pid, :client_id)
  end

  @doc """
  Returns `true` if the client is connected and the StartApi handshake has completed.
  """
  @spec ready?(GenServer.server()) :: boolean()
  def ready?(pid) do
    GenServer.call(pid, :ready?)
  end

  def command(pid, proto_msg) do
    GenServer.call(pid, {:command, proto_msg})
  end

  @doc """
  Returns the current next valid order ID tracked by the Client.
  """
  def next_valid_id(pid) do
    GenServer.call(pid, :next_valid_id)
  end

  def start_link(opts \\ []) do
    {server_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, server_opts)
  end

  def init(opts) do
    connection_opts =
      opts
      |> Keyword.take([:host, :port, :auto_reconnect])
      |> Keyword.put(:client, self())

    connection_handler = Keyword.get(opts, :connection_handler, Connection)

    case connection_handler.start_link(connection_opts) do
      {:ok, pid} ->
        table_ref = Subscriptions.initialize()
        trace_messages = Keyword.get(opts, :trace_messages, false)
        auto_reconnect = Keyword.get(opts, :auto_reconnect, true)

        {:ok,
         %__MODULE__{
           connection: pid,
           subscriptions_table_ref: table_ref,
           trace_messages: trace_messages,
           auto_reconnect: auto_reconnect
         }}

      err ->
        {:stop, {:connection_error, err}}
    end
  end

  # 1 We init the connection by sending the InitConnection Request
  # 2 Then the reply is the connection ack message
  # 3 we validate the server version and continue to the request start api request
  def handle_continue(:init_connection, state) do
    {:ok, msg} = Messages.InitConnection.Request.new()

    Connection.send_message(state.connection, to_string(msg))
    Connection.set_packet_mode_on(state.connection)

    {:noreply, %{state | status: :connecting, api_ready: false}}
  rescue
    err ->
      {:stop, {:error_initializing_connection, err}}
  end

  @min_version_tag :protobuf_rest_messages_3

  def handle_continue(:validate_server_version, state) do
    case validate_server_version_for(@min_version_tag, state) do
      {:ok, :required_version_met} ->
        {:noreply, state, {:continue, :request_start_api}}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  def handle_continue(:request_start_api, state) do
    start_api_msg = %IbEx.Client.Proto.Protobuf.StartApiRequest{
      client_id: state.client_id,
      optional_capabilities: optional_capabilities(state)
    }

    Subscriptions.reserve_request_ids(state.subscriptions_table_ref)
    {:ok, encoded} = Messages.Requests.encode_request(start_api_msg)
    Connection.send_message(state.connection, encoded)

    {:noreply, state}
  rescue
    _ ->
      {:stop, state}
  end

  # Triggered by the Connection process once the connection is open
  def handle_cast(:connection_opened, state) do
    # A session that was still marked ready was lost without a :connection_closed
    if state.api_ready, do: notify_connection(:down, state)

    {:noreply, state, {:continue, :init_connection}}
  end

  def handle_cast(:connection_closed, %{auto_reconnect: false} = state) do
    Logger.warning("Connection lost, stopping (auto_reconnect: false)")

    {:stop, :connection_lost,
     %{state | status: :disconnected, api_ready: false, server_version: nil, connection_timestamp: nil}}
  end

  def handle_cast(:connection_closed, state) do
    Logger.warning("Connection lost, status set to :disconnected")

    if state.api_ready, do: notify_connection(:down, state)

    {:noreply, %{state | status: :disconnected, api_ready: false, server_version: nil, connection_timestamp: nil}}
  end

  def handle_cast({:process_message, str}, state) do
    case Responses.parse(str, state.status, state.trace_messages) do
      {:ok, %Messages.InitConnection.Response{} = msg} ->
        maybe_trace(msg, state)

        update = %{
          server_version: msg.server_version,
          connection_timestamp: msg.connection_timestamp,
          status: :connected
        }

        {:noreply, Map.merge(state, update), {:continue, :validate_server_version}}

      {:ok, %IbEx.Client.Proto.Protobuf.ManagedAccounts{} = msg} ->
        maybe_trace(msg, state)
        {:noreply, Map.put(state, :managed_accounts, msg.accounts_list)}

      {:ok, %IbEx.Client.Proto.Protobuf.NextValidId{} = msg} ->
        maybe_trace(msg, state)
        Subscriptions.reserve_request_ids(state.subscriptions_table_ref)
        unless Map.get(state, :api_ready), do: notify_connection(:up, state)
        {:noreply, Map.merge(state, %{next_valid_id: msg.order_id, api_ready: true})}

      {:ok, msg} ->
        maybe_trace(msg, state)
        dispatch_message(msg, state)
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_call({:request, %message_type{} = proto_msg, opts}, from, state) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    case Conversations.register_request(state.subscriptions_table_ref, message_type, from, timeout, self()) do
      {:ok, _key, req_id} when is_integer(req_id) ->
        send_to_tws(state, %{proto_msg | req_id: req_id})
        {:noreply, state}

      {:ok, _key, nil} ->
        send_to_tws(state, proto_msg)
        {:noreply, state}

      :error ->
        {:reply, {:error, :unknown_conversation}, state}
    end
  end

  def handle_call({:subscribe, subscriber, %Proto.PlaceOrderRequest{} = proto_msg, opts}, _from, state) do
    with :ok <- check_ready(state),
         {:ok, order_id, state} <- take_order_id(opts[:order_id], state),
         {:ok, registration, subscription_ref} <- register_order_stream(state, order_id, subscriber, proto_msg, opts) do
      case send_to_tws(state, %{proto_msg | order_id: order_id}) do
        :ok ->
          unless opts[:order_id], do: send_to_tws(state, %Proto.IdsRequest{num_ids: 1})
          {:reply, {:ok, subscription_ref}, state}

        {:error, reason} ->
          if registration == :new, do: cleanup_failed_stream(state.subscriptions_table_ref, subscription_ref)
          {:reply, {:error, reason}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:subscribe, subscriber, %message_type{} = proto_msg, _opts}, _from, state) do
    with :ok <- check_ready(state),
         {:ok, req_id, subscription_ref} <-
           Conversations.register_stream(
             state.subscriptions_table_ref,
             message_type,
             subscriber,
             nil,
             proto_msg
           ) do
      proto_msg = set_correlation_id(message_type, proto_msg, req_id)

      case send_to_tws(state, proto_msg) do
        :ok ->
          {:reply, {:ok, subscription_ref}, state}

        {:error, reason} ->
          cleanup_failed_stream(state.subscriptions_table_ref, subscription_ref)
          {:reply, {:error, reason}, state}
      end
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}

      :error ->
        {:reply, {:error, :unknown_conversation}, state}
    end
  end

  def handle_call({:unsubscribe, subscription_ref}, _from, state) do
    table_ref = state.subscriptions_table_ref

    case Subscriptions.lookup_by_subscription_ref(table_ref, subscription_ref) do
      {:ok, key, entry} ->
        cancel_stream(state, table_ref, key, entry)
        {:reply, :ok, state}

      {:error, :missing_subscription} ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:command, proto_msg}, _from, state) do
    send_to_tws(state, proto_msg)
    {:reply, :ok, state}
  end

  def handle_call(:next_valid_id, _from, state) do
    {:reply, next_order_id(state), state}
  end

  def handle_call(:reserve_order_id, _from, state) do
    with :ok <- check_ready(state),
         {:ok, order_id, state} <- take_order_id(nil, state) do
      {:reply, {:ok, order_id}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:client_id, _from, state) do
    {:reply, state.client_id, state}
  end

  def handle_call({:subscribe_global, subscriber, request_module}, _from, state) do
    table_ref = state.subscriptions_table_ref
    key = {:global, request_module}
    subscription_ref = make_ref()
    monitor_ref = Process.monitor(subscriber)

    Subscriptions.register_stream(table_ref, key, subscriber, monitor_ref, subscription_ref, request_module)
    {:reply, {:ok, subscription_ref}, state}
  end

  def handle_call({:subscribe_system, subscriber}, _from, state) do
    {:reply, {:ok, register_listener(state, :system, subscriber)}, state}
  end

  def handle_call({:subscribe_orders, subscriber}, _from, state) do
    {:reply, {:ok, register_listener(state, :orders, subscriber)}, state}
  end

  def handle_call(:ready?, _from, state) do
    {:reply, check_ready(state) == :ok, state}
  end

  def handle_info({:request_timeout, key}, state) do
    table_ref = state.subscriptions_table_ref

    case Subscriptions.lookup(table_ref, key) do
      {:ok, %{type: :request, from: from}} ->
        GenServer.reply(from, {:error, :timeout})
        Subscriptions.remove_subscription(table_ref, key)

      _ ->
        :ok
    end

    {:noreply, state}
  end

  def handle_info({:DOWN, monitor_ref, :process, _pid, _reason}, state) do
    table_ref = state.subscriptions_table_ref

    case Subscriptions.lookup_by_monitor_ref(table_ref, monitor_ref) do
      {:ok, key, %{cancel_on_exit: false}} ->
        Subscriptions.remove_subscription(table_ref, key)

      {:ok, key, entry} ->
        cancel_stream(state, table_ref, key, entry)

      {:error, :missing_subscription} ->
        :ok
    end

    {:noreply, state}
  end

  defp optional_capabilities(state) do
    case validate_server_version_for(:optional_capabilities, state) do
      {:ok, :required_version_met} ->
        state.optional_capabilities

      _ ->
        nil
    end
  end

  defp validate_server_version_for(message_type, state) do
    with {:ok, required_version} <- Constants.ServerVersions.version_for(message_type),
         true <- state.server_version >= required_version do
      {:ok, :required_version_met}
    else
      _ ->
        {:error, {:required_version_unmet, message_type, state.server_version}}
    end
  end

  defp check_ready(%{status: :connected, api_ready: true}), do: :ok
  defp check_ready(%{status: :disconnected}), do: {:error, :not_connected}
  defp check_ready(_state), do: {:error, :not_ready}

  defp cleanup_failed_stream(table_ref, subscription_ref) do
    case Subscriptions.lookup_by_subscription_ref(table_ref, subscription_ref) do
      {:ok, key, %{monitor_ref: monitor_ref}} ->
        Process.demonitor(monitor_ref, [:flush])
        Subscriptions.remove_subscription(table_ref, key)

      {:error, :missing_subscription} ->
        :ok
    end
  end

  defp send_to_tws(state, msg) do
    case Messages.Requests.encode_request(msg) do
      {:ok, encoded} ->
        Connection.send_message(state.connection, encoded)

      :error ->
        Logger.error("Error encoding request: #{inspect(msg)}")
        {:error, :encode_error}
    end
  end

  defp cancel_stream(state, table_ref, key, %{monitor_ref: monitor_ref, request_module: request_module} = entry) do
    Process.demonitor(monitor_ref, [:flush])

    case Conversations.cancel_request_for(request_module) do
      {:ok, cancel_module} ->
        case key do
          {:request_id, req_id} ->
            send_to_tws(state, cancel_message(cancel_module, :req_id, req_id, entry))

          {:order_id, order_id} ->
            send_to_tws(state, cancel_message(cancel_module, :order_id, order_id, entry))

          {:global, _request_module} ->
            send_to_tws(state, struct!(cancel_module))
        end

      :error ->
        :ok
    end

    Subscriptions.remove_subscription(table_ref, key)
  end

  defp cancel_message(cancel_module, id_field, id_value, %{request: request}) do
    cancel_module
    |> struct!(%{id_field => id_value})
    |> copy_cancel_fields(request)
  end

  defp cancel_message(cancel_module, id_field, id_value, _entry) do
    struct!(cancel_module, %{id_field => id_value})
  end

  defp copy_cancel_fields(cancel, request) when is_struct(request) do
    ignored_fields = [:__unknown_fields__, :req_id, :order_id]

    fields =
      cancel
      |> Map.from_struct()
      |> Map.keys()
      |> Kernel.--(ignored_fields)

    request
    |> Map.from_struct()
    |> Map.take(fields)
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
    |> then(&struct!(cancel, &1))
  end

  defp copy_cancel_fields(cancel, _request), do: cancel

  defp register_listener(state, kind, subscriber) do
    subscription_ref = make_ref()
    monitor_ref = Process.monitor(subscriber)

    Subscriptions.register_stream(
      state.subscriptions_table_ref,
      {kind, subscription_ref},
      subscriber,
      monitor_ref,
      subscription_ref,
      kind
    )

    subscription_ref
  end

  defp register_order_stream(state, order_id, subscriber, request, opts) do
    table_ref = state.subscriptions_table_ref
    key = {:order_id, order_id}

    case Subscriptions.lookup(table_ref, key) do
      {:ok, %{subscriber: ^subscriber, subscription_ref: subscription_ref}} ->
        {:ok, :existing, subscription_ref}

      {:ok, _entry} ->
        {:error, :order_id_in_use}

      {:error, :missing_subscription} ->
        subscription_ref = make_ref()
        monitor_ref = Process.monitor(subscriber)

        Subscriptions.register_stream(
          table_ref,
          key,
          subscriber,
          monitor_ref,
          subscription_ref,
          Proto.PlaceOrderRequest,
          request,
          Keyword.take(opts, [:cancel_on_exit])
        )

        {:ok, :new, subscription_ref}
    end
  end

  # Highest of the sequence reported by TWS and what this client already used, so an ID is not
  # reused while a new NextValidId is still on its way.
  defp next_order_id(%{next_valid_id: next_valid_id, last_order_id: nil}), do: next_valid_id
  defp next_order_id(%{next_valid_id: nil}), do: nil
  defp next_order_id(%{next_valid_id: next_valid_id, last_order_id: last}), do: max(next_valid_id, last + 1)

  defp take_order_id(requested, state) do
    order_id = requested || next_order_id(state)

    cond do
      is_nil(order_id) -> {:error, :not_ready}
      order_id >= Subscriptions.first_reserved_request_id() -> {:error, :order_id_out_of_range}
      true -> {:ok, order_id, %{state | last_order_id: max(order_id, state.last_order_id || order_id)}}
    end
  end

  defp set_correlation_id(message_type, proto_msg, id) do
    case Conversations.conversation_for(message_type) do
      {:ok, %{correlation: :global}} -> proto_msg
      _ -> %{proto_msg | req_id: id}
    end
  end

  defp dispatch_message(%Types.Error{id: id} = error, state) when is_integer(id) and id > 0 do
    table_ref = state.subscriptions_table_ref
    key = {:request_id, id}

    case Subscriptions.lookup(table_ref, key) do
      {:ok, %{type: :request} = entry} ->
        complete_conversation(table_ref, key, entry, {:error, error})

      {:ok, %{type: :stream, subscriber: subscriber, subscription_ref: ref}} ->
        send(subscriber, {:ib_ex, ref, {:error, error}})

      _ ->
        if id < Subscriptions.first_reserved_request_id(), do: dispatch_order_error(error, table_ref)
    end
  end

  defp dispatch_message(%Types.Error{} = error, state) do
    dispatch_system_message(error, state.subscriptions_table_ref)
  end

  defp dispatch_message(%Types.Info{} = info, state) do
    dispatch_system_message(info, state.subscriptions_table_ref)
  end

  defp dispatch_message(%module{} = msg, state)
       when module in [Proto.OpenOrder, Proto.OrderStatus, Proto.OrderBound] do
    dispatch_order_message(module, msg, state)
  end

  # Live executions carry no request ID (TWS sends -1)
  defp dispatch_message(%Proto.ExecutionDetails{req_id: req_id} = msg, state) when req_id in [nil, -1] do
    notify_order_subscribers(msg, state.subscriptions_table_ref)
    dispatch_by_module(Proto.ExecutionDetails, msg, state.subscriptions_table_ref)
  end

  defp dispatch_message(%Proto.CommissionAndFeesReport{} = msg, state) do
    notify_order_subscribers(msg, state.subscriptions_table_ref)
    dispatch_by_module(Proto.CommissionAndFeesReport, msg, state.subscriptions_table_ref)
  end

  defp dispatch_message(%module{} = msg, state) do
    table_ref = state.subscriptions_table_ref

    case Map.get(msg, :req_id) do
      nil -> dispatch_by_module(module, msg, table_ref)
      req_id -> dispatch_by_req_id({:request_id, req_id}, msg, module, table_ref)
    end
  end

  defp dispatch_message(_msg, _state), do: :ok

  defp dispatch_order_error(error, table_ref) do
    subscriber =
      case Subscriptions.lookup(table_ref, {:order_id, error.id}) do
        {:ok, %{type: :stream, subscriber: subscriber, subscription_ref: ref}} ->
          send(subscriber, {:ib_ex, ref, {:error, error}})
          subscriber

        _ ->
          nil
      end

    notify_order_subscribers({:error, error}, table_ref, subscriber)
  end

  defp notify_connection(_status, %{subscriptions_table_ref: nil}), do: :ok

  defp notify_connection(status, state),
    do: notify_order_subscribers({:connection, status}, state.subscriptions_table_ref)

  # `already_notified` is the pid that received the message through the order's own subscription
  defp notify_order_subscribers(msg, table_ref, already_notified \\ nil) do
    table_ref
    |> Subscriptions.order_subscribers()
    |> Enum.reject(&(&1.subscriber == already_notified))
    |> Enum.each(fn %{subscriber: subscriber, subscription_ref: ref} -> send(subscriber, {:ib_ex, ref, msg}) end)
  end

  defp dispatch_system_message(msg, table_ref) do
    table_ref
    |> Subscriptions.system_subscribers()
    |> Enum.each(fn %{subscriber: subscriber, subscription_ref: ref} ->
      send(subscriber, {:ib_ex, ref, msg})
    end)
  end

  defp dispatch_by_req_id(key, msg, module, table_ref) do
    case Subscriptions.lookup(table_ref, key) do
      {:ok, %{type: :request} = entry} ->
        handle_conversation_response(table_ref, key, msg, module, entry)

      {:ok, %{type: :stream, subscriber: subscriber, subscription_ref: ref}} ->
        send(subscriber, {:ib_ex, ref, msg})

      _ ->
        :ok
    end
  end

  defp dispatch_order_message(module, msg, state) do
    table_ref = state.subscriptions_table_ref
    key = {:order_id, msg.order_id}

    case own_order?(msg, state.client_id) && Subscriptions.lookup(table_ref, key) do
      {:ok, %{type: :stream, subscriber: subscriber, subscription_ref: ref} = entry} ->
        send(subscriber, {:ib_ex, ref, msg})
        notify_order_subscribers(msg, table_ref, subscriber)
        maybe_append_open_order(msg, table_ref)

        if terminal_order_status?(module, msg) do
          Process.demonitor(entry.monitor_ref, [:flush])
          Subscriptions.remove_subscription(table_ref, key)
        end

      _ ->
        notify_order_subscribers(msg, table_ref)
        dispatch_by_module(module, msg, table_ref)
    end
  end

  # Order IDs are only unique per API client, so another client's order must not match ours
  defp own_order?(%Proto.OpenOrder{order: %Proto.Order{client_id: id}}, client_id), do: id in [nil, client_id]
  defp own_order?(%Proto.OpenOrder{}, _client_id), do: true
  defp own_order?(%{client_id: id}, client_id), do: id in [nil, client_id]

  # An order with its own subscription still belongs in the result of an open orders request
  defp maybe_append_open_order(%Proto.OpenOrder{} = msg, table_ref) do
    for request_module <- [Proto.OpenOrdersRequest, Proto.AllOpenOrdersRequest] do
      Subscriptions.append_response(table_ref, {:global, request_module}, msg)
    end
  end

  defp maybe_append_open_order(_msg, _table_ref), do: :ok

  defp handle_conversation_response(table_ref, key, msg, module, entry) do
    {:ok, shape} = Conversations.conversation_for(entry.request_module)

    case shape.type do
      :request_response ->
        complete_conversation(table_ref, key, entry, {:ok, msg})

      :bounded_stream ->
        if Conversations.end_marker?(module) do
          {:ok, buffer} = Subscriptions.complete_request(table_ref, key)
          complete_conversation(table_ref, key, entry, {:ok, buffer})
        else
          Subscriptions.append_response(table_ref, key, msg)
        end
    end
  end

  defp complete_conversation(table_ref, key, %{from: from, timer_ref: timer_ref}, reply) do
    Process.cancel_timer(timer_ref)
    GenServer.reply(from, reply)
    Subscriptions.remove_subscription(table_ref, key)
  end

  defp dispatch_by_module(module, msg, table_ref) do
    case find_global_conversation(module, table_ref) do
      {:ok, _key, %{type: :stream, subscriber: subscriber, subscription_ref: ref}} ->
        send(subscriber, {:ib_ex, ref, msg})

      {:ok, key, %{type: :request} = entry} ->
        handle_conversation_response(table_ref, key, msg, module, entry)

      :not_found ->
        case Subscriptions.lookup(table_ref, module) do
          {:ok, pid} when is_pid(pid) ->
            GenServer.cast(pid, {:message_received, msg})

          _ ->
            :ok
        end
    end
  end

  defp find_global_conversation(response_module, table_ref) do
    request_modules = Conversations.requests_for_response(response_module)

    Enum.find_value(request_modules, :not_found, fn request_module ->
      key = {:global, request_module}

      case Subscriptions.lookup(table_ref, key) do
        {:ok, entry} -> {:ok, key, entry}
        _ -> nil
      end
    end)
  end

  defp maybe_trace(msg, %{trace_messages: true}) do
    case Process.whereis(IbEx.TraceServer) do
      pid when is_pid(pid) -> GenServer.cast(pid, {:trace, msg})
      nil -> :ok
    end
  end

  defp maybe_trace(_msg, _state), do: :ok

  defp terminal_order_status?(module, msg) do
    module == Proto.OrderStatus and msg.status in @terminal_order_statuses
  end
end
