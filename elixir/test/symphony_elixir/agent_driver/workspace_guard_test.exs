defmodule SymphonyElixir.AgentDriver.WorkspaceGuardTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentDriver.WorkspaceGuard

  describe "validate/2 — local (no worker host)" do
    setup do
      test_root =
        Path.join(System.tmp_dir!(), "symphony-workspace-guard-#{System.unique_integer([:positive])}")

      workspace_root = Path.join(test_root, "workspaces")
      File.mkdir_p!(workspace_root)

      write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)

      on_exit(fn -> File.rm_rf(test_root) end)

      {:ok, test_root: test_root, workspace_root: workspace_root}
    end

    test "accepts a valid workspace under the configured root", %{workspace_root: root} do
      workspace = Path.join(root, "GOOD-1")
      File.mkdir_p!(workspace)

      assert {:ok, canonical} = WorkspaceGuard.validate(workspace, nil)
      assert canonical == Path.expand(workspace)
    end

    test "surfaces a path-unreadable error when canonicalization fails", %{test_root: test_root} do
      # `lstat` of a path that descends through a regular file returns :enotdir,
      # which `PathSafety.canonicalize/1` propagates as path_canonicalize_failed.
      file_path = Path.join(test_root, "blocking-file")
      File.write!(file_path, "")
      bad_workspace = Path.join(file_path, "underneath")

      assert {:error, {:invalid_workspace_cwd, :path_unreadable, _bad, :enotdir}} =
               WorkspaceGuard.validate(bad_workspace, nil)
    end
  end

  describe "validate/2 — remote (worker host)" do
    test "accepts a non-empty workspace string" do
      assert {:ok, "/remote/path"} = WorkspaceGuard.validate("/remote/path", "worker-1")
    end

    test "rejects an empty remote workspace" do
      assert {:error, {:invalid_workspace_cwd, :empty_remote_workspace, "worker-1"}} =
               WorkspaceGuard.validate("   ", "worker-1")
    end

    test "rejects a remote workspace containing newlines" do
      assert {:error, {:invalid_workspace_cwd, :invalid_remote_workspace, "worker-1", _}} =
               WorkspaceGuard.validate("/path\nwith-newline", "worker-1")
    end

    test "rejects a remote workspace containing a null byte" do
      assert {:error, {:invalid_workspace_cwd, :invalid_remote_workspace, "worker-1", _}} =
               WorkspaceGuard.validate("/path\0nul", "worker-1")
    end
  end
end
