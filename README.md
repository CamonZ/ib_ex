# IbEx

Library to connect to the Interactive Brokers TWS Client in Elixir

## Installation

If [available in Hex](https://hex.pm/docs/publish), the package can be installed
by adding `ib_ex` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:ib_ex, "~> 0.1.0"}
  ]
end
```

## Orders

```elixir
{:ok, client} = IbEx.Client.start_link(host: {127, 0, 0, 1}, port: 7497)
{:ok, resolver} = IbEx.Client.ContractResolver.start_link(client: client)

{:ok, orders} =
  IbEx.OrderManager.start_link(client: client, resolver: resolver, pubsub: MyApp.PubSub, auto_recover: true)

Phoenix.PubSub.subscribe(MyApp.PubSub, "ib_ex:orders")

case IbEx.OrderManager.place(orders, "order-1", {:stock, "AAPL"}, :buy, 100, limit: 150.0, order_ref: "order-1") do
  :ok -> :acknowledged
  {:error, reason} -> {:not_placed, reason}
  {:unknown, reason} -> {:check_with_recover, reason}
end

:ok = IbEx.OrderManager.modify(orders, "order-1", limit: 151.0)
:ok = IbEx.OrderManager.cancel(orders, "order-1")
```

See `IbEx.OrderManager` for the events, and for how orders are recovered after a reconnect or restart.

Documentation can be generated with [ExDoc](https://github.com/elixir-lang/ex_doc)
and published on [HexDocs](https://hexdocs.pm). Once published, the docs can
be found at [https://hexdocs.pm/ib_ex](https://hexdocs.pm/ib_ex).

