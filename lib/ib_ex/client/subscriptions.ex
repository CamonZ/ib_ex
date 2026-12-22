defmodule IbEx.Client.Subscriptions do
  @moduledoc """
  Handles initialization of the ETS table used by the client
  to map request ids or structs of a given message responses to the
  process that requested sending the message.

  Supports two entry shapes:

  * **Request entries** -- bounded stream accumulation with a buffer, caller info, and optional timer.
  * **Stream entries** -- long-lived subscriptions with a subscriber pid, monitor ref, and opaque subscription ref.

  ## Key Shapes

  ETS keys use consistently shaped tagged tuples:

  * `{:request_id, integer()}` -- for req_id-correlated conversations and streams
  * `{:global, module()}` -- for global-correlated conversations (no req_id)
  * `{:order_id, integer()}` -- for order lifecycle conversations
  * `{:system, reference()}` -- for system-level IB notifications and errors (`id == -1`)
  * `{:orders, reference()}` -- for subscribers to all order activity

  ## Request IDs and order IDs

  TWS reports errors with a single `id` field that holds either a request ID or an
  order ID, so the two must never overlap. Order IDs follow the sequence TWS hands
  out and stay below `first_reserved_request_id/0`. Once an API session starts,
  request IDs are allocated only from that value up to the largest 32-bit integer.
  The split is fixed, so it does not depend on the current `NextValidId` and holds
  across reconnects.
  """

  @first_reserved_request_id 2_000_000_000
  @last_request_id 2_147_483_647

  # ---------------------------------------------------------------------------
  # Initialization
  # ---------------------------------------------------------------------------

  def initialize do
    table_ref = :ets.new(:message_subscriptions, [:set, :public])
    :ets.insert(table_ref, {:message_request_ids, 1})
    table_ref
  end

  # ---------------------------------------------------------------------------
  # Request ID allocation
  # ---------------------------------------------------------------------------

  @doc """
  Allocates the next request id from the ETS counter without registering a subscription.
  """
  def allocate_request_id(table_ref) do
    [message_request_ids: next_request_id] = :ets.lookup(table_ref, :message_request_ids)
    :ets.update_counter(table_ref, :message_request_ids, {2, 1, @last_request_id, @first_reserved_request_id})
    next_request_id
  end

  @doc """
  The lowest ID reserved for requests. Order IDs are always below it.
  """
  @spec first_reserved_request_id() :: pos_integer()
  def first_reserved_request_id, do: @first_reserved_request_id

  @doc """
  Moves request ID allocation into the range reserved for requests.

  Called when an API session starts. Does nothing if the counter is already there,
  so IDs keep increasing across reconnects.
  """
  @spec reserve_request_ids(:ets.table()) :: :ok
  def reserve_request_ids(table_ref) do
    [message_request_ids: next_request_id] = :ets.lookup(table_ref, :message_request_ids)

    if next_request_id < @first_reserved_request_id do
      :ets.insert(table_ref, {:message_request_ids, @first_reserved_request_id})
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Legacy subscription helpers
  # ---------------------------------------------------------------------------

  def subscribe_by_modules(table_ref, modules, pid) when is_list(modules) do
    Enum.each(modules, &:ets.insert(table_ref, {&1, pid}))
    :ok
  end

  # ---------------------------------------------------------------------------
  # Rich entry registration
  # ---------------------------------------------------------------------------

  @doc """
  Registers a bounded-stream request entry in ETS.

  Stores a map with `type: :request`, the GenServer `from` reference,
  an empty accumulation buffer, a timer reference, and the request module.

  The ETS key is the tagged tuple passed as `key` (e.g. `{:request_id, 1}` or `{:global, Module}`).
  """
  def register_request(table_ref, key, from, timer_ref, request_module) when is_tuple(key) do
    entry = %{
      type: :request,
      from: from,
      buffer: [],
      timer_ref: timer_ref,
      request_module: request_module
    }

    :ets.insert(table_ref, {key, entry})
    :ok
  end

  @doc """
  Registers a long-lived stream subscription entry in ETS.

  Stores a map with `type: :stream`, the subscriber pid, a monitor reference,
  an opaque subscription reference, and the request module.

  The ETS key is the tagged tuple passed as `key` (e.g. `{:request_id, 1}`).

  ## Options

  * `:cancel_on_exit` -- whether TWS should be told to cancel when the subscriber dies (default: `true`)
  """
  def register_stream(
        table_ref,
        key,
        subscriber,
        monitor_ref,
        subscription_ref,
        request_module,
        request \\ nil,
        opts \\ []
      )
      when is_tuple(key) do
    entry = %{
      type: :stream,
      subscriber: subscriber,
      monitor_ref: monitor_ref,
      subscription_ref: subscription_ref,
      request_module: request_module,
      request: request,
      cancel_on_exit: Keyword.get(opts, :cancel_on_exit, true)
    }

    :ets.insert(table_ref, {key, entry})
    :ok
  end

  # ---------------------------------------------------------------------------
  # Buffer accumulation
  # ---------------------------------------------------------------------------

  @doc """
  Appends a response to the buffer of a request entry in ETS.

  Returns `{:ok, updated_entry}` on success or `{:error, :missing_subscription}` if the key
  is not found.
  """
  def append_response(table_ref, key, response) when is_tuple(key) do
    case :ets.lookup(table_ref, key) do
      [{^key, %{type: :request, buffer: buffer} = entry}] ->
        updated_entry = %{entry | buffer: buffer ++ [response]}
        :ets.insert(table_ref, {key, updated_entry})
        {:ok, updated_entry}

      _ ->
        {:error, :missing_subscription}
    end
  end

  # ---------------------------------------------------------------------------
  # Request completion
  # ---------------------------------------------------------------------------

  @doc """
  Completes a bounded-stream request by returning its accumulated buffer and
  deleting the ETS entry.

  Returns `{:ok, buffer}` on success or `{:error, :missing_subscription}` if the key
  is not found.
  """
  def complete_request(table_ref, key) when is_tuple(key) do
    case :ets.lookup(table_ref, key) do
      [{^key, %{type: :request, buffer: buffer}}] ->
        :ets.delete(table_ref, key)
        {:ok, buffer}

      _ ->
        {:error, :missing_subscription}
    end
  end

  # ---------------------------------------------------------------------------
  # Subscription removal
  # ---------------------------------------------------------------------------

  @doc """
  Removes any subscription entry by its key.
  """
  def remove_subscription(table_ref, key) when is_tuple(key) do
    :ets.delete(table_ref, key)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Lookup helpers
  # ---------------------------------------------------------------------------

  @doc """
  Looks up a subscription entry by key.

  Returns `{:ok, value}` where value is either a pid (legacy entries) or a full
  entry map (rich entries), or `{:error, :missing_subscription}` if not found.
  """
  def lookup(table_ref, key) do
    case :ets.lookup(table_ref, key) do
      [{_, value}] ->
        {:ok, value}

      _ ->
        {:error, :missing_subscription}
    end
  end

  @doc """
  Looks up a stream subscription entry by its opaque subscription reference.

  Returns `{:ok, key, entry}` on success or `{:error, :missing_subscription}` if no
  entry matches.
  """
  def lookup_by_subscription_ref(table_ref, subscription_ref) do
    # Match pattern: {key, %{type: :stream, subscription_ref: subscription_ref, ...}}
    # We use :ets.match_object with a guard-style approach via :ets.foldl
    result =
      :ets.foldl(
        fn
          {key, %{type: :stream, subscription_ref: ^subscription_ref} = entry}, _acc ->
            {:found, key, entry}

          _other, acc ->
            acc
        end,
        :not_found,
        table_ref
      )

    case result do
      {:found, key, entry} -> {:ok, key, entry}
      :not_found -> {:error, :missing_subscription}
    end
  end

  @doc """
  Looks up a stream subscription entry by its monitor reference.

  Returns `{:ok, key, entry}` on success or `{:error, :missing_subscription}` if no
  entry matches.
  """
  def lookup_by_monitor_ref(table_ref, monitor_ref) do
    result =
      :ets.foldl(
        fn
          {key, %{type: :stream, monitor_ref: ^monitor_ref} = entry}, _acc ->
            {:found, key, entry}

          _other, acc ->
            acc
        end,
        :not_found,
        table_ref
      )

    case result do
      {:found, key, entry} -> {:ok, key, entry}
      :not_found -> {:error, :missing_subscription}
    end
  end

  @doc """
  Returns all active system-level stream subscription entries.
  """
  def system_subscribers(table_ref), do: subscribers_of(table_ref, :system)

  @doc """
  Returns all active stream subscription entries for order activity.
  """
  def order_subscribers(table_ref), do: subscribers_of(table_ref, :orders)

  defp subscribers_of(table_ref, kind) do
    :ets.foldl(
      fn
        {{^kind, _ref}, %{type: :stream} = entry}, acc ->
          [entry | acc]

        _other, acc ->
          acc
      end,
      [],
      table_ref
    )
  end

  def reverse_lookup(table_ref, pid) do
    spec = {List.to_atom(~c"$1"), pid}

    # NOTE: this could match to multiple entries if the same pid is
    # tied to multiple requests, we return the first element returned by match/2
    case :ets.match(table_ref, spec) do
      [[key] | _] ->
        {:ok, key}

      _ ->
        {:error, :missing_subscription}
    end
  end
end
