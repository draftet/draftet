defmodule Backend.Files.Mime do
  @moduledoc """
  Magic-byte MIME detection and safe download disposition helpers.

  * `detect/1` and `detect_bytes/1` enforce the strict image-only set (`PNG`, `JPEG`, `GIF`, `WebP`)
    used by image blocks, page/app icons, avatars, and custom emojis.
  * `detect_general/3` and `detect_general_bytes/3` inspect up to 4 KiB of file header bytes to
    classify general file uploads without trusting client-supplied `Content-Type` headers.
  * `inline_safe?/1` strictly limits inline browser rendering to non-scriptable previewable media
    so active web formats (HTML, SVG, XML, JS, archives, unknown binaries) are always served as
    downloads (`Content-Disposition: attachment`).
  """

  @image_read_bytes 32
  @general_read_bytes 4096

  @inline_safe_types MapSet.new([
                       "image/png",
                       "image/jpeg",
                       "image/gif",
                       "image/webp",
                       "image/avif",
                       "image/bmp",
                       "application/pdf",
                       "video/mp4",
                       "video/webm",
                       "video/ogg",
                       "audio/mpeg",
                       "audio/ogg",
                       "audio/wav",
                       "audio/mp4",
                       "audio/flac",
                       "audio/webm"
                     ])

  @zip_extension_types %{
    ".docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    ".xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    ".pptx" => "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    ".odt" => "application/vnd.oasis.opendocument.text",
    ".ods" => "application/vnd.oasis.opendocument.spreadsheet",
    ".odp" => "application/vnd.oasis.opendocument.presentation",
    ".epub" => "application/epub+zip"
  }

  @text_extension_types %{
    ".txt" => "text/plain",
    ".log" => "text/plain",
    ".md" => "text/markdown",
    ".markdown" => "text/markdown",
    ".csv" => "text/csv",
    ".tsv" => "text/tab-separated-values",
    ".json" => "application/json",
    ".yaml" => "text/yaml",
    ".yml" => "text/yaml",
    ".xml" => "application/xml",
    ".html" => "text/html",
    ".htm" => "text/html",
    ".svg" => "image/svg+xml",
    ".css" => "text/plain",
    ".js" => "text/plain",
    ".mjs" => "text/plain",
    ".ts" => "text/plain",
    ".tsx" => "text/plain",
    ".jsx" => "text/plain",
    ".py" => "text/plain",
    ".ex" => "text/plain",
    ".exs" => "text/plain",
    ".rs" => "text/plain",
    ".go" => "text/plain",
    ".sql" => "text/plain",
    ".sh" => "text/plain",
    ".toml" => "text/plain",
    ".ini" => "text/plain"
  }

  @doc "Strict image detection (`image/png`, `image/jpeg`, `image/gif`, `image/webp`)."
  def detect(path) do
    with {:ok, bytes} <- read_header(path, @image_read_bytes) do
      detect_bytes(bytes)
    end
  end

  def detect_bytes(<<0x89, "PNG\r\n", 0x1A, "\n", _rest::binary>>), do: {:ok, "image/png"}
  def detect_bytes(<<0xFF, 0xD8, 0xFF, _rest::binary>>), do: {:ok, "image/jpeg"}
  def detect_bytes(<<"GIF87a", _rest::binary>>), do: {:ok, "image/gif"}
  def detect_bytes(<<"GIF89a", _rest::binary>>), do: {:ok, "image/gif"}

  def detect_bytes(<<"RIFF", _size::binary-size(4), "WEBP", _rest::binary>>),
    do: {:ok, "image/webp"}

  def detect_bytes(_bytes), do: {:error, :unsupported_media_type}

  @doc "General file detection from disk header bytes and filename extension."
  def detect_general(path, filename \\ "file", _claimed_type \\ nil) do
    with {:ok, bytes} <- read_header(path, @general_read_bytes) do
      detect_general_bytes(bytes, filename)
    end
  end

  @doc "General file detection from up to the first 4 KiB of bytes and filename extension."
  def detect_general_bytes(bytes, filename \\ "file", _claimed_type \\ nil)
      when is_binary(bytes) do
    if byte_size(bytes) == 0 do
      {:error, :empty_file}
    else
      ext = extension(filename)

      type =
        case detect_bytes(bytes) do
          {:ok, image_type} -> image_type
          {:error, _} -> detect_magic_or_text(bytes, ext)
        end

      {:ok, type}
    end
  end

  @doc "Returns `true` only for non-scriptable media types safe to render inline in browsers."
  def inline_safe?(content_type) when is_binary(content_type) do
    base = content_type |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()
    MapSet.member?(@inline_safe_types, base)
  end

  def inline_safe?(_), do: false

  @doc """
  Builds a safe `Content-Disposition` header value with ASCII fallback and RFC 5987 UTF-8 filename.
  """
  def content_disposition(content_type, filename, opts \\ []) do
    force_download = Keyword.get(opts, :force_download, false)

    disposition =
      if not force_download and inline_safe?(content_type), do: "inline", else: "attachment"

    clean =
      (filename || "file")
      |> Path.basename()
      |> String.replace(~r/[\x00-\x1F\x7F"\\]/u, "")
      |> String.trim()
      |> case do
        "" -> "file"
        safe -> String.slice(safe, 0, 200)
      end

    ascii_fallback =
      clean
      |> String.replace(~r/[^\x20-\x7E]/u, "_")
      |> case do
        "" -> "file"
        value -> value
      end

    encoded_utf8 = URI.encode(clean, &rfc5987_char?/1)
    ~s(#{disposition}; filename="#{ascii_fallback}"; filename*=UTF-8''#{encoded_utf8})
  end

  defp detect_magic_or_text(bytes, ext) do
    cond do
      # PDF
      match?(<<"%PDF-", _::binary>>, bytes) ->
        "application/pdf"

      # Images beyond PNG/JPEG/GIF/WebP
      match?(<<"BM", _::binary>>, bytes) ->
        "image/bmp"

      match?(<<0x00, 0x00, 0x01, 0x00, _::binary>>, bytes) ->
        "image/x-icon"

      # ISO Base Media File Format (MP4, MOV, M4A, AVIF, HEIC)
      match?(<<_::binary-size(4), "ftyp", _::binary>>, bytes) ->
        detect_ftyp(bytes, ext)

      # ZIP and ZIP-based office/ebook formats
      match?(<<"PK", 0x03, 0x04, _::binary>>, bytes) or
        match?(<<"PK", 0x05, 0x06, _::binary>>, bytes) or
          match?(<<"PK", 0x07, 0x08, _::binary>>, bytes) ->
        Map.get(@zip_extension_types, ext, "application/zip")

      # GZIP / ZSTD / 7z / RAR / TAR
      match?(<<0x1F, 0x8B, _::binary>>, bytes) ->
        "application/gzip"

      match?(<<0x28, 0xB5, 0x2F, 0xFD, _::binary>>, bytes) ->
        "application/zstd"

      match?(<<"7z", 0xBC, 0xAF, 0x27, 0x1C, _::binary>>, bytes) ->
        "application/x-7z-compressed"

      match?(<<"Rar!", 0x1A, 0x07, _::binary>>, bytes) ->
        "application/vnd.rar"

      byte_size(bytes) >= 263 and binary_part(bytes, 257, 5) == "ustar" ->
        "application/x-tar"

      # Audio / Video
      match?(<<0x1A, 0x45, 0xDF, 0xA3, _::binary>>, bytes) ->
        cond do
          ext == ".mkv" -> "video/x-matroska"
          ext == ".weba" -> "audio/webm"
          true -> "video/webm"
        end

      match?(<<"OggS", _::binary>>, bytes) ->
        if ext in [".ogv", ".ogg_video"], do: "video/ogg", else: "audio/ogg"

      match?(<<"RIFF", _::binary-size(4), "WAVE", _::binary>>, bytes) ->
        "audio/wav"

      match?(<<"fLaC", _::binary>>, bytes) ->
        "audio/flac"

      match?(<<"ID3", _::binary>>, bytes) or
        match?(<<0xFF, 0xFB, _::binary>>, bytes) or
        match?(<<0xFF, 0xF3, _::binary>>, bytes) or
          match?(<<0xFF, 0xF2, _::binary>>, bytes) ->
        "audio/mpeg"

      # Text-based formats (UTF-8 without NUL bytes)
      looks_like_text?(bytes) ->
        detect_text_type(bytes, ext)

      true ->
        "application/octet-stream"
    end
  end

  defp detect_ftyp(<<_::binary-size(4), "ftyp", brand::binary-size(4), _::binary>>, ext) do
    cond do
      brand in ["avif", "avis"] -> "image/avif"
      brand in ["heic", "heix", "mif1", "msf1"] -> "image/heic"
      brand == "qt  " -> "video/quicktime"
      brand in ["M4A ", "M4B "] or ext == ".m4a" -> "audio/mp4"
      true -> "video/mp4"
    end
  end

  defp detect_ftyp(_bytes, _ext), do: "video/mp4"

  defp looks_like_text?(bytes) do
    :binary.match(bytes, <<0>>) == :nomatch and valid_utf8_prefix?(bytes)
  end

  # A 4 KiB header slice can cut through the last multi-byte UTF-8 codepoint; allow up to 3 trailing bytes.
  defp valid_utf8_prefix?(bytes) do
    String.valid?(bytes) or
      Enum.any?(1..min(3, byte_size(bytes)), fn trim ->
        String.valid?(binary_part(bytes, 0, byte_size(bytes) - trim))
      end)
  end

  defp detect_text_type(bytes, ext) do
    trimmed = String.trim_leading(bytes)

    cond do
      Regex.match?(~r/\A(?:<\?xml[^>]*>\s*)?<svg[\s>]/i, trimmed) ->
        "image/svg+xml"

      Regex.match?(~r/\A<!doctype\s+html|\A<html[\s>]/i, trimmed) ->
        "text/html"

      Map.has_key?(@text_extension_types, ext) ->
        Map.fetch!(@text_extension_types, ext)

      true ->
        "text/plain"
    end
  end

  defp extension(filename) when is_binary(filename) do
    filename |> Path.basename() |> Path.extname() |> String.downcase()
  end

  defp extension(_), do: ""

  defp rfc5987_char?(c) do
    (c >= ?a and c <= ?z) or
      (c >= ?A and c <= ?Z) or
      (c >= ?0 and c <= ?9) or
      c in [?!, ?#, ?$, ?&, ?+, ?-, ?., ?^, ?_, ?`, ?|, ?~]
  end

  defp read_header(path, max_bytes) do
    File.open(path, [:read, :binary], fn file -> IO.binread(file, max_bytes) end)
    |> case do
      {:ok, bytes} when is_binary(bytes) -> {:ok, bytes}
      {:ok, :eof} -> {:ok, <<>>}
      {:error, reason} -> {:error, reason}
    end
  end
end
