defmodule Backend.Files.MimeTest do
  use ExUnit.Case, async: true

  alias Backend.Files.Mime

  test "detects supported images from their signatures" do
    assert Mime.detect_bytes(<<0x89, "PNG\r\n", 0x1A, "\n", 0, 0>>) == {:ok, "image/png"}
    assert Mime.detect_bytes(<<0xFF, 0xD8, 0xFF, 0>>) == {:ok, "image/jpeg"}
    assert Mime.detect_bytes("GIF89a-data") == {:ok, "image/gif"}
    assert Mime.detect_bytes(<<"RIFF", 12::little-32, "WEBP", 0>>) == {:ok, "image/webp"}
  end

  test "rejects file content that is not a supported image" do
    assert Mime.detect_bytes("<script>alert(1)</script>") == {:error, :unsupported_media_type}
  end

  test "detects general file formats from magic bytes and text content" do
    assert Mime.detect_general_bytes("%PDF-1.7\n...", "report.pdf") == {:ok, "application/pdf"}
    assert Mime.detect_general_bytes(<<"PK", 0x03, 0x04, 0, 0>>, "archive.zip") == {:ok, "application/zip"}

    assert Mime.detect_general_bytes(<<"PK", 0x03, 0x04, 0, 0>>, "spec.docx") ==
             {:ok, "application/vnd.openxmlformats-officedocument.wordprocessingml.document"}

    assert Mime.detect_general_bytes(<<0x1F, 0x8B, 0x08, 0>>, "logs.tar.gz") == {:ok, "application/gzip"}
    assert Mime.detect_general_bytes(<<0, 0, 0, 24, "ftypisom", 0>>, "clip.mp4") == {:ok, "video/mp4"}
    assert Mime.detect_general_bytes(<<0, 0, 0, 24, "ftypM4A ", 0>>, "note.m4a") == {:ok, "audio/mp4"}
    assert Mime.detect_general_bytes(<<"RIFF", 0, 0, 0, 0, "WAVE">>, "sound.wav") == {:ok, "audio/wav"}
    assert Mime.detect_general_bytes("{\"ok\":true}", "data.json") == {:ok, "application/json"}
    assert Mime.detect_general_bytes("a,b\n1,2\n", "rows.csv") == {:ok, "text/csv"}
    assert Mime.detect_general_bytes("<!DOCTYPE html><html></html>", "page.txt") == {:ok, "text/html"}
    assert Mime.detect_general_bytes("<svg xmlns='x'></svg>", "icon.png") == {:ok, "image/svg+xml"}
    assert Mime.detect_general_bytes(<<0x00, 0x01, 0x02, 0xFF, 0xFE>>, "blob.bin") == {:ok, "application/octet-stream"}
    assert Mime.detect_general_bytes("", "empty.txt") == {:error, :empty_file}
  end

  test "inline_safe? strictly excludes active web content and binaries" do
    assert Mime.inline_safe?("image/png")
    assert Mime.inline_safe?("application/pdf")
    assert Mime.inline_safe?("video/mp4")
    assert Mime.inline_safe?("audio/mpeg")

    refute Mime.inline_safe?("text/html")
    refute Mime.inline_safe?("image/svg+xml")
    refute Mime.inline_safe?("application/javascript")
    refute Mime.inline_safe?("application/zip")
    refute Mime.inline_safe?("application/octet-stream")
  end

  test "content_disposition enforces attachment for unsafe types and sanitizes filenames" do
    assert Mime.content_disposition("image/png", "photo.png") =~ ~r/^inline; filename="photo\.png"/
    assert Mime.content_disposition("image/png", "photo.png", force_download: true) =~ ~r/^attachment;/
    assert Mime.content_disposition("text/html", "evil.html") =~ ~r/^attachment;/
    assert Mime.content_disposition("image/svg+xml", "xss.svg") =~ ~r/^attachment;/

    header = Mime.content_disposition("application/pdf", "../bad\"\r\nname café.pdf")
    refute header =~ "\r"
    refute header =~ "\n"
    refute header =~ ".."
    assert header =~ "filename*=UTF-8''"
  end
end
