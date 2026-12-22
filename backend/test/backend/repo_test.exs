defmodule Backend.RepoTest do
  use Backend.DataCase

  alias Backend.Repo

  test "a statement past its time limit raises its message; the limit ends with the call" do
    assert_raise Backend.Tables.TooSlow, "Too slow", fn ->
      Repo.with_statement_timeout(20, "Too slow", fn -> Repo.query!("SELECT pg_sleep(0.5)") end)
    end

    assert %{rows: [[:void]]} =
             Repo.with_statement_timeout(500, "Too slow", fn ->
               Repo.query!("SELECT pg_sleep(0.01)")
             end)

    # Back to the session's limit (none).
    assert %{rows: [["0"]]} = Repo.query!("SHOW statement_timeout")
  end

  test "in a transaction, a stopped statement is undone and the transaction goes on" do
    assert {:ok, [["0"]]} =
             Repo.transaction(fn ->
               assert_raise Backend.Tables.TooSlow, fn ->
                 Repo.with_statement_timeout(20, "Too slow", fn ->
                   Repo.query!("SELECT pg_sleep(0.5)")
                 end)
               end

               Repo.query!("SHOW statement_timeout").rows
             end)
  end
end
