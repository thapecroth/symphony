defmodule SymphonyElixir.AgentDriver do
  @moduledoc """
  Behaviour and registry for pluggable coding-agent drivers.

  A driver implements the orchestration contract `AgentRunner` depends on:
  open a session against a workspace, run one or more turns on that session,
  then stop it. Drivers translate between Symphony's orchestration loop and
  whatever protocol the underlying coding agent speaks (Codex's JSON-RPC
  app-server, etc.).

  Sessions are opaque to `AgentRunner`: a driver may return any term and is
  the only one that interprets it.
  """

  @type session :: term()

  @type turn_result :: %{
          required(:result) => term(),
          required(:session_id) => String.t(),
          required(:thread_id) => String.t(),
          required(:turn_id) => String.t()
        }

  @callback start_session(workspace :: Path.t(), opts :: keyword()) ::
              {:ok, session()} | {:error, term()}

  @callback run_turn(
              session :: session(),
              prompt :: String.t(),
              issue :: map(),
              opts :: keyword()
            ) :: {:ok, turn_result()} | {:error, term()}

  @callback stop_session(session :: session()) :: :ok

  @default_driver "codex"

  @spec default_name() :: String.t()
  def default_name, do: @default_driver

  @spec known_names() :: [String.t()]
  def known_names, do: registry() |> Map.keys() |> Enum.sort()

  @spec resolve(String.t() | nil) :: {:ok, module()} | {:error, {:unknown_agent_driver, String.t()}}
  def resolve(name) do
    normalized = normalize(name)

    case Map.fetch(registry(), normalized) do
      {:ok, module} -> {:ok, module}
      :error -> {:error, {:unknown_agent_driver, normalized}}
    end
  end

  @spec resolve!(String.t() | nil) :: module()
  def resolve!(name) do
    case resolve(name) do
      {:ok, module} ->
        module

      {:error, {:unknown_agent_driver, normalized}} ->
        raise ArgumentError,
              "Unknown agent driver #{inspect(normalized)}. " <>
                "Known drivers: #{Enum.join(known_names(), ", ")}"
    end
  end

  defp registry do
    Application.get_env(:symphony_elixir, :agent_driver_registry, default_registry())
  end

  defp default_registry do
    %{@default_driver => SymphonyElixir.Codex.AppServer}
  end

  defp normalize(nil), do: @default_driver
  defp normalize(name) when is_binary(name), do: name |> String.trim() |> String.downcase()
  defp normalize(name) when is_atom(name), do: name |> Atom.to_string() |> normalize()
end
