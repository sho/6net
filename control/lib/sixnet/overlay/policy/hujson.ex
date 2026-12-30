defmodule Sixnet.Overlay.Policy.HuJSON do
  @moduledoc """
  Parses HuJSON (JSON with `//` line comments, `/* */` block comments, and
  trailing commas) into an Elixir map while preserving line positions for
  syntax error diagnostics.

  Pure and self-contained; enforces an upper bound on raw document size before
  scanning.
  """

  @max_bytes 256 * 1024

  @type diagnostic :: %{path: String.t(), message: String.t()}

  @doc "Maximum raw policy document size in bytes."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  Parses a HuJSON string into a JSON object map.

  Returns `{:ok, map}` or `{:error, [diagnostic]}`.
  """
  @spec parse(term()) :: {:ok, map()} | {:error, [diagnostic()]}
  def parse(raw) when not is_binary(raw) do
    {:error, [%{path: "$", message: "policy must be a string"}]}
  end

  def parse(raw) when byte_size(raw) > @max_bytes do
    {:error,
     [
       %{
         path: "$",
         message: "policy exceeds maximum size of #{@max_bytes} bytes",
         code: "too_large"
       }
     ]}
  end

  def parse(raw) do
    with {:ok, json} <- standardize(raw),
         {:ok, decoded} <- decode_json(json, raw) do
      case decoded do
        %{} = map -> {:ok, map}
        _other -> {:error, [%{path: "$", message: "policy must be a JSON object"}]}
      end
    end
  end

  @doc """
  Strips HuJSON comments and trailing commas, returning standard JSON with
  identical line numbers.
  """
  @spec standardize(String.t()) :: {:ok, String.t()} | {:error, [diagnostic()]}
  def standardize(raw) when is_binary(raw) do
    with {:ok, no_comments} <- strip_comments(raw, [], 1) do
      {:ok, strip_trailing_commas(no_comments)}
    end
  end

  # ── Comment stripping (preserves line breaks) ─────────────────────────────

  defp strip_comments(<<>>, acc, _line), do: {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

  # Enter string literal
  defp strip_comments(<<?", rest::binary>>, acc, line) do
    scan_string(rest, [?" | acc], line)
  end

  # Line comment: // ... \n
  defp strip_comments(<<"//", rest::binary>>, acc, line) do
    skip_line_comment(rest, acc, line)
  end

  # Block comment: /* ... */
  defp strip_comments(<<"/*", rest::binary>>, acc, line) do
    skip_block_comment(rest, acc, line, line)
  end

  defp strip_comments(<<?\n, rest::binary>>, acc, line) do
    strip_comments(rest, [?\n | acc], line + 1)
  end

  defp strip_comments(<<c, rest::binary>>, acc, line) do
    strip_comments(rest, [c | acc], line)
  end

  defp scan_string(<<>>, _acc, line) do
    {:error, [%{path: "$", message: "unterminated string literal at line #{line}"}]}
  end

  defp scan_string(<<?\\, c, rest::binary>>, acc, line) do
    next_line = if c == ?\n, do: line + 1, else: line
    scan_string(rest, [c, ?\\ | acc], next_line)
  end

  defp scan_string(<<?", rest::binary>>, acc, line) do
    strip_comments(rest, [?" | acc], line)
  end

  defp scan_string(<<?\n, rest::binary>>, acc, line) do
    scan_string(rest, [?\n | acc], line + 1)
  end

  defp scan_string(<<c, rest::binary>>, acc, line) do
    scan_string(rest, [c | acc], line)
  end

  defp skip_line_comment(<<>>, acc, line), do: strip_comments(<<>>, acc, line)

  defp skip_line_comment(<<?\r, ?\n, rest::binary>>, acc, line) do
    strip_comments(rest, [?\n, ?\r | acc], line + 1)
  end

  defp skip_line_comment(<<?\n, rest::binary>>, acc, line) do
    strip_comments(rest, [?\n | acc], line + 1)
  end

  defp skip_line_comment(<<_c, rest::binary>>, acc, line) do
    skip_line_comment(rest, acc, line)
  end

  defp skip_block_comment(<<>>, _acc, start_line, _line) do
    {:error, [%{path: "$", message: "unterminated block comment starting at line #{start_line}"}]}
  end

  defp skip_block_comment(<<"*/", rest::binary>>, acc, _start_line, line) do
    # Insert a space so tokens on either side of `/* */` never fuse.
    strip_comments(rest, [?\s | acc], line)
  end

  defp skip_block_comment(<<?\n, rest::binary>>, acc, start_line, line) do
    skip_block_comment(rest, [?\n | acc], start_line, line + 1)
  end

  defp skip_block_comment(<<_c, rest::binary>>, acc, start_line, line) do
    skip_block_comment(rest, acc, start_line, line)
  end

  # ── Trailing comma stripping (outside strings) ────────────────────────────

  defp strip_trailing_commas(bin), do: do_strip_commas(bin, [])

  defp do_strip_commas(<<>>, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp do_strip_commas(<<?", rest::binary>>, acc) do
    copy_string(rest, [?" | acc])
  end

  defp do_strip_commas(<<?,, rest::binary>>, acc) do
    if followed_by_closer?(rest) do
      do_strip_commas(rest, acc)
    else
      do_strip_commas(rest, [?, | acc])
    end
  end

  defp do_strip_commas(<<c, rest::binary>>, acc) do
    do_strip_commas(rest, [c | acc])
  end

  defp copy_string(<<>>, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp copy_string(<<?\\, c, rest::binary>>, acc) do
    copy_string(rest, [c, ?\\ | acc])
  end

  defp copy_string(<<?", rest::binary>>, acc) do
    do_strip_commas(rest, [?" | acc])
  end

  defp copy_string(<<c, rest::binary>>, acc) do
    copy_string(rest, [c | acc])
  end

  defp followed_by_closer?(<<c, rest::binary>>) when c in [?\s, ?\t, ?\r, ?\n],
    do: followed_by_closer?(rest)

  defp followed_by_closer?(<<c, _rest::binary>>) when c in [?}, ?]], do: true
  defp followed_by_closer?(_other), do: false

  # ── JSON decoding with line/column diagnostics ────────────────────────────

  defp decode_json(json, _raw) do
    case Jason.decode(json) do
      {:ok, decoded} ->
        {:ok, decoded}

      {:error, %Jason.DecodeError{position: pos} = err} ->
        {line, col} = line_col(json, pos)

        {:error,
         [
           %{
             path: "$",
             message:
               "JSON syntax error at line #{line}, column #{col}: #{Exception.message(err)}"
           }
         ]}
    end
  end

  defp line_col(bin, pos) when is_integer(pos) and pos >= 0 do
    prefix = binary_part(bin, 0, min(pos, byte_size(bin)))
    lines = String.split(prefix, "\n")
    {length(lines), String.length(List.last(lines)) + 1}
  end

  defp line_col(_bin, _pos), do: {1, 1}
end
