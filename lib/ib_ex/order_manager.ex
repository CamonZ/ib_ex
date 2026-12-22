defmodule IbEx.OrderManager do
  @moduledoc """
  GenServer that places, modifies, cancels, tracks and recovers orders.

  Provides a simple API for placing orders using shorthand contract tuples and
  keyword options. Translates raw TWS proto messages into domain-friendly events
  and publishes them via Phoenix.PubSub on per-order topics.

  ## Usage

      # Start dependencies
      {:ok, client} = IbEx.Client.start_link(...)
      {:ok, resolver} = IbEx.Client.ContractResolver.start_link(client: client)

      # Start the OrderManager
      {:ok, manager} = IbEx.OrderManager.start_link(
        client: client,
        resolver: resolver,
        pubsub: MyApp.PubSub
      )

      # Subscribe to the order topic BEFORE placing
      order_id = "my-order-1"
      Phoenix.PubSub.subscribe(MyApp.PubSub, "ib_ex:orders:\#{order_id}")

      # Place an order (blocks until TWS confirms with perm_id)
      :ok = IbEx.OrderManager.place(manager, order_id, {:stock, "AAPL"}, :buy, 100, limit: 150.0, order_ref: order_id)

      # Receive events
      receive do
        {:order_status, %{status: :submitted}} -> IO.puts("Submitted!")
        {:order_accepted, %{}} -> IO.puts("Accepted!")
        {:order_error, %{code: code, message: msg}} -> IO.puts("Error \#{code}: \#{msg}")
      end

      :ok = IbEx.OrderManager.modify(manager, order_id, limit: 151.0)
      :ok = IbEx.OrderManager.cancel(manager, order_id)

  ## Event types

  Events are broadcast on the topic `"ib_ex:orders:<order_id>"`:

  * `{:order_status, %{status: atom | String.t(), filled: Decimal.t(), remaining: Decimal.t(), avg_price: Decimal.t()}}`
    -- also carries `perm_id`, `session_order_id` and `why_held`. A status this library does not
    know is passed on as the string TWS sent.
  * `{:order_accepted, %{}}`
  * `{:order_error, %{code: integer, message: String.t(), rejected: boolean}}` -- also carries
    `session_order_id` and `advanced_order_reject_json`. TWS reports warnings the same way as errors;
    `rejected` is `true` only for codes that refuse the placement or change
    (see `IbEx.Client.Constants.OrderErrors`).
  * `{:order_execution, execution}` -- a fill, see `t:execution/0`. If TWS corrects an earlier fill, the
    event has `corrects: <exec_id>` and replaces that fill rather than adding to it.
  * `{:order_commission, %{exec_id: String.t(), commission: Decimal.t(), currency: String.t(), realized_pnl: Decimal.t() | nil}}`
  * `{:order_adopted, order}` -- the manager started tracking an order it did not place, see `t:order/0`

  Every event is also broadcast on `"ib_ex:orders"` as `{:order_event, order_id, event}`, where `order_id`
  is `nil` if the event could not be tied to a known order. That topic also carries:

  * `{:orders_recovered, summary}` -- a recovery finished, see `recover/2`
  * `{:orders_recovery_failed, reason}`

  Executions and commissions can arrive after the order reached a terminal status. They are still
  delivered: finished orders are remembered, up to `:finished_limit`.

  ## Tracking orders placed elsewhere

  TWS also reports orders this process did not place, for example those from before a restart, from
  another API client, or entered by hand. They are matched by `perm_id`, or else by session order ID, and
  unknown ones are adopted. An adopted order is known by its `order_ref`, or by `"perm:<perm_id>"` if it has
  none or the `order_ref` is already taken. Placing with `order_ref: order_id` therefore lets an order keep its
  ID across restarts.

  An order stays open in TWS when the manager stops, unless `cancel_on_exit: true` is given.
  """

  use GenServer

  alias IbEx.Client
  alias IbEx.Client.Constants.OrderErrors
  alias IbEx.Client.ContractResolver
  alias IbEx.Client.Executions
  alias IbEx.Client.Orders
  alias IbEx.Client.Proto.Protobuf, as: Proto
  alias IbEx.Client.Types
  alias IbEx.Client.Utils
  alias IbEx.OrderManager.OrderBuilder

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type order_id :: String.t()
  @type action :: :buy | :sell
  @type contract_spec ::
          {:stock, symbol :: String.t()}
          | {:stock, symbol :: String.t(), currency :: String.t()}
          | {:forex, symbol :: String.t(), currency :: String.t()}
          | {:future, symbol :: String.t(), expiry :: String.t()}
          | {:option, symbol :: String.t(), expiry :: String.t(), strike :: number(), :call | :put}

  @typedoc """
  Order status. `:rejected` is set by this library when TWS refused the order with an error.
  Statuses not known to the library are passed on as strings.
  """
  @type status ::
          :api_pending
          | :pending_submit
          | :pending_cancel
          | :pre_submitted
          | :submitted
          | :filled
          | :cancelled
          | :inactive
          | :api_cancelled
          | :rejected
          | String.t()
  @type server :: GenServer.server()

  @type order_opt ::
          {:limit, number() | Decimal.t()}
          | {:stop, number() | Decimal.t()}
          | {:tif, atom() | String.t()}
          | {:outside_rth, boolean()}
          | {:transmit, boolean()}
          | {:order_ref, String.t()}
          | {:account, String.t()}
          | {:order_fields, keyword() | map()}
  @type place_opt :: order_opt | {:exchange, String.t()} | {:currency, String.t()} | {:timeout, timeout()}
  @type modify_opt :: order_opt | {:quantity, number() | Decimal.t()}

  @typedoc "Why the outcome of a request that may have reached TWS is not known."
  @type unknown_reason :: :timeout | :disconnected | {:send_failed, term()}

  @type execution :: %{
          exec_id: String.t(),
          corrects: String.t() | nil,
          perm_id: integer() | nil,
          session_order_id: integer() | nil,
          client_id: integer() | nil,
          order_ref: String.t() | nil,
          account: String.t() | nil,
          contract: Proto.Contract.t() | nil,
          side: String.t() | nil,
          quantity: Decimal.t() | nil,
          price: Decimal.t() | nil,
          cumulative_quantity: Decimal.t() | nil,
          avg_price: Decimal.t() | nil,
          exchange: String.t() | nil,
          time: String.t() | nil,
          commission: commission() | nil
        }

  @type commission :: %{
          exec_id: String.t(),
          commission: Decimal.t() | nil,
          currency: String.t() | nil,
          realized_pnl: Decimal.t() | nil
        }

  @typedoc """
  A tracked order.

  * `active` -- `false` once the order is filled, cancelled, inactive or rejected
  * `origin` -- `:placed` by this manager, or `:adopted` from what TWS reported
  * `session_order_id` -- the TWS order ID, unique only within `client_id`
  * `perm_id` -- permanent TWS identifier, `nil` until TWS acknowledged the order
  * `status`, `filled`, `remaining`, `avg_price` -- `nil` until TWS reports them
  * `executions` -- latest revision of each fill, each with its `commission` once reported
  """
  @type order :: %{
          id: order_id(),
          active: boolean(),
          origin: :placed | :adopted,
          session_order_id: integer() | nil,
          client_id: integer() | nil,
          perm_id: integer() | nil,
          order_ref: String.t() | nil,
          account: String.t() | nil,
          contract: Proto.Contract.t() | nil,
          order: Proto.Order.t() | nil,
          status: status() | nil,
          filled: Decimal.t() | nil,
          remaining: Decimal.t() | nil,
          avg_price: Decimal.t() | nil,
          last_error: Types.Error.t() | nil,
          executions: [execution()]
        }

  @type order_status_event ::
          {:order_status,
           %{
             required(:status) => status(),
             required(:filled) => Decimal.t() | nil,
             required(:remaining) => Decimal.t() | nil,
             required(:avg_price) => Decimal.t() | nil,
             optional(atom()) => term()
           }}
  @type order_accepted_event :: {:order_accepted, %{}}
  @type order_error_event ::
          {:order_error, %{required(:code) => integer(), required(:message) => String.t(), optional(atom()) => term()}}
  @type order_event ::
          order_status_event
          | order_accepted_event
          | order_error_event
          | {:order_execution, execution()}
          | {:order_commission, commission()}
          | {:order_adopted, order()}

  @typedoc """
  Result of a recovery, as order IDs.

  * `open` -- open in TWS
  * `completed` -- reported by TWS as completed
  * `unresolved` -- tracked as active, but TWS reported them neither open nor completed. What happened
    to them is not known; they are left as they are.
  """
  @type recovery_summary :: %{open: [order_id()], completed: [order_id()], unresolved: [order_id()]}

  @status_mapping %{
    "ApiPending" => :api_pending,
    "PendingSubmit" => :pending_submit,
    "PendingCancel" => :pending_cancel,
    "PreSubmitted" => :pre_submitted,
    "Submitted" => :submitted,
    "Filled" => :filled,
    "Cancelled" => :cancelled,
    "Inactive" => :inactive,
    "ApiCancelled" => :api_cancelled
  }

  @terminal_statuses [:filled, :cancelled, :api_cancelled, :inactive, :rejected]
  @working_statuses [:api_pending, :pending_submit, :pending_cancel, :pre_submitted, :submitted]
  # An inactive order can be activated again, and a working status outweighs an earlier error
  @revivable_statuses [:inactive, :rejected]

  # Client errors returned before anything is written to the connection
  @not_sent [:not_connected, :not_ready, :order_id_out_of_range, :order_id_in_use, :encode_error]

  @default_place_timeout 30_000
  @default_recovery_timeout 10_000
  @default_finished_limit 1_000
  @attach_interval 1_000
  @unset_double 1.7976931348623157e308

  # ---------------------------------------------------------------------------
  # Internal state
  # ---------------------------------------------------------------------------

  defstruct client: nil,
            resolver: nil,
            pubsub: nil,
            auto_recover: false,
            cancel_on_exit: false,
            finished_limit: @default_finished_limit,
            client_id: nil,
            client_monitor: nil,
            orders: %{},
            finished: %{},
            refs: %{},
            exec_index: %{},
            pending_placements: %{},
            seen_open_orders: MapSet.new(),
            recovery: nil,
            early_commissions: %{}

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Starts the Order Manager.

  ## Options

  * `:client` (required) -- pid of the `IbEx.Client` GenServer
  * `:resolver` (required) -- pid of a `IbEx.Client.ContractResolver` GenServer
  * `:pubsub` (required) -- Phoenix.PubSub server name
  * `:name` -- optional registered name for this GenServer
  * `:auto_recover` -- run `recover/2` when the connection becomes ready, including after
    every reconnect. Default: `false`
  * `:cancel_on_exit` -- cancel the orders placed by this manager when it stops. Default: `false`
  * `:finished_limit` -- how many finished orders to remember. Default: `#{@default_finished_limit}`
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {server_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, server_opts)
  end

  @doc """
  Places an order. Blocks until TWS confirms acceptance (non-zero perm_id) or refuses the order.

  ## Arguments

  * `manager` -- pid or name of the OrderManager
  * `order_id` -- caller-provided string identifier for the order
  * `contract_spec` -- shorthand tuple (e.g. `{:stock, "AAPL"}`)
  * `action` -- `:buy` or `:sell`
  * `quantity` -- positive integer
  * `opts` -- keyword list of order options

  ## Order type inference

  * No price keyword -> MKT
  * `limit:` -> LMT
  * `stop:` -> STP
  * `stop:` + `limit:` -> STP LMT

  ## Other options

  * `:tif` -- time in force as atom (`:day`, `:gtc`, etc.). Default: `:day`
  * `:outside_rth` -- trade outside regular hours. Default: `false`
  * `:transmit` -- transmit order to exchange. Default: `true`
  * `:exchange` -- override the exchange from contract resolution
  * `:currency` -- override the currency from contract resolution
  * `:order_ref` -- free-text reference stored by TWS with the order and its executions
  * `:account` -- account to place the order in
  * `:order_fields` -- keyword list or map of any other `Proto.Order` fields, applied last, e.g.
    `[order_type: "TRAIL", trailing_percent: 2.0]`. Values are sent as given.
  * `:timeout` -- how long to wait for TWS after sending, in milliseconds. Default: `#{@default_place_timeout}`

  ## Return values

  * `:ok` -- TWS acknowledged the order. An exchange can still reject it later; that arrives as events.
  * `{:error, reason}` -- the order is not working: it was not sent, or TWS refused it. A refusal is
    returned as `{:error, %IbEx.Client.Types.Error{}}`.
  * `{:unknown, reason}` -- the order may have reached TWS, but no answer came back. It stays tracked, later
    events are delivered as usual, and `recover/2` can establish what happened. It is not sent again.
  """
  @spec place(server(), order_id, contract_spec, action, pos_integer(), [place_opt]) ::
          :ok | {:error, term()} | {:unknown, unknown_reason()}
  def place(manager, order_id, contract_spec, action, quantity, opts \\ [])

  def place(manager, order_id, contract_spec, action, quantity, opts)
      when is_binary(order_id) and is_tuple(contract_spec) and action in [:buy, :sell] and is_integer(quantity) and
             quantity > 0 do
    # The manager limits the wait, so that it can report an unknown outcome instead of the call exiting
    GenServer.call(manager, {:place, order_id, contract_spec, action, quantity, opts}, :infinity)
  end

  def place(_manager, _order_id, _contract_spec, _action, _quantity, _opts), do: {:error, :invalid_args}

  @doc """
  Changes an active order, keeping its identity.

  Accepts `:quantity` and the order options of `place/6` (`:limit`, `:stop`, `:tif`, `:outside_rth`,
  `:transmit`, `:order_ref`, `:account`, `:order_fields`). Anything not given keeps its current value. The
  order type does not change unless set through `:order_fields`.

  Returns `:ok` once the change is sent. TWS does not acknowledge changes separately: the result shows as
  `:order_status` events, or as an `:order_error` event with `rejected: true`, in which case the order
  continues unchanged.

  Returns `{:error, :not_found}` if there is no such active order, `{:error, :not_owned}` if it belongs to
  another API client and `{:unknown, reason}` if it is not known whether the change was sent.
  """
  @spec modify(server(), order_id, [modify_opt]) :: :ok | {:error, term()} | {:unknown, unknown_reason()}
  def modify(manager, order_id, changes) when is_binary(order_id) and is_list(changes) do
    GenServer.call(manager, {:modify, order_id, changes}, :infinity)
  end

  def modify(_manager, _order_id, _changes), do: {:error, :invalid_args}

  @doc """
  Cancels an order by its caller-provided order_id.

  Looks up the session_order_id from internal mapping and delegates to
  `IbEx.Client.Orders.cancel/3`.

  Returns `:ok` once the cancellation is requested; the outcome arrives as events. Returns
  `{:error, :not_found}` if there is no such active order, `{:error, :not_owned}` if it belongs to
  another API client, or `{:error, :not_connected}`.
  """
  @spec cancel(server(), order_id, keyword()) ::
          :ok | {:error, :not_found | :not_owned | :not_connected | :invalid_args}
  def cancel(manager, order_id, opts \\ [])
  def cancel(manager, order_id, opts) when is_binary(order_id), do: GenServer.call(manager, {:cancel, order_id, opts})
  def cancel(_manager, _order_id, _opts), do: {:error, :invalid_args}

  @doc """
  Returns a tracked order, active or finished.
  """
  @spec get(server(), order_id) :: {:ok, order()} | {:error, :not_found}
  def get(manager, order_id), do: GenServer.call(manager, {:get, order_id})

  @doc """
  Returns the tracked orders: `:all`, only the `:active` or only the `:finished` ones.
  """
  @spec list(server(), :all | :active | :finished) :: [order()]
  def list(manager, filter \\ :all) when filter in [:all, :active, :finished] do
    GenServer.call(manager, {:list, filter})
  end

  @doc """
  Reads open orders, executions and completed orders back from TWS.

  Use it after a restart or a reconnect, or start the manager with `auto_recover: true`. Orders
  already tracked are updated and others are adopted. Events are broadcast for whatever is new; executions
  already seen are not repeated. Blocks the caller but not the manager. A call made while a recovery
  is running waits for that one.

  Which executions and completed orders are available is up to TWS, usually those of the current day.

  ## Options

  * `:scope` -- `:all` for open orders of every API client and those entered in TWS, `:client` for
    those of this API client. Default: `:all`
  * `:execution_filter` -- filter passed to `IbEx.Client.Executions.request/3`
  * `:timeout` -- timeout for each of the three requests in milliseconds. Default: `#{@default_recovery_timeout}`

  Returns `{:ok, summary}` (see `t:recovery_summary/0`) or `{:error, reason}`. The result is also broadcast
  on `"ib_ex:orders"`.
  """
  @spec recover(server(), keyword()) :: {:ok, recovery_summary()} | {:error, term()}
  def recover(manager, opts \\ []), do: GenServer.call(manager, {:recover, opts}, :infinity)

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl true
  def init(opts) do
    state = %__MODULE__{
      client: Keyword.fetch!(opts, :client),
      resolver: Keyword.fetch!(opts, :resolver),
      pubsub: Keyword.fetch!(opts, :pubsub),
      auto_recover: Keyword.get(opts, :auto_recover, false),
      cancel_on_exit: Keyword.get(opts, :cancel_on_exit, false),
      finished_limit: Keyword.get(opts, :finished_limit, @default_finished_limit)
    }

    {:ok, attach(state)}
  end

  @impl true
  def handle_call({:place, order_id, contract_spec, action, quantity, opts}, from, state) do
    state = attach(state)

    with :ok <- check_unused(state, order_id),
         {:ok, order} <- OrderBuilder.build(action, quantity, opts),
         {:ok, contract} <- resolve_contract(state, contract_spec, opts),
         {:ok, session_order_id} <- reserve_order_id(state) do
      entry =
        new_entry(order_id, :placed, %{
          session_order_id: session_order_id,
          client_id: state.client_id,
          order_ref: order.order_ref,
          account: order.account,
          contract: contract,
          order: order
        })

      case send_order(state, entry) do
        {:ok, ref} ->
          state = state |> forget(order_id) |> store(entry) |> put_ref(ref, order_id)
          {:noreply, add_pending(state, order_id, from, Keyword.get(opts, :timeout, @default_place_timeout))}

        {:unknown, _reason} = unknown ->
          {:reply, unknown, state |> forget(order_id) |> store(entry)}

        {:error, _reason} = error ->
          {:reply, error, state}
      end
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:modify, order_id, changes}, _from, state) do
    state = attach(state)

    with {:ok, entry} <- fetch_own_active(state, order_id),
         {:ok, current} <- fetch_order_details(entry),
         {:ok, order} <- OrderBuilder.apply_options(current, changes) do
      changed = %{
        entry
        | order: order,
          order_ref: order.order_ref,
          account: order.account,
          before_modify: entry.before_modify || entry.order
      }

      case send_order(state, changed) do
        {:ok, ref} -> {:reply, :ok, state |> store(changed) |> put_ref(ref, order_id)}
        {:unknown, _reason} = unknown -> {:reply, unknown, store(state, changed)}
        {:error, _reason} = error -> {:reply, error, state}
      end
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:cancel, order_id, opts}, _from, state) do
    with {:ok, entry} <- fetch_own_active(state, order_id),
         true <- client_ready?(state) || {:error, :not_connected} do
      {:reply, Orders.cancel(state.client, entry.session_order_id, opts), state}
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:get, order_id}, _from, state) do
    case fetch_entry(state, order_id) do
      nil -> {:reply, {:error, :not_found}, state}
      entry -> {:reply, {:ok, to_public(entry)}, state}
    end
  end

  def handle_call({:list, filter}, _from, state) do
    entries =
      case filter do
        :all -> Map.values(state.orders) ++ Map.values(state.finished)
        :active -> Map.values(state.orders)
        :finished -> Map.values(state.finished)
      end

    {:reply, Enum.map(entries, &to_public/1), state}
  end

  def handle_call({:recover, opts}, from, state) do
    state = attach(state)

    cond do
      state.recovery -> {:noreply, add_recovery_waiter(state, from)}
      client_ready?(state) -> {:noreply, state |> start_recovery(opts) |> add_recovery_waiter(from)}
      true -> {:reply, {:error, :not_connected}, state}
    end
  end

  @impl true
  def handle_info({:ib_ex, ref, %Proto.OrderBound{} = msg}, state) do
    id = locate(state, ref, msg.perm_id, msg.client_id, msg.order_id)
    {:noreply, acknowledge(state, id, msg.perm_id, nil)}
  end

  def handle_info({:ib_ex, ref, %Proto.OrderStatus{} = msg}, state) do
    id = locate(state, ref, msg.perm_id, msg.client_id, msg.order_id)
    status = map_status(msg.status)

    event =
      {:order_status,
       %{
         status: status,
         filled: Utils.to_decimal(msg.filled),
         remaining: Utils.to_decimal(msg.remaining),
         avg_price: Utils.to_decimal(msg.avg_fill_price),
         perm_id: msg.perm_id,
         session_order_id: msg.order_id,
         why_held: msg.why_held
       }}

    state = acknowledge(state, id, msg.perm_id, status)
    broadcast(state, id, event)
    {:noreply, apply_status(state, id, event)}
  end

  def handle_info({:ib_ex, ref, %Proto.OpenOrder{} = msg}, state) do
    {:noreply, apply_open_order(state, ref, msg)}
  end

  def handle_info({:ib_ex, _ref, %Proto.ExecutionDetails{} = msg}, state) do
    {:noreply, apply_execution(state, msg)}
  end

  def handle_info({:ib_ex, _ref, %Proto.CommissionAndFeesReport{} = msg}, state) do
    {:noreply, apply_commission(state, commission(msg))}
  end

  def handle_info({:ib_ex, ref, {:error, %Types.Error{} = error}}, state) do
    id = locate(state, ref, nil, state.client_id, error.id)
    {:noreply, apply_error(state, id, error)}
  end

  def handle_info({:ib_ex, _ref, {:connection, :up}}, state) do
    {:noreply, if(state.auto_recover, do: start_recovery(state, []), else: state)}
  end

  def handle_info({:ib_ex, _ref, {:connection, :down}}, state) do
    {:noreply, connection_lost(state)}
  end

  def handle_info({:ib_ex, _ref, _msg}, state) do
    {:noreply, state}
  end

  def handle_info({:placement_timeout, order_id, token}, state) do
    case state.pending_placements do
      %{^order_id => %{token: ^token}} -> {:noreply, resolve_pending(state, order_id, {:unknown, :timeout})}
      _ -> {:noreply, state}
    end
  end

  def handle_info({task_ref, result}, %{recovery: %{task: %Task{ref: task_ref}}} = state) do
    Process.demonitor(task_ref, [:flush])
    {:noreply, finish_recovery(state, result)}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{client_monitor: monitor} = state) do
    state = connection_lost(%{state | client_monitor: nil})
    {:noreply, schedule_attach(state)}
  end

  def handle_info(:attach, state), do: {:noreply, attach(state)}

  def handle_info(_msg, state), do: {:noreply, state}

  # ---------------------------------------------------------------------------
  # Client connection
  # ---------------------------------------------------------------------------

  # Subscribes to order activity. Repeated after the client process was restarted.
  defp attach(%{client_monitor: nil} = state) do
    monitor = Process.monitor(state.client)

    try do
      client_id = Client.client_id(state.client)
      {:ok, _ref} = Client.subscribe_orders(state.client)
      state = %{state | client_monitor: monitor, client_id: client_id}
      if state.auto_recover and client_ready?(state), do: start_recovery(state, []), else: state
    catch
      :exit, _reason ->
        Process.demonitor(monitor, [:flush])
        schedule_attach(state)
    end
  end

  defp attach(state), do: state

  # A pid never comes back, a registered name can
  defp schedule_attach(%{client: client} = state) do
    unless is_pid(client), do: Process.send_after(self(), :attach, @attach_interval)
    state
  end

  defp client_ready?(state) do
    Client.ready?(state.client)
  catch
    :exit, _reason -> false
  end

  defp connection_lost(state) do
    state =
      state.pending_placements
      |> Map.keys()
      |> Enum.reduce(state, &resolve_pending(&2, &1, {:unknown, :disconnected}))

    if state.recovery do
      Task.shutdown(state.recovery.task, :brutal_kill)
      finish_recovery(state, {:error, :disconnected})
    else
      state
    end
  end

  # ---------------------------------------------------------------------------
  # Placing and modifying
  # ---------------------------------------------------------------------------

  defp check_unused(state, order_id) do
    if Map.has_key?(state.orders, order_id), do: {:error, :order_id_in_use}, else: :ok
  end

  defp resolve_contract(state, contract_spec, opts) do
    with {:ok, details_list} <- ContractResolver.resolve(state.resolver, contract_spec) do
      ContractResolver.pick_contract(details_list, opts)
    end
  catch
    :exit, reason -> {:error, {:contract_resolution_failed, reason}}
  end

  defp reserve_order_id(state) do
    Client.reserve_order_id(state.client)
  catch
    :exit, _reason -> {:error, :not_connected}
  end

  defp send_order(state, entry) do
    opts = [order_id: entry.session_order_id, cancel_on_exit: state.cancel_on_exit]

    case Orders.place(state.client, entry.contract, entry.order, opts) do
      {:ok, ref} -> {:ok, ref}
      {:error, reason} when reason in @not_sent -> {:error, reason}
      {:error, reason} -> {:unknown, {:send_failed, reason}}
    end
  catch
    :exit, {:noproc, _call} -> {:error, :not_connected}
    :exit, reason -> {:unknown, {:send_failed, reason}}
  end

  defp fetch_own_active(state, order_id) do
    case state.orders do
      %{^order_id => %{client_id: client_id, session_order_id: session_order_id} = entry} ->
        # Another client's order ID may belong to a different order of ours
        if own_client?(state, client_id) and session_order_id not in [nil, 0],
          do: {:ok, entry},
          else: {:error, :not_owned}

      _ ->
        {:error, :not_found}
    end
  end

  # TWS leaves out `transmit` when it reports a transmitted order
  defp fetch_order_details(%{order: %Proto.Order{transmit: nil} = order}), do: {:ok, %{order | transmit: true}}
  defp fetch_order_details(%{order: %Proto.Order{} = order}), do: {:ok, order}
  defp fetch_order_details(_entry), do: {:error, :order_details_unknown}

  defp add_pending(state, order_id, from, timeout) do
    token = make_ref()
    timer = if timeout != :infinity, do: Process.send_after(self(), {:placement_timeout, order_id, token}, timeout)
    pending = %{from: from, timer: timer, token: token}
    %{state | pending_placements: Map.put(state.pending_placements, order_id, pending)}
  end

  defp resolve_pending(state, order_id, reply) do
    case Map.pop(state.pending_placements, order_id) do
      {nil, _pending} ->
        state

      {%{from: from, timer: timer}, pending_placements} ->
        if timer, do: Process.cancel_timer(timer)
        GenServer.reply(from, reply)
        %{state | pending_placements: pending_placements}
    end
  end

  # Records the perm_id and answers a waiting place/6
  defp acknowledge(state, nil, _perm_id, _status), do: state

  defp acknowledge(state, id, perm_id, status) do
    entry = fetch_entry(state, id)
    acknowledged = entry.acknowledged or positive?(perm_id)
    dead = status in [:cancelled, :api_cancelled, :inactive]

    state =
      update_entry(state, %{entry | acknowledged: acknowledged, perm_id: positive_or_nil(perm_id) || entry.perm_id})

    cond do
      dead and entry.last_error != nil -> resolve_pending(state, id, {:error, entry.last_error})
      acknowledged -> resolve_pending(state, id, :ok)
      dead -> resolve_pending(state, id, {:error, {:order_status, status}})
      true -> state
    end
  end

  # ---------------------------------------------------------------------------
  # Applying TWS messages
  # ---------------------------------------------------------------------------

  defp apply_status(state, nil, _event), do: state

  defp apply_status(state, id, {:order_status, event}) do
    entry = fetch_entry(state, id)
    updated = Map.merge(entry, Map.take(event, [:status, :filled, :remaining, :avg_price]))

    cond do
      event.status == :inactive and entry.status == :rejected ->
        state

      event.status in @terminal_statuses ->
        store(state, %{updated | active: false})

      entry.active ->
        store(state, updated)

      entry.status in @revivable_statuses and event.status in @working_statuses ->
        store(state, %{updated | active: true})

      # A late working status does not reopen a filled or cancelled order
      true ->
        state
    end
  end

  defp apply_open_order(state, ref, %Proto.OpenOrder{order: order} = msg) do
    order = order || %Proto.Order{}

    case locate(state, ref, order.perm_id, order.client_id, msg.order_id) do
      nil ->
        adopt_open_order(state, msg, order)

      id ->
        entry = fetch_entry(state, id)

        entry = %{
          entry
          | perm_id: positive_or_nil(order.perm_id) || entry.perm_id,
            order_ref: presence(order.order_ref) || entry.order_ref,
            account: presence(order.account) || entry.account,
            contract: msg.contract || entry.contract,
            order: merge_order(entry, order),
            before_modify: nil
        }

        # An order adopted from an execution has no status until now
        reported = msg.order_state && map_status(msg.order_state.status)

        entry =
          if entry.origin == :adopted and is_nil(entry.status),
            do: %{entry | status: reported, active: entry.active and reported not in @terminal_statuses},
            else: entry

        state |> store(entry) |> announce_accepted(id)
    end
  end

  # What-if requests are answered with an open order that does not exist
  defp adopt_open_order(state, _msg, %Proto.Order{what_if: true}), do: state

  defp adopt_open_order(state, msg, order) do
    status = msg.order_state && map_status(msg.order_state.status)

    {_id, state} =
      adopt(state, order.perm_id, order.order_ref, %{
        session_order_id: msg.order_id,
        client_id: order.client_id,
        account: order.account,
        contract: msg.contract,
        order: order,
        status: status,
        active: status not in @terminal_statuses
      })

    state
  end

  # The order as sent is kept as the base for changes, since TWS fills in many defaults when it
  # reports one. Only what can be changed elsewhere is taken over.
  defp merge_order(%{origin: :placed, order: %Proto.Order{} = sent}, reported) do
    reported
    |> Map.take([:total_quantity, :lmt_price, :aux_price, :order_type, :tif, :order_ref, :account])
    |> Enum.reject(fn {_field, value} -> value in [nil, ""] end)
    |> then(&struct!(sent, &1))
  end

  defp merge_order(_entry, reported), do: reported

  defp announce_accepted(state, id) do
    if MapSet.member?(state.seen_open_orders, id) or not Map.has_key?(state.orders, id) do
      state
    else
      broadcast(state, id, {:order_accepted, %{}})
      %{state | seen_open_orders: MapSet.put(state.seen_open_orders, id)}
    end
  end

  defp apply_error(state, id, error) do
    entry = id && fetch_entry(state, id)
    acknowledged = entry != nil and entry.acknowledged

    rejected =
      if acknowledged,
        do: OrderErrors.modification_rejection?(error.code),
        else: OrderErrors.placement_rejection?(error.code)

    broadcast(
      state,
      id,
      {:order_error,
       %{
         code: error.code,
         message: error.message,
         rejected: rejected,
         session_order_id: error.id,
         advanced_order_reject_json: error.advanced_order_reject_json
       }}
    )

    cond do
      is_nil(entry) ->
        state

      rejected and not acknowledged and entry.active ->
        status = if error.code == 202, do: :cancelled, else: :rejected

        state
        |> store(%{entry | last_error: error, status: status, active: false})
        |> resolve_pending(id, {:error, error})

      rejected and entry.before_modify != nil ->
        order = entry.before_modify

        store(state, %{
          entry
          | last_error: error,
            order: order,
            order_ref: order.order_ref,
            account: order.account,
            before_modify: nil
        })

      true ->
        store(state, %{entry | last_error: error})
    end
  end

  defp apply_execution(state, %Proto.ExecutionDetails{execution: nil}), do: state

  defp apply_execution(state, %Proto.ExecutionDetails{execution: exec, contract: contract}) do
    {id, state} =
      case locate(state, nil, exec.perm_id, exec.client_id, exec.order_id) do
        nil ->
          adopt(state, exec.perm_id, exec.order_ref, %{
            session_order_id: exec.order_id,
            client_id: exec.client_id,
            account: exec.acct_number,
            contract: contract
          })

        id ->
          {id, acknowledge(state, id, exec.perm_id, nil)}
      end

    {key, revision} = split_exec_id(exec.exec_id)
    entry = id && fetch_entry(state, id)
    previous = entry && entry.executions[key]

    cond do
      is_nil(entry) ->
        broadcast(state, nil, {:order_execution, execution(exec, contract, nil)})
        state

      # Already seen, or replaced by a later correction
      previous != nil and elem(split_exec_id(previous.exec_id), 1) >= revision ->
        state

      true ->
        execution = execution(exec, contract, previous && previous.exec_id)
        broadcast(state, id, {:order_execution, execution})
        {early, early_commissions} = Map.pop(state.early_commissions, exec.exec_id)

        state =
          store(
            %{
              state
              | exec_index: Map.put(state.exec_index, key, id),
                early_commissions: early_commissions
            },
            %{entry | executions: Map.put(entry.executions, key, execution)}
          )

        if early, do: apply_commission(state, early), else: state
    end
  end

  defp apply_commission(state, report) do
    {key, _revision} = split_exec_id(report.exec_id)
    id = state.exec_index[key]
    entry = id && fetch_entry(state, id)
    execution = entry && entry.executions[key]

    cond do
      # While recovering, commissions arrive ahead of the requested executions
      is_nil(entry) and state.recovery != nil ->
        %{state | early_commissions: Map.put(state.early_commissions, report.exec_id, report)}

      is_nil(entry) ->
        broadcast(state, nil, {:order_commission, report})
        state

      # Repeated for executions that are requested again
      execution.exec_id == report.exec_id and execution.commission == report ->
        state

      execution.exec_id == report.exec_id ->
        broadcast(state, id, {:order_commission, report})
        store(state, %{entry | executions: Map.put(entry.executions, key, %{execution | commission: report})})

      # Belongs to a fill that was corrected since
      true ->
        broadcast(state, id, {:order_commission, report})
        state
    end
  end

  defp execution(exec, contract, corrects) do
    %{
      exec_id: exec.exec_id,
      corrects: corrects,
      perm_id: exec.perm_id,
      session_order_id: exec.order_id,
      client_id: exec.client_id,
      order_ref: exec.order_ref,
      account: exec.acct_number,
      contract: contract,
      side: exec.side,
      quantity: Utils.to_decimal(exec.shares),
      price: Utils.to_decimal(exec.price),
      cumulative_quantity: Utils.to_decimal(exec.cum_qty),
      avg_price: Utils.to_decimal(exec.avg_price),
      exchange: exec.exchange,
      time: exec.time,
      commission: nil
    }
  end

  defp commission(report) do
    %{
      exec_id: report.exec_id,
      commission: set_decimal(report.commission_and_fees),
      currency: report.currency,
      realized_pnl: set_decimal(report.realized_pnl)
    }
  end

  defp set_decimal(@unset_double), do: nil
  defp set_decimal(value), do: Utils.to_decimal(value)

  # A correction repeats the execution ID with a higher number after the final period
  defp split_exec_id(exec_id) do
    with [_ | _] = parts <- String.split(exec_id || "", "."),
         {prefix, [last]} when prefix != [] <- Enum.split(parts, -1),
         {revision, ""} <- Integer.parse(last) do
      {Enum.join(prefix, "."), revision}
    else
      _ -> {exec_id, 0}
    end
  end

  # ---------------------------------------------------------------------------
  # Recovery
  # ---------------------------------------------------------------------------

  defp start_recovery(%{recovery: nil} = state, opts) do
    client = state.client
    timeout = Keyword.get(opts, :timeout, @default_recovery_timeout)
    scope = Keyword.get(opts, :scope, :all)
    filter = Keyword.get(opts, :execution_filter)

    # Open orders and their statuses reach this process as they arrive, so the task only has to say which
    # ones were reported. Executions come before completed orders because they tie a session order ID to a perm_id.
    task =
      Task.async(fn ->
        with {:ok, open} <- fetch(:open_orders, fn -> request_open_orders(client, scope, timeout) end),
             {:ok, executions} <- fetch(:executions, fn -> Executions.request(client, filter, timeout: timeout) end),
             {:ok, completed} <- fetch(:completed_orders, fn -> Orders.completed_orders(client, timeout: timeout) end) do
          {:ok, %{open: open, executions: executions, completed: completed}}
        end
      end)

    %{state | recovery: %{task: task, waiters: [], scope: scope, known: Map.keys(state.orders)}}
  end

  defp start_recovery(state, _opts), do: state

  defp request_open_orders(client, :client, timeout), do: Orders.open_orders(client, timeout: timeout)
  defp request_open_orders(client, _all, timeout), do: Orders.all_open_orders(client, timeout: timeout)

  defp fetch(step, request) do
    case request.() do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, {step, reason}}
    end
  catch
    :exit, {:timeout, _call} -> {:error, {step, :timeout}}
    _kind, reason -> {:error, {step, reason}}
  end

  defp add_recovery_waiter(state, from), do: update_in(state.recovery.waiters, &[from | &1])

  defp finish_recovery(state, {:ok, result}) do
    state = Enum.reduce(result.executions, state, &apply_execution(&2, &1))
    {completed, state} = Enum.map_reduce(result.completed, state, &apply_completed_order(&2, &1))

    open =
      for %{order: %Proto.Order{} = order} = msg <- result.open,
          id = locate(state, nil, order.perm_id, order.client_id, msg.order_id),
          do: id

    completed = completed |> Enum.reject(&is_nil/1) |> Enum.uniq()
    open = open |> Enum.uniq() |> Enum.filter(&Map.has_key?(state.orders, &1))
    summary = %{open: open, completed: completed, unresolved: unresolved(state, open)}

    end_recovery(state, {:ok, summary}, {:orders_recovered, summary})
  end

  defp finish_recovery(state, {:error, reason}) do
    end_recovery(state, {:error, reason}, {:orders_recovery_failed, reason})
  end

  defp end_recovery(state, reply, event) do
    for {_exec_id, report} <- state.early_commissions, do: broadcast(state, nil, {:order_commission, report})
    Phoenix.PubSub.broadcast(state.pubsub, "ib_ex:orders", event)
    Enum.each(state.recovery.waiters, &GenServer.reply(&1, reply))
    %{state | recovery: nil, early_commissions: %{}}
  end

  defp unresolved(state, open) do
    for {id, entry} <- state.orders,
        id not in open,
        # Orders sent while recovering may be missing from the answers
        entry.origin == :adopted or id in state.recovery.known,
        not Map.has_key?(state.pending_placements, id),
        state.recovery.scope == :all or own_client?(state, entry.client_id),
        do: id
  end

  defp apply_completed_order(state, %Proto.CompletedOrder{order: nil}), do: {nil, state}

  defp apply_completed_order(state, %Proto.CompletedOrder{order: order} = msg) do
    status = completed_status(msg.order_state)
    filled = Utils.to_decimal(order.filled_quantity)
    details = %{status: status, filled: filled, remaining: remaining(order.total_quantity, filled)}

    case locate(state, nil, order.perm_id, nil, nil) || locate_by_order_ref(state, order.order_ref) do
      nil ->
        adopt(
          state,
          order.perm_id,
          order.order_ref,
          Map.merge(details, %{
            client_id: order.client_id,
            account: order.account,
            contract: msg.contract,
            order: order,
            active: false
          })
        )

      id ->
        entry = fetch_entry(state, id)
        {id, if(entry.active, do: complete(state, entry, order, details), else: state)}
    end
  end

  defp complete(state, entry, order, details) do
    entry = %{
      entry
      | active: false,
        acknowledged: true,
        perm_id: positive_or_nil(order.perm_id) || entry.perm_id,
        order: entry.order || order,
        status: details.status || entry.status,
        filled: details.filled || entry.filled,
        remaining: details.remaining || entry.remaining
    }

    event =
      entry
      |> Map.take([:status, :filled, :remaining, :avg_price, :perm_id, :session_order_id])
      |> Map.put(:why_held, nil)

    broadcast(state, entry.id, {:order_status, event})
    state |> store(entry) |> resolve_pending(entry.id, :ok)
  end

  defp completed_status(nil), do: nil

  defp completed_status(order_state) do
    case map_status(order_state.status) do
      status when status in @terminal_statuses -> status
      _ -> presence(order_state.completed_status)
    end
  end

  defp remaining(total, filled) do
    total = Utils.to_decimal(total)
    if total && filled && Decimal.compare(total, filled) != :lt, do: Decimal.sub(total, filled)
  end

  # ---------------------------------------------------------------------------
  # Tracked orders
  # ---------------------------------------------------------------------------

  defp new_entry(id, origin, attrs) do
    Map.merge(
      %{
        id: id,
        active: true,
        origin: origin,
        session_order_id: nil,
        client_id: nil,
        perm_id: nil,
        order_ref: nil,
        account: nil,
        contract: nil,
        order: nil,
        status: nil,
        filled: nil,
        remaining: nil,
        avg_price: nil,
        last_error: nil,
        executions: %{},
        acknowledged: false,
        before_modify: nil,
        finished_at: nil
      },
      attrs
    )
  end

  defp to_public(entry) do
    entry
    |> Map.drop([:acknowledged, :before_modify, :finished_at])
    |> Map.update!(:executions, fn executions -> executions |> Map.values() |> Enum.sort_by(& &1.time) end)
  end

  # Without a perm_id there is nothing to recognise the order by later on
  defp adopt(state, perm_id, order_ref, attrs) do
    if positive?(perm_id) do
      order_ref = presence(order_ref)
      id = if order_ref && is_nil(fetch_entry(state, order_ref)), do: order_ref, else: "perm:#{perm_id}"
      entry = new_entry(id, :adopted, Map.merge(attrs, %{perm_id: perm_id, order_ref: order_ref, acknowledged: true}))
      broadcast(state, id, {:order_adopted, to_public(entry)})
      {id, store(state, entry)}
    else
      {nil, state}
    end
  end

  # Finds the tracked order a message belongs to
  defp locate(state, ref, perm_id, client_id, session_order_id) do
    state.refs[ref] || locate_by_perm_id(state, perm_id) ||
      locate_by_session_id(state, client_id, session_order_id)
      |> confirm_perm_id(state, perm_id)
  end

  defp locate_by_perm_id(state, perm_id) do
    if positive?(perm_id), do: find_id(state, &(&1.perm_id == perm_id))
  end

  defp locate_by_session_id(_state, _client_id, session_order_id) when session_order_id in [nil, 0], do: nil

  defp locate_by_session_id(state, client_id, session_order_id) do
    find_id(state, fn entry ->
      entry.session_order_id == session_order_id and
        (client_id || state.client_id) == (entry.client_id || state.client_id)
    end)
  end

  # Session order IDs can start over in TWS, perm_ids cannot
  defp confirm_perm_id(nil, _state, _perm_id), do: nil

  defp confirm_perm_id(id, state, perm_id) do
    known = fetch_entry(state, id).perm_id
    if is_nil(known) or not positive?(perm_id) or known == perm_id, do: id
  end

  # Completed orders carry no session order ID. Only an order TWS never acknowledged can be matched this way.
  defp locate_by_order_ref(state, order_ref) do
    with ref when is_binary(ref) <- presence(order_ref),
         [entry] <- for({_id, %{perm_id: nil, order_ref: ^ref} = entry} <- state.orders, do: entry) do
      entry.id
    else
      _ -> nil
    end
  end

  # Active orders first
  defp find_id(state, matcher) do
    Enum.find_value([state.orders, state.finished], fn entries ->
      Enum.find_value(entries, fn {id, entry} -> if matcher.(entry), do: id end)
    end)
  end

  defp fetch_entry(state, id), do: state.orders[id] || state.finished[id]

  defp update_entry(state, %{id: id} = entry) do
    if Map.has_key?(state.orders, id),
      do: put_in(state.orders[id], entry),
      else: put_in(state.finished[id], entry)
  end

  defp store(state, %{active: true, id: id} = entry) do
    entry = %{entry | finished_at: nil}
    %{state | orders: Map.put(state.orders, id, entry), finished: Map.delete(state.finished, id)}
  end

  defp store(state, %{id: id} = entry) do
    entry = %{entry | finished_at: entry.finished_at || System.unique_integer([:monotonic])}

    trim_finished(%{
      state
      | orders: Map.delete(state.orders, id),
        finished: Map.put(state.finished, id, entry),
        refs: drop_refs(state.refs, id),
        seen_open_orders: MapSet.delete(state.seen_open_orders, id)
    })
  end

  defp trim_finished(state) do
    if map_size(state.finished) > state.finished_limit do
      {id, _entry} = Enum.min_by(state.finished, fn {_id, entry} -> entry.finished_at end)
      forget(state, id)
    else
      state
    end
  end

  defp forget(state, id) do
    case Map.pop(state.finished, id) do
      {nil, _finished} ->
        state

      {entry, finished} ->
        %{state | finished: finished, exec_index: Map.drop(state.exec_index, Map.keys(entry.executions))}
    end
  end

  defp put_ref(state, ref, id), do: %{state | refs: state.refs |> drop_refs(id) |> Map.put(ref, id)}
  defp drop_refs(refs, id), do: Map.reject(refs, fn {_ref, ref_id} -> ref_id == id end)

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp map_status(status), do: Map.get(@status_mapping, status, status)

  defp own_client?(state, client_id), do: client_id in [nil, state.client_id]

  defp positive?(value), do: is_integer(value) and value > 0
  defp positive_or_nil(value), do: if(positive?(value), do: value)

  defp presence(""), do: nil
  defp presence(value), do: value

  defp broadcast(state, id, event) do
    if id, do: Phoenix.PubSub.broadcast(state.pubsub, "ib_ex:orders:#{id}", event)
    Phoenix.PubSub.broadcast(state.pubsub, "ib_ex:orders", {:order_event, id, event})
  end
end
