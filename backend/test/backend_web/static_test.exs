defmodule BackendWeb.StaticTest do
  use BackendWeb.ConnCase, async: true

  setup do
    dir = Application.app_dir(:backend, "priv/static/assets")
    File.mkdir_p!(dir)
    name = "static_test_#{System.unique_integer([:positive])}"
    # As Vite names them, and one without a hash.
    hashed = "#{name}-Gulzks_0.wasm"
    plain = "#{name}.js"
    paths = for file <- [hashed, hashed <> ".gz", plain], do: Path.join(dir, file)
    on_exit(fn -> Enum.each(paths, &File.rm/1) end)

    File.write!(Path.join(dir, hashed), "wasm")
    File.write!(Path.join(dir, hashed <> ".gz"), :zlib.gzip("wasm"))
    File.write!(Path.join(dir, plain), "js")
    %{hashed: "/assets/#{hashed}", plain: "/assets/#{plain}"}
  end

  test "built assets are sent compressed and kept by browsers", %{conn: conn, hashed: path} do
    zipped = conn |> put_req_header("accept-encoding", "gzip, br") |> get(path)
    assert :zlib.gunzip(response(zipped, 200)) == "wasm"
    assert get_resp_header(zipped, "content-encoding") == ["gzip"]
    assert get_resp_header(zipped, "content-type") == ["application/wasm"]
    assert get_resp_header(zipped, "vary") == ["Accept-Encoding"]
    assert get_resp_header(zipped, "cache-control") == ["public, max-age=31536000, immutable"]

    unzipped = get(conn, path)
    assert response(unzipped, 200) == "wasm"
    assert get_resp_header(unzipped, "content-encoding") == []
  end

  test "files without a hash in their name are asked for again", %{conn: conn, plain: path} do
    assert conn |> get(path) |> get_resp_header("cache-control") == ["public"]
    assert conn |> get("/robots.txt") |> get_resp_header("cache-control") == ["public"]
  end
end
