defmodule IbEx.Client.Constants.OrderErrorsTest do
  use ExUnit.Case, async: true

  alias IbEx.Client.Constants.OrderErrors

  doctest OrderErrors

  test "warnings and notices do not reject an order" do
    for code <- [164, 399, 404, 2102, 2109, 2137, 10_349, 10_148, 135, 136, 161, 99_999] do
      refute OrderErrors.placement_rejection?(code), "#{code} should not reject a placement"
    end
  end

  test "documented refusals reject an order" do
    for code <- [103, 110, 200, 201, 202, 203, 321, 387, 434, 10_006, 10_243] do
      assert OrderErrors.placement_rejection?(code), "#{code} should reject a placement"
    end
  end

  test "codes about changing an order reject only the modification" do
    for code <- [104, 105, 2102] do
      refute OrderErrors.placement_rejection?(code)
      assert OrderErrors.modification_rejection?(code)
    end

    assert OrderErrors.modification_rejection?(201)
    refute OrderErrors.modification_rejection?(399)
  end
end
