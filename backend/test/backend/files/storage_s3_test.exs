defmodule Backend.Files.Storage.S3Test do
  use ExUnit.Case, async: true

  alias Backend.Files.Storage.S3

  @cfg %{
    bucket: "n-files",
    region: "auto",
    endpoint: "http://minio.internal:9000",
    public_endpoint: "https://files.example.com",
    access_key_id: "AKIAEXAMPLE",
    secret_access_key: "secret-key-example",
    session_token: nil,
    path_style: true
  }

  test "presigns GET URLs against public_endpoint with response override query parameters" do
    now = ~U[2026-12-19 00:00:00Z]

    url =
      S3.presign_url(:get, "ws-1/ab/file-1", @cfg, now, 300,
        query_params: [
          {"response-content-type", "application/pdf"},
          {"response-content-disposition", ~s(inline; filename="report.pdf")}
        ]
      )

    uri = URI.parse(url)
    query = URI.decode_query(uri.query)

    assert uri.scheme == "https"
    assert uri.host == "files.example.com"
    assert uri.path == "/n-files/ws-1/ab/file-1"
    assert query["X-Amz-Algorithm"] == "AWS4-HMAC-SHA256"
    assert query["X-Amz-Credential"] == "AKIAEXAMPLE/20261219/auto/s3/aws4_request"
    assert query["X-Amz-Date"] == "20261219T000000Z"
    assert query["X-Amz-Expires"] == "300"
    assert query["X-Amz-SignedHeaders"] == "host"
    assert query["response-content-type"] == "application/pdf"
    assert query["response-content-disposition"] == ~s(inline; filename="report.pdf")
    assert String.length(query["X-Amz-Signature"]) == 64
  end

  test "presigns PUT URLs locking content-length and content-type in signed headers" do
    now = ~U[2026-12-19 00:00:00Z]
    cfg = %{@cfg | public_endpoint: nil, path_style: false, endpoint: "https://s3.us-east-1.amazonaws.com", region: "us-east-1"}

    url =
      S3.presign_url(:put, "ws-1/ab/file-2", cfg, now, 900,
        extra_signed_headers: [
          {"content-length", "4096"},
          {"content-type", "application/octet-stream"}
        ]
      )

    uri = URI.parse(url)
    query = URI.decode_query(uri.query)

    assert uri.host == "n-files.s3.us-east-1.amazonaws.com"
    assert uri.path == "/ws-1/ab/file-2"
    assert query["X-Amz-SignedHeaders"] == "content-length;content-type;host"
    assert query["X-Amz-Expires"] == "900"
    assert String.length(query["X-Amz-Signature"]) == 64
  end

  test "matches the official AWS S3 SigV4 query-string presign reference vector" do
    # Official AWS S3 SigV4 Example: Authenticating Requests: Using Query Parameters
    cfg = %{
      bucket: "examplebucket",
      region: "us-east-1",
      endpoint: "https://s3.amazonaws.com",
      public_endpoint: nil,
      access_key_id: "AKIAIOSFODNN7EXAMPLE",
      secret_access_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
      session_token: nil,
      path_style: false
    }

    now = ~U[2013-05-24 00:00:00Z]
    url = S3.presign_url(:get, "test.txt", cfg, now, 86_400)
    query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    assert query["X-Amz-Signature"] ==
             "aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"
  end

  test "public_endpoint with path_style: false uses the custom/CDN domain without prepending bucket" do
    cfg = %{
      @cfg
      | public_endpoint: "https://cdn.example.com",
        path_style: false
    }

    url = S3.presign_url(:get, "ws-1/ab/file-3", cfg, ~U[2026-12-19 00:00:00Z], 300)
    uri = URI.parse(url)

    assert uri.host == "cdn.example.com"
    assert uri.path == "/ws-1/ab/file-3"
  end

  test "rejects path-traversal keys when presigning" do
    assert_raise ArgumentError, ~r/invalid storage key/, fn ->
      S3.presign_url(:get, "../escape/secret", @cfg)
    end
  end
end
