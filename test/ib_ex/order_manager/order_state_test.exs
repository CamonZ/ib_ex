defmodule IbEx.OrderManager.OrderStateTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias IbEx.OrderManager.OrderState

  @working [:api_pending, :pending_submit, :pending_cancel, :pre_submitted, :submitted]
  @cancelled [:cancelled, :api_cancelled]
  @reported @working ++ @cancelled ++ [:filled, :inactive, "Unknown"]

  # What each status can be followed by
  @allowed Map.merge(
             Map.new([nil, "Unknown" | @working], &{&1, @reported}),
             %{
               filled: [:filled],
               cancelled: [:filled | @cancelled],
               api_cancelled: [:filled | @cancelled],
               inactive: @reported -- ["Unknown"],
               rejected: @reported -- ["Unknown", :inactive]
             }
           )

  defp order(status, filled \\ nil) do
    %{status: status, active: not OrderState.terminal?(status), filled: filled, remaining: nil, avg_price: nil}
  end

  defp update(status, filled), do: %{status: status, filled: filled, remaining: Decimal.new(1), avg_price: nil}

  test "every pair of statuses" do
    for {from, allowed} <- @allowed, to <- @reported do
      result = OrderState.apply_status(order(from), update(to, Decimal.new(0)))

      if to in allowed do
        assert {:ok, %{status: ^to, active: active}} = result
        assert {from, to, active} == {from, to, to in ["Unknown" | @working]}
      else
        assert {from, to, result} == {from, to, :ignore}
      end
    end
  end

  test "quantities are kept when the reported ones are missing or lower" do
    order = order(:submitted, Decimal.new(60))

    assert OrderState.put_quantities(order, update(nil, nil)) == order
    assert OrderState.put_quantities(order, update(nil, Decimal.new(59))) == order

    # The same fill with a new remaining quantity, as after a modification
    assert %{remaining: %Decimal{}} = OrderState.put_quantities(order, update(nil, Decimal.new(60)))
  end

  property "a fill is final and the filled quantity never goes down" do
    check all(updates <- list_of({member_of(@reported), integer(0..100)})) do
      Enum.reduce(updates, order(nil), fn {status, filled}, order ->
        case OrderState.apply_status(order, update(status, Decimal.new(filled))) do
          {:ok, next} ->
            if order.status == :filled, do: assert(next.status == :filled)
            if order.status in @cancelled, do: refute(next.active)
            if order.filled, do: refute(Decimal.compare(next.filled, order.filled) == :lt)
            next

          :ignore ->
            order
        end
      end)
    end
  end
end
