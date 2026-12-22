defmodule IbEx.OrderManager.OrderBuilder do
  @moduledoc false
  # Translates the keyword options of `IbEx.OrderManager` into `Proto.Order` structs.

  alias IbEx.Client.Proto.Protobuf, as: Proto
  alias IbEx.Client.Utils

  # Set by the manager, or not a real order (what-if requests never get a perm_id)
  @managed_fields [:order_id, :client_id, :perm_id, :what_if]

  @spec build(:buy | :sell, pos_integer(), keyword()) :: {:ok, Proto.Order.t()} | {:error, term()}
  def build(action, quantity, opts) do
    base = %Proto.Order{
      action: if(action == :buy, do: "BUY", else: "SELL"),
      total_quantity: Integer.to_string(quantity),
      order_type: infer_order_type(opts[:stop], opts[:limit]),
      tif: "DAY",
      outside_rth: false,
      transmit: true
    }

    apply_options(base, Keyword.delete(opts, :quantity))
  end

  @doc """
  Applies place/modify options to an order. Options that are absent or `nil` leave the order as it is.
  """
  @spec apply_options(Proto.Order.t(), keyword()) :: {:ok, Proto.Order.t()} | {:error, term()}
  def apply_options(order, opts) do
    fields = Map.new(opts[:order_fields] || [])

    with :ok <- validate_fields(fields) do
      order =
        opts
        |> Enum.reject(fn {_option, value} -> is_nil(value) end)
        |> Enum.reduce(order, &apply_option/2)
        |> struct!(fields)

      # Encoding here keeps a badly typed value from raising inside the client process
      _ = Protobuf.encode(order)
      {:ok, order}
    end
  rescue
    error -> {:error, {:invalid_order, Exception.message(error)}}
  end

  defp infer_order_type(nil, nil), do: "MKT"
  defp infer_order_type(nil, _limit), do: "LMT"
  defp infer_order_type(_stop, nil), do: "STP"
  defp infer_order_type(_stop, _limit), do: "STP LMT"

  defp apply_option({:quantity, value}, order), do: %{order | total_quantity: quantity(value)}
  defp apply_option({:limit, value}, order), do: %{order | lmt_price: price(value)}
  defp apply_option({:stop, value}, order), do: %{order | aux_price: price(value)}
  defp apply_option({:tif, value}, order), do: %{order | tif: tif_to_string(value)}

  defp apply_option({option, value}, order) when option in [:outside_rth, :transmit, :order_ref, :account] do
    Map.put(order, option, value)
  end

  defp apply_option(_other, order), do: order

  defp price(value) when is_number(value) or is_struct(value, Decimal), do: Utils.to_float(value)
  defp price(value), do: raise(ArgumentError, "invalid price: #{inspect(value)}")

  defp quantity(value) when is_number(value) or is_struct(value, Decimal) do
    decimal = Utils.to_decimal(value)
    if Decimal.positive?(decimal), do: Decimal.to_string(decimal, :normal), else: invalid_quantity(value)
  end

  defp quantity(value), do: invalid_quantity(value)
  defp invalid_quantity(value), do: raise(ArgumentError, "invalid quantity: #{inspect(value)}")

  defp tif_to_string(tif) when is_atom(tif), do: tif |> Atom.to_string() |> String.upcase()
  defp tif_to_string(tif) when is_binary(tif), do: tif

  defp validate_fields(fields) do
    known = Proto.Order.__struct__() |> Map.from_struct() |> Map.drop([:__unknown_fields__ | @managed_fields])

    case Map.keys(fields) -- Map.keys(known) do
      [] -> :ok
      unsupported -> {:error, {:unsupported_order_fields, unsupported}}
    end
  end
end
