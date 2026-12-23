defmodule IbEx.Client.Constants.OrderErrors do
  @moduledoc """
  Classifies the error codes TWS reports against an order ID.

  TWS uses the same message for refusals, warnings and plain notices, so a code
  arriving for an order does not mean the order was refused. Only codes documented
  as refusing the order are listed here. Everything else (for example `399`, `404`,
  `2109`, or a preset notice in the `10xxx` range) is treated as informational: the
  order may well be working, and its status messages are what decide.

  See the [TWS API message codes](https://interactivebrokers.github.io/tws-api/message_codes.html).
  """

  @placement_ranges [
    103..103,
    106..107,
    109..111,
    113..121,
    125..126,
    129..129,
    131..133,
    139..142,
    144..148,
    151..160,
    163..163,
    167..168,
    200..203,
    303..303,
    311..315,
    320..321,
    325..325,
    328..328,
    332..343,
    345..350,
    352..353,
    355..356,
    358..364,
    367..375,
    377..380,
    382..383,
    387..393,
    395..398,
    400..403,
    405..410,
    412..413,
    417..419,
    421..421,
    424..429,
    432..437,
    439..439,
    441..443,
    446..449,
    10_000..10_003,
    10_006..10_013,
    10_015..10_016,
    10_020..10_027,
    10_234..10_237,
    10_240..10_240,
    10_243..10_254,
    10_268..10_270
  ]

  # Refuse a change to an order that already exists; the order itself is unaffected.
  @modification_only [104, 105, 134, 329, 422, 440, 444, 2102, 10_241, 10_242]

  @placement MapSet.new(Enum.flat_map(@placement_ranges, &Enum.to_list/1))
  @modification MapSet.union(@placement, MapSet.new(@modification_only))

  @doc """
  Returns `true` if the code means a new order was refused (or cancelled outright, `202`).

  ## Examples

      iex> IbEx.Client.Constants.OrderErrors.placement_rejection?(201)
      true

      iex> IbEx.Client.Constants.OrderErrors.placement_rejection?(399)
      false

  """
  @spec placement_rejection?(integer()) :: boolean()
  def placement_rejection?(code), do: MapSet.member?(@placement, code)

  @doc """
  Returns `true` if the code means a change to an existing order was refused.
  """
  @spec modification_rejection?(integer()) :: boolean()
  def modification_rejection?(code), do: MapSet.member?(@modification, code)
end
