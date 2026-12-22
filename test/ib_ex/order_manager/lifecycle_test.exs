defmodule IbEx.OrderManager.LifecycleTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias IbEx.Client
  alias IbEx.Client.Executions
  alias IbEx.Client.Messages.Requests
  alias IbEx.Client.Messages.Responses
  alias IbEx.Client.Orders
  alias IbEx.Client.Proto.Protobuf, as: Proto
  alias IbEx.Client.Types
  alias IbEx.OrderManager

  @moduletag capture_log: true

  # ---------------------------------------------------------------------------
  # Fakes
  # ---------------------------------------------------------------------------

  defmodule FakeConnection do
    @moduledoc false
    # Reports every request, decoded, to the test process, which is passed as `:host`
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts[:host])

    @impl true
    def init(test_pid), do: {:ok, %{test_pid: test_pid, error: nil}}

    @impl true
    def handle_call({:send_message, _data}, _from, %{error: error} = state) when error != nil do
      {:reply, {:error, error}, state}
    end

    def handle_call({:send_message, <<wire_id::32, payload::binary>>}, _from, state) do
      module = Enum.find(Requests.request_modules(), &(Requests.message_id_for(&1) == {:ok, wire_id - 200}))
      if module, do: send(state.test_pid, {:sent, Protobuf.decode(payload, module)})
      {:reply, :ok, state}
    end

    @impl true
    def handle_cast(:set_packet_mode_on, state), do: {:noreply, state}
  end

  defmodule FakeResolver do
    @moduledoc false
    use GenServer

    def start_link(_opts), do: GenServer.start_link(__MODULE__, [])

    @impl true
    def init(_opts), do: {:ok, []}

    @impl true
    def handle_call({:resolve, {:stock, "AAPL"}, _opts}, _from, state) do
      contract = %Types.Contract{symbol: "AAPL", security_type: "STK", currency: "USD", exchange: "SMART"}
      {:reply, {:ok, [%Types.ContractDetails{contract: contract}]}, state}
    end

    def handle_call({:resolve, {:stock, "EXIT"}, _opts}, _from, _state), do: exit(:normal)
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  @wire_ids %{
    Proto.OrderStatus => 203,
    Proto.ErrorMessage => 204,
    Proto.OpenOrder => 205,
    Proto.NextValidId => 209,
    Proto.ExecutionDetails => 211,
    Proto.OpenOrdersEnd => 253,
    Proto.ExecutionDetailsEnd => 255,
    Proto.CommissionAndFeesReport => 259,
    Proto.CompletedOrder => 301,
    Proto.CompletedOrdersEnd => 302
  }

  defp tws(client, %module{} = msg) do
    Client.process_message(client, <<Map.fetch!(@wire_ids, module)::32, Protobuf.encode(msg)::binary>>)
  end

  defp connect(client, next_valid_id) do
    Client.connection_opened(client)
    Client.process_message(client, "213\x0020240605 17:25:52 Central European Standard Time\x00")
    assert_receive {:sent, %Proto.StartApiRequest{}}
    tws(client, %Proto.NextValidId{order_id: next_valid_id})
    assert Client.ready?(client)
  end

  defp start_client(next_valid_id, opts \\ []) do
    {:ok, client} = Client.start_link([connection_handler: FakeConnection, host: self()] ++ opts)
    connect(client, next_valid_id)
    client
  end

  defp start_manager(client, opts \\ []) do
    pubsub = :"lifecycle_pubsub_#{System.unique_integer([:positive])}"
    {:ok, _} = Phoenix.PubSub.Supervisor.start_link(name: pubsub)
    {:ok, resolver} = FakeResolver.start_link([])
    :ok = Phoenix.PubSub.subscribe(pubsub, "ib_ex:orders")
    {:ok, manager} = OrderManager.start_link([client: client, resolver: resolver, pubsub: pubsub] ++ opts)
    manager
  end

  defp place_async(manager, id, opts \\ []) do
    task = Task.async(fn -> OrderManager.place(manager, id, {:stock, "AAPL"}, :buy, 100, opts) end)
    assert_receive {:sent, %Proto.PlaceOrderRequest{} = request}
    {task, request}
  end

  defp place(manager, client, id, perm_id, opts \\ []) do
    {task, request} = place_async(manager, id, opts)
    tws(client, status(request.order_id, perm_id, "Submitted"))
    assert :ok = Task.await(task)
    assert_receive {:order_event, ^id, {:order_status, %{status: :submitted}}}
    request
  end

  defp status(order_id, perm_id, status, opts \\ []) do
    struct!(
      %Proto.OrderStatus{
        order_id: order_id,
        perm_id: perm_id,
        client_id: 0,
        status: status,
        filled: "0",
        remaining: "100",
        avg_fill_price: 0.0
      },
      opts
    )
  end

  defp error(id, code, message \\ "message"), do: %Proto.ErrorMessage{id: id, error_code: code, error_msg: message}

  defp open_order(order_id, perm_id, order_fields \\ [], status \\ "Submitted") do
    order =
      struct!(
        %Proto.Order{
          order_id: order_id,
          perm_id: perm_id,
          client_id: 0,
          action: "BUY",
          order_type: "LMT",
          lmt_price: 150.0,
          total_quantity: "100",
          account: "DU0000000"
        },
        order_fields
      )

    %Proto.OpenOrder{
      order_id: order_id,
      contract: %Proto.Contract{symbol: "AAPL", sec_type: "STK"},
      order: order,
      order_state: %Proto.OrderState{status: status}
    }
  end

  defp completed_order(perm_id, status, order_fields) do
    %Proto.CompletedOrder{
      contract: %Proto.Contract{symbol: "AAPL", sec_type: "STK"},
      order:
        struct!(
          %Proto.Order{perm_id: perm_id, total_quantity: "100", filled_quantity: "100", action: "BUY"},
          order_fields
        ),
      order_state: %Proto.OrderState{status: status}
    }
  end

  defp execution(exec_id, order_id, perm_id, opts \\ []) do
    {req_id, opts} = Keyword.pop(opts, :req_id, -1)

    exec =
      struct!(
        %Proto.Execution{
          exec_id: exec_id,
          order_id: order_id,
          perm_id: perm_id,
          client_id: 0,
          acct_number: "DU0000000",
          side: "BOT",
          shares: "100",
          price: 150.5,
          cum_qty: "100",
          avg_price: 150.5,
          time: "20240605 17:25:52"
        },
        opts
      )

    %Proto.ExecutionDetails{req_id: req_id, contract: %Proto.Contract{symbol: "AAPL"}, execution: exec}
  end

  defp commission_report(exec_id, amount) do
    %Proto.CommissionAndFeesReport{
      exec_id: exec_id,
      commission_and_fees: amount,
      currency: "USD",
      realized_pnl: 1.7976931348623157e308
    }
  end

  # Answers the three requests of a recovery
  defp answer_recovery(client, open, executions, completed, commissions \\ []) do
    assert_receive {:sent, %Proto.AllOpenOrdersRequest{}}
    Enum.each(open, &tws(client, &1))
    tws(client, %Proto.OpenOrdersEnd{})

    assert_receive {:sent, %Proto.ExecutionRequest{req_id: req_id}}
    Enum.each(executions, &tws(client, %{&1 | req_id: req_id}))
    Enum.each(commissions, &tws(client, &1))
    tws(client, %Proto.ExecutionDetailsEnd{req_id: req_id})

    assert_receive {:sent, %Proto.CompletedOrdersRequest{}}
    Enum.each(completed, &tws(client, &1))
    tws(client, %Proto.CompletedOrdersEnd{})
  end

  defp contract, do: %Proto.Contract{symbol: "AAPL", sec_type: "STK", currency: "USD"}
  defp order, do: %Proto.Order{action: "BUY", total_quantity: "1", order_type: "MKT"}

  test "fake wire IDs match the decoder" do
    for {module, wire_id} <- @wire_ids, module != Proto.ErrorMessage do
      assert {:ok, %^module{}} = Responses.parse(<<wire_id::32>>, :connected, false)
    end
  end

  # ---------------------------------------------------------------------------
  # IDs
  # ---------------------------------------------------------------------------

  describe "request and order IDs" do
    test "an order error does not reach a request, whatever the order ID sequence" do
      client = start_client(1)
      {:ok, ref} = Orders.place(client, contract(), order())
      assert_receive {:sent, %Proto.PlaceOrderRequest{order_id: 1}}

      task = Task.async(fn -> Executions.request(client) end)
      assert_receive {:sent, %Proto.ExecutionRequest{req_id: req_id}}
      assert req_id > 1

      tws(client, error(1, 201, "Order rejected"))
      assert_receive {:ib_ex, ^ref, {:error, %Types.Error{id: 1, code: 201}}}
      refute Task.yield(task, 20)

      tws(client, %Proto.ExecutionDetailsEnd{req_id: req_id})
      assert {:ok, []} = Task.await(task)
    end

    test "a request error does not reach an order" do
      client = start_client(1)
      {:ok, ref} = Orders.place(client, contract(), order())

      task = Task.async(fn -> Executions.request(client) end)
      assert_receive {:sent, %Proto.ExecutionRequest{req_id: req_id}}
      tws(client, error(req_id, 321))

      assert {:error, %Types.Error{code: 321}} = Task.await(task)
      refute_received {:ib_ex, ^ref, _}
    end

    test "consecutive orders get different IDs before TWS sends a new NextValidId" do
      client = start_client(10)
      {:ok, _} = Orders.place(client, contract(), order())
      {:ok, _} = Orders.place(client, contract(), order())

      assert_receive {:sent, %Proto.PlaceOrderRequest{order_id: 10}}
      assert_receive {:sent, %Proto.PlaceOrderRequest{order_id: 11}}

      # Answer to the first IdsRequest, already outdated
      tws(client, %Proto.NextValidId{order_id: 11})
      assert Client.next_valid_id(client) == 12
      tws(client, %Proto.NextValidId{order_id: 40})
      assert {:ok, 40} = Client.reserve_order_id(client)
    end

    test "IDs keep increasing in separate ranges across a reconnect" do
      client = start_client(10)
      assert {:ok, 10} = Client.reserve_order_id(client)
      Task.async(fn -> Executions.request(client) end)
      assert_receive {:sent, %Proto.ExecutionRequest{req_id: before}}

      Client.connection_closed(client)
      assert {:error, :not_connected} = Client.reserve_order_id(client)
      connect(client, 5)

      assert {:ok, 11} = Client.reserve_order_id(client)
      Task.async(fn -> Executions.request(client) end)
      assert_receive {:sent, %Proto.ExecutionRequest{req_id: later}}
      assert later == before + 1
      assert before >= 2_000_000_000
    end

    test "an order ID that would fall in the request range is refused" do
      client = start_client(2_000_000_000)
      assert {:error, :order_id_out_of_range} = Orders.place(client, contract(), order())
      refute_received {:sent, %Proto.PlaceOrderRequest{}}
    end
  end

  describe "Orders.place/4 options" do
    test ":order_id modifies the order under the same subscription" do
      client = start_client(10)
      {:ok, ref} = Orders.place(client, contract(), order())
      assert {:ok, ^ref} = Orders.place(client, contract(), %{order() | total_quantity: "2"}, order_id: 10)

      assert_receive {:sent, %Proto.PlaceOrderRequest{order_id: 10, order: %{total_quantity: "1"}}}
      assert_receive {:sent, %Proto.PlaceOrderRequest{order_id: 10, order: %{total_quantity: "2"}}}

      other = Task.async(fn -> Orders.place(client, contract(), order(), order_id: 10) end)
      assert {:error, :order_id_in_use} = Task.await(other)
    end

    test ":cancel_on_exit decides whether the order is cancelled when its subscriber dies" do
      client = start_client(10)

      for opts <- [[], [cancel_on_exit: false]] do
        {:ok, _ref} = Task.await(Task.async(fn -> Orders.place(client, contract(), order(), opts) end))
      end

      assert_receive {:sent, %Proto.CancelOrderRequest{order_id: 10}}
      refute_receive {:sent, %Proto.CancelOrderRequest{order_id: 11}}, 30
    end
  end

  describe "Client.subscribe_orders/1" do
    test "delivers each message once, and also after a terminal status" do
      client = start_client(10)
      {:ok, feed} = Client.subscribe_orders(client)
      {:ok, ref} = Orders.place(client, contract(), order())

      tws(client, status(10, 7, "Filled"))
      assert_receive {:ib_ex, ^ref, %Proto.OrderStatus{status: "Filled"}}
      refute_received {:ib_ex, ^feed, %Proto.OrderStatus{}}

      tws(client, status(10, 7, "Filled"))
      tws(client, error(10, 399))
      assert_receive {:ib_ex, ^feed, %Proto.OrderStatus{status: "Filled"}}
      assert_receive {:ib_ex, ^feed, {:error, %Types.Error{code: 399}}}
    end

    test "another API client's order does not match ours with the same ID" do
      client = start_client(10)
      {:ok, feed} = Client.subscribe_orders(client)
      {:ok, ref} = Orders.place(client, contract(), order())

      tws(client, status(10, 7, "Filled", client_id: 5))
      assert_receive {:ib_ex, ^feed, %Proto.OrderStatus{client_id: 5}}
      refute_received {:ib_ex, ^ref, _}
    end

    test "reports connection changes" do
      client = start_client(10)
      {:ok, feed} = Client.subscribe_orders(client)
      Client.connection_closed(client)
      assert_receive {:ib_ex, ^feed, {:connection, :down}}
      connect(client, 10)
      assert_receive {:ib_ex, ^feed, {:connection, :up}}
    end

    test "an open orders request includes orders that have their own subscription" do
      client = start_client(10)
      {:ok, ref} = Orders.place(client, contract(), order())
      task = Task.async(fn -> Orders.open_orders(client) end)
      assert_receive {:sent, %Proto.OpenOrdersRequest{}}

      tws(client, open_order(10, 7))
      tws(client, %Proto.OpenOrdersEnd{})
      assert {:ok, [%Proto.OpenOrder{order_id: 10}]} = Task.await(task)
      assert_receive {:ib_ex, ^ref, %Proto.OpenOrder{order_id: 10}}
    end
  end

  # ---------------------------------------------------------------------------
  # Placing
  # ---------------------------------------------------------------------------

  describe "statuses" do
    test "every documented status is mapped and unknown ones are passed on" do
      client = start_client(10)
      manager = start_manager(client)
      place(manager, client, "a", 7)

      for {name, expected} <- [
            {"ApiPending", :api_pending},
            {"PendingSubmit", :pending_submit},
            {"PendingCancel", :pending_cancel},
            {"PreSubmitted", :pre_submitted},
            {"SomethingNew", "SomethingNew"},
            {"Submitted", :submitted}
          ] do
        tws(client, status(10, 7, name))
        assert_receive {:order_event, "a", {:order_status, %{status: ^expected, perm_id: 7, session_order_id: 10}}}
        assert {:ok, %{status: ^expected, active: true}} = OrderManager.get(manager, "a")
      end
    end

    test "an inactive order can become active again, a filled one cannot" do
      client = start_client(10)
      manager = start_manager(client)
      place(manager, client, "a", 7)

      for {name, active} <- [{"Inactive", false}, {"Submitted", true}, {"Filled", false}] do
        tws(client, status(10, 7, name))
        assert_receive {:order_event, "a", {:order_status, _}}
        assert {:ok, %{active: ^active}} = OrderManager.get(manager, "a")
      end

      for name <- ["Submitted", "Inactive", "Submitted", "Cancelled", "ApiCancelled"] do
        tws(client, status(10, 7, name))
        assert {:ok, %{status: :filled, active: false}} = synced_get(client, manager, "a")
      end

      refute_received {:order_event, "a", {:order_status, _}}
    end

    test "an outdated filled quantity is neither kept nor published" do
      client = start_client(10)
      manager = start_manager(client)
      place(manager, client, "a", 7)

      tws(client, status(10, 7, "Submitted", filled: "60", remaining: "40", avg_fill_price: 2.0))
      tws(client, status(10, 7, "PendingCancel", filled: "20", remaining: "80", avg_fill_price: 1.0))

      assert {:ok, order} = synced_get(client, manager, "a")
      assert order.status == :pending_cancel
      assert Enum.map([order.filled, order.remaining], &Decimal.to_integer/1) == [60, 40]

      assert_receive {:order_event, "a", {:order_status, %{status: :pending_cancel} = event}}
      assert Map.take(event, [:filled, :remaining, :avg_price]) == Map.take(order, [:filled, :remaining, :avg_price])
    end
  end

  # ---------------------------------------------------------------------------
  # Random sequences
  # ---------------------------------------------------------------------------

  describe "any sequence of messages" do
    property "answers the placement, keeps a fill final and never lowers the filled quantity" do
      check all(messages <- list_of(message(), max_length: 25), max_runs: 150) do
        client = start_client(10)
        manager = start_manager(client)
        {task, %{order_id: order_id}} = place_async(manager, "a", timeout: 40)

        Enum.reduce(messages, nil, fn message, previous ->
          deliver(client, order_id, message)
          assert {:ok, order} = synced_get(client, manager, "a")
          check_step(previous, order)
          order
        end)

        assert answered?(Task.await(task))
        assert {:ok, order} = synced_get(client, manager, "a")

        events = published_statuses()
        after_fill = Enum.drop_while(events, &(&1.status != :filled))
        assert Enum.all?(after_fill, &(&1.status == :filled))
        if after_fill != [], do: assert(%{status: :filled, active: false} = order)
        assert events == Enum.sort_by(events, & &1.filled, Decimal)

        stop(manager, client)
      end
    end

    property "order IDs only go up and never meet request IDs" do
      operation =
        one_of([
          constant(:reserve),
          constant(:place),
          constant(:request),
          tuple({constant(:place_with), integer(1..500)}),
          tuple({constant(:next_valid_id), integer(1..500)}),
          tuple({constant(:reconnect), integer(1..500)})
        ])

      check all(first <- integer(1..500), operations <- list_of(operation, max_length: 30), max_runs: 150) do
        client = start_client(first)

        Enum.reduce(operations, {0, 1_999_999_999}, fn operation, {last_order, last_request} = last ->
          case operation do
            :reserve ->
              {:ok, id} = Client.reserve_order_id(client)
              assert id > last_order and id < 2_000_000_000
              {id, last_request}

            :place ->
              {:ok, _} = Orders.place(client, contract(), order())
              assert_receive {:sent, %Proto.PlaceOrderRequest{order_id: id}}
              assert id > last_order and id < 2_000_000_000
              {id, last_request}

            {:place_with, id} ->
              {:ok, _} = Orders.place(client, contract(), order(), order_id: id)
              assert_receive {:sent, %Proto.PlaceOrderRequest{order_id: ^id}}
              {max(id, last_order), last_request}

            :request ->
              task = Task.async(fn -> Executions.request(client) end)
              assert_receive {:sent, %Proto.ExecutionRequest{req_id: id}}
              assert id > last_request
              tws(client, %Proto.ExecutionDetailsEnd{req_id: id})
              assert {:ok, []} = Task.await(task)
              {last_order, id}

            {:next_valid_id, id} ->
              tws(client, %Proto.NextValidId{order_id: id})
              last

            {:reconnect, id} ->
              Client.connection_closed(client)
              connect(client, id)
              last
          end
        end)

        GenServer.stop(client)
      end
    end
  end

  defp message do
    names = ~w(ApiPending PendingSubmit PendingCancel PreSubmitted Submitted Filled Cancelled Inactive ApiCancelled New)
    perm_id = member_of([0, 7])

    frequency([
      {6, tuple({constant(:status), member_of(names), integer(0..100), perm_id})},
      {2, tuple({constant(:open_order), member_of(names), constant(7)})},
      {2, tuple({constant(:execution), integer(1..3), integer(1..2)})},
      {1, tuple({constant(:commission), integer(1..3)})},
      {2, tuple({constant(:error), member_of([201, 202, 399, 104, 2109])})},
      {1, constant(:reconnect)}
    ])
  end

  defp deliver(client, id, {:status, name, filled, perm_id}) do
    tws(client, status(id, perm_id, name, filled: "#{filled}", remaining: "#{100 - filled}"))
  end

  defp deliver(client, id, {:open_order, name, perm_id}), do: tws(client, open_order(id, perm_id, [], name))
  defp deliver(client, id, {:execution, n, version}), do: tws(client, execution("e#{n}.0#{version}", id, 7))
  defp deliver(client, _id, {:commission, n}), do: tws(client, commission_report("e#{n}.01", 1.0))
  defp deliver(client, id, {:error, code}), do: tws(client, error(id, code))

  defp deliver(client, _id, :reconnect) do
    Client.connection_closed(client)
    connect(client, 10)
  end

  defp check_step(%{status: :filled}, order), do: assert(%{status: :filled, active: false} = order)

  defp check_step(%{status: status}, order) when status in [:cancelled, :api_cancelled] do
    assert order.status in [:filled, :cancelled, :api_cancelled]
    refute order.active
  end

  defp check_step(_previous, _order), do: :ok

  defp answered?(reply), do: reply == :ok or match?({tag, _} when tag in [:error, :unknown], reply)

  defp published_statuses do
    receive do
      {:order_event, "a", {:order_status, event}} -> [event | published_statuses()]
      {:order_event, _, _} -> published_statuses()
      {:sent, _} -> published_statuses()
    after
      0 -> []
    end
  end

  # Everything sent through the client before this call has been applied when it returns
  defp synced_get(client, manager, id) do
    Client.ready?(client)
    OrderManager.get(manager, id)
  end

  defp stop(manager, client) do
    GenServer.stop(manager)
    GenServer.stop(client)
  end

  describe "place/6 options" do
    test "sends order_ref, account and any other order field" do
      client = start_client(10)
      manager = start_manager(client)

      request =
        place(manager, client, "a", 7,
          order_ref: "ref-1",
          account: "DU0000000",
          order_fields: [order_type: "TRAIL", trailing_percent: 2.0, total_quantity: "0.5"]
        )

      assert %Proto.Order{order_ref: "ref-1", account: "DU0000000", order_type: "TRAIL", tif: "DAY"} = request.order
      assert %Proto.Order{trailing_percent: 2.0, total_quantity: "0.5"} = request.order
      assert {:ok, %{order_ref: "ref-1", account: "DU0000000", origin: :placed}} = OrderManager.get(manager, "a")
    end

    test "refuses unusable options without sending or crashing anything" do
      client = start_client(10)
      manager = start_manager(client)
      place = &OrderManager.place(manager, "a", {:stock, "AAPL"}, :buy, 1, &1)

      assert {:error, {:unsupported_order_fields, [:nope]}} = place.(order_fields: [nope: 1])
      assert {:error, {:unsupported_order_fields, [:perm_id]}} = place.(order_fields: %{perm_id: 1})
      assert {:error, {:invalid_order, _}} = place.(order_fields: [account: 123])
      assert {:error, {:invalid_order, _}} = place.(limit: "abc")
      refute_received {:sent, %Proto.PlaceOrderRequest{}}
      assert OrderManager.list(manager) == []
      assert Client.ready?(client)
    end

    test "a contract resolution that exits means the order was not placed" do
      manager = start_manager(start_client(10))
      Process.flag(:trap_exit, true)

      assert {:error, {:contract_resolution_failed, _}} =
               OrderManager.place(manager, "a", {:stock, "EXIT"}, :buy, 1)
    end

    test "an ID in use by an active order is refused, a finished one can be reused" do
      client = start_client(10)
      manager = start_manager(client)
      place(manager, client, "a", 7)
      assert {:error, :order_id_in_use} = OrderManager.place(manager, "a", {:stock, "AAPL"}, :buy, 1)

      tws(client, status(10, 7, "Cancelled"))
      assert_receive {:order_event, "a", {:order_status, %{status: :cancelled}}}
      assert %{order_id: 11} = place(manager, client, "a", 8)
      assert {:ok, %{perm_id: 8, active: true}} = OrderManager.get(manager, "a")
    end
  end

  describe "place/6 outcome" do
    test "a rejection is returned at once" do
      client = start_client(10)
      manager = start_manager(client)
      {task, _} = place_async(manager, "a")

      tws(client, error(10, 201, "Order rejected"))
      assert {:error, %Types.Error{code: 201, message: "Order rejected"}} = Task.await(task, 2_000)
      assert_receive {:order_event, "a", {:order_error, %{code: 201, rejected: true}}}
      assert {:ok, %{status: :rejected, active: false}} = OrderManager.get(manager, "a")

      # The status that follows does not hide the rejection
      tws(client, status(10, 7, "Inactive"))
      assert {:ok, %{status: :rejected, active: false}} = synced_get(client, manager, "a")
      refute_received {:order_event, "a", {:order_status, _}}
    end

    test "warnings do not end the placement" do
      client = start_client(10)
      manager = start_manager(client)
      {task, _} = place_async(manager, "a")

      for code <- [399, 2109, 10_349] do
        tws(client, error(10, code))
        assert_receive {:order_event, "a", {:order_error, %{code: ^code, rejected: false}}}
      end

      refute Task.yield(task, 20)
      tws(client, status(10, 7, "PreSubmitted"))
      assert :ok = Task.await(task)
      assert {:ok, %{active: true, status: :pre_submitted}} = OrderManager.get(manager, "a")
    end

    test "an unlisted error followed by a cancelled status is a rejection" do
      client = start_client(10)
      manager = start_manager(client)
      {task, _} = place_async(manager, "a")
      tws(client, error(10, 99_999))
      tws(client, status(10, 0, "Cancelled"))
      assert {:error, %Types.Error{code: 99_999}} = Task.await(task, 2_000)
    end

    test "a timeout is reported as unknown and the order can still turn up" do
      client = start_client(10)
      manager = start_manager(client)
      {task, _} = place_async(manager, "a", timeout: 30)
      assert {:unknown, :timeout} = Task.await(task)
      assert {:ok, %{active: true, status: nil, perm_id: nil}} = OrderManager.get(manager, "a")

      tws(client, status(10, 7, "Submitted"))
      assert_receive {:order_event, "a", {:order_status, %{status: :submitted}}}
      assert {:ok, %{perm_id: 7}} = OrderManager.get(manager, "a")
      refute_received {:sent, %Proto.PlaceOrderRequest{}}
    end

    test "a lost connection is reported as unknown and nothing is sent again" do
      client = start_client(10)
      manager = start_manager(client)
      {task, _} = place_async(manager, "a")

      Client.connection_closed(client)
      assert {:unknown, :disconnected} = Task.await(task, 2_000)
      connect(client, 11)
      assert {:ok, %{active: true}} = OrderManager.get(manager, "a")
      refute_receive {:sent, %Proto.PlaceOrderRequest{}}, 30
    end

    test "a client process that stops is reported as unknown" do
      Process.flag(:trap_exit, true)
      client = start_client(10, auto_reconnect: false)
      manager = start_manager(client)
      {task, _} = place_async(manager, "a")

      Client.connection_closed(client)
      assert {:unknown, :disconnected} = Task.await(task, 2_000)
      assert {:error, :not_connected} = OrderManager.place(manager, "b", {:stock, "AAPL"}, :buy, 1)
      assert {:error, :not_connected} = OrderManager.cancel(manager, "a")
      assert {:error, :not_connected} = OrderManager.recover(manager)
    end

    test "a send without a connection is an error, a failed send is unknown" do
      client = start_client(10)
      manager = start_manager(client)
      connection = :sys.get_state(client).connection

      :sys.replace_state(connection, &%{&1 | error: :not_connected})
      assert {:error, :not_connected} = OrderManager.place(manager, "a", {:stock, "AAPL"}, :buy, 1)
      assert {:error, :not_found} = OrderManager.get(manager, "a")

      :sys.replace_state(connection, &%{&1 | error: :closed})
      assert {:unknown, {:send_failed, :closed}} = OrderManager.place(manager, "b", {:stock, "AAPL"}, :buy, 1)
      assert {:ok, %{active: true}} = OrderManager.get(manager, "b")
    end
  end

  # ---------------------------------------------------------------------------
  # Modifying, cancelling, listing
  # ---------------------------------------------------------------------------

  describe "modify/3" do
    test "sends the order again under its ID with only the given changes" do
      client = start_client(10)
      manager = start_manager(client)
      place(manager, client, "a", 7, limit: 150.0, tif: :gtc, order_ref: "ref-1")

      assert :ok = OrderManager.modify(manager, "a", limit: Decimal.new("151.5"), quantity: 50)
      assert_receive {:sent, %Proto.PlaceOrderRequest{order_id: 10, order: order}}
      assert %Proto.Order{lmt_price: 151.5, total_quantity: "50", tif: "GTC", order_ref: "ref-1"} = order
      assert %Proto.Order{order_type: "LMT", action: "BUY", transmit: true} = order

      tws(client, status(10, 7, "Submitted"))
      assert_receive {:order_event, "a", {:order_status, %{status: :submitted}}}
    end

    test "a refused change leaves the order active as it was" do
      client = start_client(10)
      manager = start_manager(client)
      place(manager, client, "a", 7, limit: 150.0)

      assert :ok = OrderManager.modify(manager, "a", limit: 1.001)
      tws(client, error(10, 110))
      assert_receive {:order_event, "a", {:order_error, %{code: 110, rejected: true}}}
      assert {:ok, %{active: true, status: :submitted, order: %{lmt_price: 150.0}}} = OrderManager.get(manager, "a")
    end

    test "returns an error for unknown orders, foreign orders and bad values" do
      client = start_client(10)
      manager = start_manager(client)
      tws(client, open_order(10, 7, client_id: 5))
      assert_receive {:order_event, "perm:7", {:order_adopted, _}}

      assert {:error, :not_found} = OrderManager.modify(manager, "a", limit: 1.0)
      assert {:error, :not_owned} = OrderManager.modify(manager, "perm:7", limit: 1.0)
      assert {:error, :not_owned} = OrderManager.cancel(manager, "perm:7")

      place(manager, client, "a", 8)
      assert {:error, {:invalid_order, _}} = OrderManager.modify(manager, "a", quantity: 0)
    end
  end

  describe "cancel/3" do
    test "sends the session order ID and keeps the order until TWS confirms" do
      client = start_client(10)
      manager = start_manager(client)
      place(manager, client, "a", 7)
      assert :ok = OrderManager.cancel(manager, "a")
      assert_receive {:sent, %Proto.CancelOrderRequest{order_id: 10}}
      assert [%{id: "a"}] = OrderManager.list(manager, :active)

      tws(client, error(10, 202, "Order Canceled"))
      tws(client, status(10, 7, "Cancelled"))
      assert_receive {:order_event, "a", {:order_status, %{status: :cancelled}}}
      assert [] = OrderManager.list(manager, :active)
      assert [%{id: "a", status: :cancelled}] = OrderManager.list(manager, :finished)
    end
  end

  test "remembers a limited number of finished orders" do
    client = start_client(10)
    manager = start_manager(client, finished_limit: 2)

    for {id, n} <- [{"a", 0}, {"b", 1}, {"c", 2}] do
      place(manager, client, id, 7 + n)
      tws(client, execution("e#{n}.01", 10 + n, 7 + n))
      tws(client, status(10 + n, 7 + n, "Filled"))
      assert_receive {:order_event, ^id, {:order_status, %{status: :filled}}}
    end

    assert ["b", "c"] = manager |> OrderManager.list() |> Enum.map(& &1.id) |> Enum.sort()
    assert map_size(:sys.get_state(manager).exec_index) == 2
  end

  # ---------------------------------------------------------------------------
  # Executions
  # ---------------------------------------------------------------------------

  describe "executions and commissions" do
    test "are tied to the order, even after it was filled" do
      client = start_client(10)
      manager = start_manager(client)
      place(manager, client, "a", 7)
      tws(client, status(10, 7, "Filled"))
      tws(client, execution("0001.02.01", 10, 7))
      tws(client, commission_report("0001.02.01", 1.25))

      assert_receive {:order_event, "a", {:order_execution, %{exec_id: "0001.02.01", corrects: nil} = execution}}
      assert Decimal.equal?(execution.quantity, 100)
      assert_receive {:order_event, "a", {:order_commission, %{currency: "USD", realized_pnl: nil} = commission}}
      assert Decimal.equal?(commission.commission, "1.25")
      assert {:ok, %{active: false, executions: [%{commission: ^commission}]}} = OrderManager.get(manager, "a")
    end

    test "a correction names and replaces the execution it corrects" do
      client = start_client(10)
      manager = start_manager(client)
      place(manager, client, "a", 7)
      tws(client, execution("0001.02.01", 10, 7))
      assert_receive {:order_event, "a", {:order_execution, %{exec_id: "0001.02.01", corrects: nil}}}
      tws(client, execution("0001.02.02", 10, 7, price: 149.0))
      assert_receive {:order_event, "a", {:order_execution, %{exec_id: "0001.02.02", corrects: "0001.02.01"}}}
      assert {:ok, %{executions: [%{exec_id: "0001.02.02"}]}} = OrderManager.get(manager, "a")

      # A different fill, and a repeat
      tws(client, execution("0001.03.01", 10, 7))
      assert_receive {:order_event, "a", {:order_execution, %{exec_id: "0001.03.01", corrects: nil}}}
      tws(client, execution("0001.02.01", 10, 7))
      assert {:ok, %{executions: [_, _]}} = OrderManager.get(manager, "a")
      refute_received {:order_event, _, {:order_execution, _}}
    end

    test "a commission for an unknown execution is still published" do
      client = start_client(10)
      _manager = start_manager(client)
      tws(client, commission_report("x.01", 1.0))
      assert_receive {:order_event, nil, {:order_commission, %{exec_id: "x.01"}}}
    end
  end

  # ---------------------------------------------------------------------------
  # Recovery
  # ---------------------------------------------------------------------------

  describe "recovery" do
    test "a new manager reads everything back, including orders placed elsewhere" do
      client = start_client(20)
      manager = start_manager(client)
      task = Task.async(fn -> OrderManager.recover(manager) end)

      answer_recovery(
        client,
        [open_order(10, 7, order_ref: "mine"), status(10, 7, "Submitted"), open_order(10, 8, client_id: 5)],
        [execution("e1.01", 11, 9, order_ref: "done")],
        [completed_order(9, "Filled", order_ref: "done"), completed_order(6, "Cancelled", filled_quantity: "0")],
        [commission_report("e1.01", 1.0)]
      )

      assert {:ok, summary} = Task.await(task)
      assert %{open: ["mine", "perm:8"], completed: ["done", "perm:6"], unresolved: []} = summary
      assert_receive {:orders_recovered, ^summary}

      assert {:ok, %{perm_id: 7, status: :submitted, origin: :adopted}} = OrderManager.get(manager, "mine")
      assert {:ok, %{status: :filled, active: false, executions: [execution]}} = OrderManager.get(manager, "done")
      assert %{commission: %{currency: "USD"}} = execution
      assert_receive {:order_event, "mine", {:order_adopted, %{perm_id: 7}}}

      # The recovered order works like any other
      assert :ok = OrderManager.modify(manager, "mine", limit: 149.0)
      assert_receive {:sent, %Proto.PlaceOrderRequest{order_id: 10, order: %{lmt_price: 149.0, transmit: true}}}
      assert :ok = OrderManager.cancel(manager, "mine")
      assert_receive {:sent, %Proto.CancelOrderRequest{order_id: 10}}
    end

    test "settles orders whose outcome was unknown after a reconnect" do
      client = start_client(10)
      manager = start_manager(client, auto_recover: true)
      answer_recovery(client, [], [], [])
      assert_receive {:orders_recovered, _}

      ids = ["working", "filled", "by-ref", "missing"]

      tasks =
        for id <- ids do
          {task, _} = place_async(manager, id, order_ref: id)
          task
        end

      Client.connection_closed(client)
      assert [{:unknown, :disconnected}] = tasks |> Task.await_many() |> Enum.uniq()

      connect(client, 14)

      answer_recovery(
        client,
        [open_order(10, 101), status(10, 101, "Submitted")],
        [execution("e1.01", 11, 102)],
        [completed_order(102, "Filled", []), completed_order(103, "Cancelled", order_ref: "by-ref")]
      )

      assert_receive {:orders_recovered, summary}
      assert %{open: ["working"], completed: ["filled", "by-ref"], unresolved: ["missing"]} = summary

      statuses = for id <- ids, {:ok, order} = OrderManager.get(manager, id), do: {order.status, order.perm_id}
      assert statuses == [{:submitted, 101}, {:filled, 102}, {:cancelled, 103}, {nil, nil}]
      assert_receive {:order_event, "filled", {:order_status, %{status: :filled}}}
      assert length(OrderManager.list(manager)) == 4
    end

    test "does not repeat executions and commissions already seen" do
      client = start_client(10)
      manager = start_manager(client)
      place(manager, client, "a", 7)
      tws(client, execution("e1.01", 10, 7))
      tws(client, commission_report("e1.01", 1.0))
      assert_receive {:order_event, "a", {:order_commission, _}}
      assert_receive {:order_event, "a", {:order_execution, _}}

      task = Task.async(fn -> OrderManager.recover(manager) end)
      answer_recovery(client, [open_order(10, 7)], [execution("e1.01", 10, 7)], [], [commission_report("e1.01", 1.0)])
      assert {:ok, %{open: ["a"]}} = Task.await(task)
      refute_received {:order_event, _, {:order_execution, _}}
      refute_received {:order_event, _, {:order_commission, _}}
    end

    test "failure is reported, and the manager stays usable" do
      client = start_client(10)
      manager = start_manager(client)
      assert {:error, {:open_orders, :timeout}} = OrderManager.recover(manager, timeout: 20)
      assert_receive {:orders_recovery_failed, {:open_orders, :timeout}}
      assert_receive {:sent, %Proto.AllOpenOrdersRequest{}}

      task = Task.async(fn -> OrderManager.recover(manager) end)
      assert_receive {:sent, %Proto.AllOpenOrdersRequest{}}
      Client.connection_closed(client)
      assert {:error, :disconnected} = Task.await(task)
      assert {:error, :not_connected} = OrderManager.recover(manager)
      connect(client, 10)
      place(manager, client, "a", 7)
    end

    test "stopping the manager leaves its orders open unless told otherwise" do
      for {opts, order_id} <- [{[], 10}, {[cancel_on_exit: true], 11}] do
        client = start_client(order_id)
        manager = start_manager(client, opts)
        place(manager, client, "a", 7)
        GenServer.stop(manager)
      end

      assert_receive {:sent, %Proto.CancelOrderRequest{order_id: 11}}
      refute_receive {:sent, %Proto.CancelOrderRequest{order_id: 10}}, 30
    end

    test "follows a named client across a restart" do
      Process.flag(:trap_exit, true)
      name = :"lifecycle_client_#{System.unique_integer([:positive])}"
      client = start_client(10, name: name, auto_reconnect: false)
      manager = start_manager(name)
      place(manager, client, "a", 7)

      Client.connection_closed(client)
      assert_receive {:EXIT, ^client, _}
      client = start_client(11, name: name)
      assert {:error, {:open_orders, :timeout}} = OrderManager.recover(manager, timeout: 10)

      tws(client, status(10, 7, "Filled"))
      assert_receive {:order_event, "a", {:order_status, %{status: :filled}}}
    end
  end
end
