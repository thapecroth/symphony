defmodule SymphonyElixir.AgentDriver.WorkspaceGuard do
  @moduledoc """
  Shared workspace-cwd validation used by every `SymphonyElixir.AgentDriver`
  implementation before it spawns or talks to a coding-agent subprocess.

  Local validation refuses paths that resolve to the workspace root itself
  or escape it via symlinks. Remote (SSH) validation only checks for
  obviously dangerous metacharacters: filesystem-level reasoning happens
  on the worker host and is the operator's responsibility to configure.
  """

  alias SymphonyElixir.{Config, PathSafety}

  @type worker_host :: String.t() | nil

  @spec validate(Path.t(), worker_host()) ::
          {:ok, Path.t()}
          | {:error, {:invalid_workspace_cwd, atom(), term()} | {:invalid_workspace_cwd, atom(), term(), term()}}
  def validate(workspace, nil) when is_binary(workspace) do
    expanded_workspace = Path.expand(workspace)
    expanded_root = Path.expand(Config.settings!().workspace.root)
    expanded_root_prefix = expanded_root <> "/"

    with {:ok, canonical_workspace} <- PathSafety.canonicalize(expanded_workspace),
         {:ok, canonical_root} <- PathSafety.canonicalize(expanded_root) do
      canonical_root_prefix = canonical_root <> "/"

      cond do
        canonical_workspace == canonical_root ->
          {:error, {:invalid_workspace_cwd, :workspace_root, canonical_workspace}}

        String.starts_with?(canonical_workspace <> "/", canonical_root_prefix) ->
          {:ok, canonical_workspace}

        String.starts_with?(expanded_workspace <> "/", expanded_root_prefix) ->
          {:error, {:invalid_workspace_cwd, :symlink_escape, expanded_workspace, canonical_root}}

        true ->
          {:error, {:invalid_workspace_cwd, :outside_workspace_root, canonical_workspace, canonical_root}}
      end
    else
      {:error, {:path_canonicalize_failed, path, reason}} ->
        {:error, {:invalid_workspace_cwd, :path_unreadable, path, reason}}
    end
  end

  def validate(workspace, worker_host) when is_binary(workspace) and is_binary(worker_host) do
    cond do
      String.trim(workspace) == "" ->
        {:error, {:invalid_workspace_cwd, :empty_remote_workspace, worker_host}}

      String.contains?(workspace, ["\n", "\r", <<0>>]) ->
        {:error, {:invalid_workspace_cwd, :invalid_remote_workspace, worker_host, workspace}}

      true ->
        {:ok, workspace}
    end
  end
end
