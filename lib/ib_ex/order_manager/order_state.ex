defmodule IbEx.OrderManager.OrderState do
  @moduledoc """
  Decides how a status reported by TWS changes a tracked order.

  Statuses can arrive late or more than once, so the latest message is not always the current
  state of the order:

  * `:filled` is final.
  * `:cancelled` and `:api_cancelled` can only become `:filled`, when a fill was faster than the
    cancel. They never become active again.
  * `:inactive` and `:rejected` orders become active again when TWS reports them as working.
  * The filled quantity never goes down. A status with a lower one is outdated, so its quantities
    are left out.
  """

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

  @terminal [:filled, :cancelled, :api_cancelled, :inactive, :rejected]
  @working [:api_pending, :pending_submit, :pending_cancel, :pre_submitted, :submitted]
  @cancelled [:cancelled, :api_cancelled]
  @revivable [:inactive, :rejected]

  @type quantities :: %{
          required(:filled) => Decimal.t() | nil,
          required(:remaining) => Decimal.t() | nil,
          required(:avg_price) => Decimal.t() | nil,
          optional(any()) => any()
        }

  @doc """
  Translates a TWS status. Unknown ones are returned unchanged.
  """
  @spec from_tws(String.t() | nil) :: IbEx.OrderManager.status() | nil
  def from_tws(status), do: Map.get(@status_mapping, status, status)

  @doc """
  Returns `true` if an order with this status is no longer active.
  """
  @spec terminal?(IbEx.OrderManager.status() | nil) :: boolean()
  def terminal?(status), do: status in @terminal

  @doc """
  Applies a reported status to an order, or returns `:ignore` if the order is already past it.
  """
  @spec apply_status(map(), map()) :: {:ok, map()} | :ignore
  def apply_status(order, %{status: status} = update) do
    if allowed?(order, status),
      do: {:ok, put_quantities(%{order | status: status, active: not terminal?(status)}, update)},
      else: :ignore
  end

  @doc """
  Takes over reported quantities, unless they are older than the ones already known.
  """
  @spec put_quantities(map(), quantities()) :: map()
  def put_quantities(order, update) do
    if outdated?(order.filled, update.filled),
      do: order,
      else: Map.merge(order, Map.take(update, [:filled, :remaining, :avg_price]))
  end

  defp allowed?(%{status: :filled}, status), do: status == :filled
  defp allowed?(%{status: current}, status) when current in @cancelled, do: status in [:filled | @cancelled]
  # The rejection says more than the inactive status that follows it
  defp allowed?(%{status: :rejected}, :inactive), do: false
  defp allowed?(%{active: true}, _status), do: true
  defp allowed?(%{status: current}, status) when current in @revivable and status in @working, do: true
  defp allowed?(_order, status), do: terminal?(status)

  defp outdated?(nil, _reported), do: false
  defp outdated?(_known, nil), do: true
  defp outdated?(known, reported), do: Decimal.compare(reported, known) == :lt
end
