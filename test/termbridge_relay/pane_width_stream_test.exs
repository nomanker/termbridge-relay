defmodule TermbridgeRelay.PaneWidthStreamTest do
  use ExUnit.Case, async: true

  alias TermbridgeRelay.Herdr.PaneWidthStream

  test "clamp_cols bounds column widths safely" do
    assert PaneWidthStream.clamp_cols(10) == 36
    assert PaneWidthStream.clamp_cols(50) == 50
    assert PaneWidthStream.clamp_cols(52.8) == 52
    assert PaneWidthStream.clamp_cols(999) == 240
    assert PaneWidthStream.clamp_cols(nil) == 50
  end

  test "parse_stty_size parses rows and cols" do
    assert {:ok, {44, 155}} = PaneWidthStream.parse_stty_size("44 155\n")
    assert {:ok, {44, 50}} = PaneWidthStream.parse_stty_size("  44   50 ")
    assert {:error, _} = PaneWidthStream.parse_stty_size("0 50")
    assert {:error, _} = PaneWidthStream.parse_stty_size("invalid")
  end

  test "validate_tty_name accepts macOS ttys and Linux pts only" do
    assert {:ok, "/dev/ttys006"} = PaneWidthStream.validate_tty_name("ttys006\n")
    assert {:ok, "/dev/pts/3"} = PaneWidthStream.validate_tty_name("pts/3")
    assert {:ok, "/dev/ttys012"} = PaneWidthStream.validate_tty_name("/dev/ttys012")
    assert {:error, _} = PaneWidthStream.validate_tty_name("??")
    assert {:error, _} = PaneWidthStream.validate_tty_name("../etc/passwd")
    assert {:error, _} = PaneWidthStream.validate_tty_name("ttys0;rm -rf /")
  end

  test "mobile_active? detects narrowed pane vs desktop width" do
    assert PaneWidthStream.mobile_active?(50, 155, 156)
    refute PaneWidthStream.mobile_active?(155, 155, 156)
    assert PaneWidthStream.mobile_active?(52, nil, 156)
    refute PaneWidthStream.mobile_active?(120, nil, 156)
  end
end
