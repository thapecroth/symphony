defmodule SymphonyElixir.Droid.AppServer do
  @moduledoc """
  `SymphonyElixir.AgentDriver` implementation for Factory.ai's `droid` CLI
  in headless `droid exec` mode.

  Approach: spawn one `droid exec --output-format stream-json` subprocess
  per turn. Cross-turn continuation is achieved by reusing the droid
  session id (extracted from the first turn's `system/init` event) via
  the `-s` flag on subsequent turns. Per-session state (the droid session
  id and a turn counter) lives in an `Agent` process started by
  `start_session/2` and stopped by `stop_session/1`.

  Limitations vs `SymphonyElixir.Codex.AppServer`:

  - No equivalent to Codex's `thread_sandbox` / `turn_sandbox_policy`
    (droid only takes `--cwd`). Stronger isolation requires OS-level
    containerization or running on dedicated SSH worker hosts.
  - No client-side tool injection. The `linear_graphql` extension that
    Symphony serves to Codex sessions is unavailable here. Configure
    Linear's official MCP server via `droid mcp add` if a workflow needs
    Linear access from inside the agent.
  - Local execution only. Remote SSH worker hosts are not supported by
    this driver yet; configuring `worker.ssh_hosts` while using the droid
    driver will fail at session-start time.

  Event mapping:

  - `{"type":"system","subtype":"init",...}` -> `:session_started`
  - `{"type":"message",...}` -> `:notification`
  - `{"type":"tool_call",...}` -> `:notification`
  - `{"type":"tool_result",...}` -> `:notification`
  - `{"type":"completion",...}` -> `:turn_completed`
  - subprocess exit before completion -> `:turn_failed` / `:turn_ended_with_error`
  - turn timeout (`droid.turn_timeout_ms`) -> `:turn_failed`
  - malformed JSON line -> `:malformed`
  """

  @behaviour SymphonyElixir.AgentDriver

  require Logger
  alias SymphonyElixir.{AgentDriver.WorkspaceGuard, Config}

  @port_line_bytes 1_048_576

  @type session :: %{
          state: pid(),
          workspace: Path.t(),
          worker_host: String.t() | nil
        }

  @impl SymphonyElixir.AgentDriver
  @spec start_session(Path.t(), keyword()) :: {:ok, session()} | {:error, term()}
  def start_session(workspace, opts \\ []) do
    case Keyword.get(opts, :worker_host) do
      host when is_binary(host) -> {:error, {:droid_remote_unsupported, host}}
      _ -> start_local_session(workspace)
    end
  end

  defp start_local_session(workspace) do
    with {:ok, expanded_workspace} <- WorkspaceGuard.validate(workspace, nil) do
      {:ok, state_pid} = Agent.start_link(fn -> %{droid_session_id: nil, turn_counter: 0} end)
      {:ok, %{state: state_pid, workspace: expanded_workspace, worker_host: nil}}
    end
  end

  @impl SymphonyElixir.AgentDriver
  @spec run_turn(session(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run_turn(%{state: state, workspace: workspace}, prompt, issue, opts \\ []) do
    on_message = Keyword.get(opts, :on_message, &default_on_message/1)

    {turn_number, prior_session_id} =
      Agent.get_and_update(state, fn s ->
        next = s.turn_counter + 1
        {{next, s.droid_session_id}, %{s | turn_counter: next}}
      end)

    case execute_turn(workspace, prompt, prior_session_id, on_message, issue) do
      {:ok, %{droid_session_id: droid_session_id, completion: completion}} ->
        Agent.update(state, &Map.put(&1, :droid_session_id, droid_session_id))
        finalize_success(droid_session_id, turn_number, completion, issue, on_message)

      {:error, reason} ->
        emit_message(on_message, :turn_failed, %{reason: reason}, %{worker_host: nil})
        Logger.warning("Droid turn failed for #{issue_context(issue)}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @impl SymphonyElixir.AgentDriver
  @spec stop_session(session()) :: :ok
  def stop_session(%{state: pid}) when is_pid(pid) do
    if Process.alive?(pid), do: Agent.stop(pid, :normal)
    :ok
  end

  defp finalize_success(droid_session_id, turn_number, completion, issue, on_message) do
    thread_id = droid_session_id
    turn_id = "turn-#{turn_number}"
    session_id = "#{thread_id}-#{turn_id}"

    metadata = %{worker_host: nil}

    emit_message(
      on_message,
      :session_started,
      %{session_id: session_id, thread_id: thread_id, turn_id: turn_id},
      metadata
    )

    emit_message(
      on_message,
      :turn_completed,
      %{session_id: session_id, payload: completion, details: completion},
      metadata
    )

    Logger.info("Droid turn completed for #{issue_context(issue)} session_id=#{session_id} turn=#{turn_number}")

    {:ok,
     %{
       result: completion,
       session_id: session_id,
       thread_id: thread_id,
       turn_id: turn_id
     }}
  end

  defp execute_turn(workspace, prompt, prior_session_id, on_message, issue) do
    prompt_path = write_prompt_file(prompt)

    try do
      command = build_command(workspace, prompt_path, prior_session_id)

      with {:ok, port} <- start_port(workspace, command) do
        try do
          consume_stream(port, on_message, issue)
        after
          stop_port(port)
        end
      end
    after
      _ = File.rm(prompt_path)
    end
  end

  defp write_prompt_file(prompt) do
    path =
      Path.join(
        System.tmp_dir!(),
        "symphony-droid-prompt-#{System.unique_integer([:positive, :monotonic])}.txt"
      )

    File.write!(path, prompt)
    path
  end

  defp build_command(workspace, prompt_path, prior_session_id) do
    droid = Config.settings!().droid

    [
      droid.command,
      "--output-format #{droid.output_format}",
      "--cwd #{shell_escape(workspace)}",
      "--auto #{droid.auto_level}",
      droid.skip_permissions_unsafe && "--skip-permissions-unsafe",
      droid.model && "-m #{shell_escape(droid.model)}",
      droid.reasoning_effort && "-r #{droid.reasoning_effort}",
      prior_session_id && "-s #{shell_escape(prior_session_id)}",
      "-f #{shell_escape(prompt_path)}"
    ]
    |> Enum.reject(&(&1 in [nil, false, ""]))
    |> Enum.join(" ")
  end

  defp start_port(workspace, command) do
    executable = System.find_executable("bash")

    if is_nil(executable) do
      {:error, :bash_not_found}
    else
      port =
        Port.open(
          {:spawn_executable, String.to_charlist(executable)},
          [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            args: [~c"-lc", String.to_charlist(command)],
            cd: String.to_charlist(workspace),
            line: @port_line_bytes
          ]
        )

      {:ok, port}
    end
  end

  defp stop_port(port) when is_port(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  end

  defp consume_stream(port, on_message, issue) do
    timeout_ms = Config.settings!().droid.turn_timeout_ms

    receive_loop(port, on_message, issue, timeout_ms, "", %{
      droid_session_id: nil,
      completion: nil
    })
  end

  defp receive_loop(port, on_message, issue, timeout_ms, pending_line, acc) do
    receive do
      {^port, {:data, {:eol, chunk}}} ->
        line = pending_line <> to_string(chunk)
        handle_line(port, on_message, issue, timeout_ms, line, acc)

      {^port, {:data, {:noeol, chunk}}} ->
        receive_loop(port, on_message, issue, timeout_ms, pending_line <> to_string(chunk), acc)

      {^port, {:exit_status, 0}} ->
        case acc do
          %{completion: %{} = completion, droid_session_id: id} when is_binary(id) ->
            {:ok, %{droid_session_id: id, completion: completion}}

          %{droid_session_id: nil} ->
            {:error, {:droid_no_init, nil}}

          %{completion: nil} ->
            {:error, {:droid_no_completion, acc.droid_session_id}}
        end

      {^port, {:exit_status, status}} ->
        {:error, {:port_exit, status}}
    after
      timeout_ms ->
        {:error, :turn_timeout}
    end
  end

  defp handle_line(port, on_message, issue, timeout_ms, line, acc) do
    case Jason.decode(line) do
      {:ok, %{"type" => "system", "subtype" => "init"} = payload} ->
        droid_session_id = Map.get(payload, "session_id") || Map.get(payload, "sessionId")

        emit_message(
          on_message,
          :notification,
          %{payload: payload, raw: line},
          %{worker_host: nil}
        )

        receive_loop(port, on_message, issue, timeout_ms, "", %{
          acc
          | droid_session_id: droid_session_id || acc.droid_session_id
        })

      {:ok, %{"type" => "completion"} = payload} ->
        receive_loop(port, on_message, issue, timeout_ms, "", %{acc | completion: payload})

      {:ok, %{"type" => type} = payload} when type in ["message", "tool_call", "tool_result"] ->
        emit_message(
          on_message,
          :notification,
          %{payload: payload, raw: line},
          %{worker_host: nil}
        )

        receive_loop(port, on_message, issue, timeout_ms, "", acc)

      {:ok, payload} ->
        emit_message(
          on_message,
          :other_message,
          %{payload: payload, raw: line},
          %{worker_host: nil}
        )

        receive_loop(port, on_message, issue, timeout_ms, "", acc)

      {:error, _decode_error} ->
        emit_message(
          on_message,
          :malformed,
          %{payload: line, raw: line},
          %{worker_host: nil}
        )

        receive_loop(port, on_message, issue, timeout_ms, "", acc)
    end
  end

  defp emit_message(on_message, event, details, metadata) when is_function(on_message, 1) do
    message =
      metadata
      |> Map.merge(details)
      |> Map.put(:event, event)
      |> Map.put(:timestamp, DateTime.utc_now())

    on_message.(message)
  end

  defp default_on_message(_message), do: :ok

  defp shell_escape(value) when is_binary(value) do
    "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
  end

  defp issue_context(%{id: id, identifier: identifier}) when is_binary(id) do
    "issue_id=#{id} issue_identifier=#{identifier}"
  end

  defp issue_context(_issue), do: "issue_id=unknown"
end
