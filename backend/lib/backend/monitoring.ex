defmodule Backend.Monitoring do
  @moduledoc """
  What whoever hosts Draftet sees of it: logs (always), metrics (`Backend.Monitoring.Metrics`,
  with `METRICS_TOKEN`) and traces (with `OTEL_EXPORTER_OTLP_ENDPOINT`).

  All three are about the server, not about what people do with it, but for the totals of
  `Backend.Monitoring.Product`: no page, row or message
  content, no arguments or results, and nothing an app's own code throws. An app failing because
  of its code is its author's concern; failing because of the server (`function_failure/3`) is
  logged.

  `Backend.Monitoring.Handlers` turns the `:telemetry` events of the libraries and of the backend
  into logs and spans.
  """

  require Logger
  require OpenTelemetry.Tracer, as: Tracer

  # As shown with each line (`config.exs`, `runtime.exs`).
  @metadata [:request_id, :workspace_id, :user_id, :job, :app_id, :app_function]

  @doc """
  Starts the work of one request, job or the like in this process: `request_id` for its log
  lines, nothing left of what the process did before.
  """
  def begin(request_id \\ new_id(), metadata \\ []) do
    clear()
    Logger.metadata([request_id: request_id] ++ metadata)
    request_id
  end

  @doc "Forgets who and what this process worked for, but not its request."
  def clear do
    Logger.metadata(for key <- @metadata, key != :request_id, do: {key, nil})
  end

  @doc "Who the work at hand is for."
  def identify(%{id: user_id, workspace_id: workspace_id}),
    do: Logger.metadata(user_id: user_id, workspace_id: workspace_id)

  @doc "The id of the work at hand, as in its log lines, or `nil`."
  def request_id, do: Logger.metadata()[:request_id]

  def new_id, do: Base.encode16(:crypto.strong_rand_bytes(10), case: :lower)

  @doc "`fun` for another process, with this one's log metadata and trace."
  def carry(fun) when is_function(fun, 0) do
    metadata = Keyword.take(Logger.metadata(), @metadata)
    context = OpenTelemetry.Ctx.get_current()

    fn ->
      Logger.metadata(metadata)
      OpenTelemetry.Ctx.attach(context)
      fun.()
    end
  end

  @doc """
  Runs `fun` in a span. A raise or exit marks it failed, by its kind only: messages may hold
  content.
  """
  def span(name, attributes \\ %{}, fun) when is_function(fun, 0) do
    Tracer.with_span name, %{attributes: attributes} do
      try do
        fun.()
      catch
        kind, reason ->
          Tracer.set_status(:error, error_name(kind, reason))
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end
  end

  @doc "Runs a step of a background job; its failure is logged, then left to the job's retries."
  def job(name, fun) when is_function(fun, 0) do
    begin(new_id(), job: name)

    span("job #{name}", fn ->
      try do
        fun.()
      catch
        kind, reason ->
          Logger.error("job failed: " <> Exception.format(kind, reason, __STACKTRACE__))
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end)
  after
    Logger.metadata(for key <- @metadata, do: {key, nil})
  end

  @doc """
  An app's function couldn't run, or not to its end, for a reason that isn't its code's: its
  author can't do anything about it.
  """
  def function_failure(reason, metadata, detail \\ nil) when is_atom(reason) do
    :telemetry.execute([:backend, :functions, :failure], %{count: 1}, %{reason: reason})
    Tracer.set_status(:error, Atom.to_string(reason))
    detail = if detail, do: ": #{inspect(detail)}", else: ""
    Logger.error("app function failed on our side, #{reason}#{detail}", metadata)
  end

  @doc """
  An error and where it was raised, without its message or any arguments: those of a refused
  edit hold what was edited.
  """
  def describe(error, stacktrace) do
    name =
      case error do
        %KeyError{key: key} when is_atom(key) or is_binary(key) -> "KeyError (#{inspect(key)})"
        error -> error_name(:error, error)
      end

    stacktrace =
      Enum.map(stacktrace, fn
        {module, function, arguments, location} when is_list(arguments) ->
          {module, function, length(arguments), location}

        entry ->
          entry
      end)

    name <> "\n" <> Exception.format_stacktrace(stacktrace)
  end

  defp error_name(:error, %module{}), do: inspect(module)
  defp error_name(:error, reason) when is_atom(reason), do: inspect(reason)
  defp error_name(kind, _reason), do: to_string(kind)
end
