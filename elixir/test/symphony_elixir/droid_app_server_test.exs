defmodule SymphonyElixir.DroidAppServerTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Droid.AppServer
  alias SymphonyElixir.Linear.Issue

  defp setup_workspace(name) do
    test_root =
      Path.join(System.tmp_dir!(), "symphony-droid-#{name}-#{System.unique_integer([:positive])}")

    workspace_root = Path.join(test_root, "workspaces")
    workspace = Path.join(workspace_root, "T-1")
    File.mkdir_p!(workspace)

    {test_root, workspace_root, workspace}
  end

  defp fake_droid_binary(test_root, body) do
    path = Path.join(test_root, "fake-droid")
    File.write!(path, body)
    File.chmod!(path, 0o755)
    path
  end

  defp issue_fixture do
    %Issue{
      id: "issue-droid-1",
      identifier: "T-1",
      title: "Drive a droid turn",
      description: "Smoke test the droid driver",
      state: "In Progress",
      url: "https://example.org/issues/T-1",
      labels: ["backend"]
    }
  end

  describe "start_session/2" do
    test "rejects remote worker hosts" do
      {test_root, workspace_root, workspace} = setup_workspace("remote-rejected")

      try do
        write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)

        assert {:error, {:droid_remote_unsupported, "worker-1"}} =
                 AppServer.start_session(workspace, worker_host: "worker-1")
      after
        File.rm_rf(test_root)
      end
    end

    test "validates the workspace cwd against the configured root" do
      {test_root, workspace_root, _ws} = setup_workspace("invalid-cwd")
      outside = Path.join(test_root, "outside")
      File.mkdir_p!(outside)

      try do
        write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)

        assert {:error, {:invalid_workspace_cwd, :outside_workspace_root, _, _}} =
                 AppServer.start_session(outside)
      after
        File.rm_rf(test_root)
      end
    end

    test "returns a session struct with state pid for valid workspaces" do
      {test_root, workspace_root, workspace} = setup_workspace("valid")

      try do
        write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)

        assert {:ok, session} = AppServer.start_session(workspace)
        assert is_pid(session.state)
        assert session.workspace == Path.expand(workspace)
        assert is_nil(session.worker_host)

        :ok = AppServer.stop_session(session)
      after
        File.rm_rf(test_root)
      end
    end
  end

  describe "run_turn/4 — happy path (single turn)" do
    test "spawns droid, parses stream-json, returns turn result, and emits events" do
      {test_root, workspace_root, workspace} = setup_workspace("happy")

      droid =
        fake_droid_binary(test_root, """
        #!/bin/sh
        printf '%s\\n' '{"type":"system","subtype":"init","session_id":"droid-sess-1","cwd":"."}'
        printf '%s\\n' '{"type":"message","role":"assistant","text":"thinking..."}'
        printf '%s\\n' '{"type":"completion","finalText":"done","numTurns":1,"durationMs":42}'
        """)

      try do
        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_driver: "droid",
          droid_command: droid
        )

        {:ok, session} = AppServer.start_session(workspace)
        test_pid = self()

        on_message = fn message -> send(test_pid, {:droid_event, message.event, message}) end

        try do
          assert {:ok, result} =
                   AppServer.run_turn(session, "do the thing", issue_fixture(), on_message: on_message)

          assert result.thread_id == "droid-sess-1"
          assert result.turn_id == "turn-1"
          assert result.session_id == "droid-sess-1-turn-1"
          assert result.result["finalText"] == "done"

          assert_receive {:droid_event, :notification, %{payload: %{"type" => "system"}}}, 500
          assert_receive {:droid_event, :notification, %{payload: %{"type" => "message"}}}, 500
          assert_receive {:droid_event, :session_started, %{session_id: "droid-sess-1-turn-1"}}, 500
          assert_receive {:droid_event, :turn_completed, %{session_id: "droid-sess-1-turn-1"}}, 500
        after
          AppServer.stop_session(session)
        end
      after
        File.rm_rf(test_root)
      end
    end
  end

  describe "run_turn/4 — continuation reuses droid session id" do
    test "second turn invokes droid with -s <session-id>" do
      {test_root, workspace_root, workspace} = setup_workspace("continuation")
      args_log = Path.join(test_root, "droid-args.log")

      droid =
        fake_droid_binary(test_root, """
        #!/bin/sh
        printf '%s\\n' "$@" >> #{args_log}
        printf '%s\\n' '{"type":"system","subtype":"init","session_id":"droid-sess-1","cwd":"."}'
        printf '%s\\n' '{"type":"completion","finalText":"ok","numTurns":1}'
        """)

      try do
        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_driver: "droid",
          droid_command: droid
        )

        {:ok, session} = AppServer.start_session(workspace)

        try do
          assert {:ok, _} = AppServer.run_turn(session, "first prompt", issue_fixture())
          assert {:ok, %{turn_id: "turn-2"}} = AppServer.run_turn(session, "second prompt", issue_fixture())

          captured = File.read!(args_log)
          # The shell strips the surrounding single quotes, so the captured args
          # contain the bare flag and value on consecutive lines.
          assert captured =~ ~r/-s\ndroid-sess-1\b/
        after
          AppServer.stop_session(session)
        end
      after
        File.rm_rf(test_root)
      end
    end
  end

  describe "run_turn/4 — failure modes" do
    test "subprocess that exits without completion yields turn_failed" do
      {test_root, workspace_root, workspace} = setup_workspace("no-completion")

      droid =
        fake_droid_binary(test_root, """
        #!/bin/sh
        printf '%s\\n' '{"type":"system","subtype":"init","session_id":"droid-sess-x","cwd":"."}'
        exit 0
        """)

      try do
        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_driver: "droid",
          droid_command: droid
        )

        {:ok, session} = AppServer.start_session(workspace)
        test_pid = self()
        on_message = fn message -> send(test_pid, {:droid_event, message.event, message}) end

        try do
          assert {:error, {:droid_no_completion, "droid-sess-x"}} =
                   AppServer.run_turn(session, "anything", issue_fixture(), on_message: on_message)

          assert_receive {:droid_event, :turn_failed, %{reason: {:droid_no_completion, _}}}, 500
        after
          AppServer.stop_session(session)
        end
      after
        File.rm_rf(test_root)
      end
    end

    test "subprocess that exits without init yields droid_no_init" do
      {test_root, workspace_root, workspace} = setup_workspace("no-init")

      droid =
        fake_droid_binary(test_root, """
        #!/bin/sh
        exit 0
        """)

      try do
        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_driver: "droid",
          droid_command: droid
        )

        {:ok, session} = AppServer.start_session(workspace)

        try do
          assert {:error, {:droid_no_init, nil}} =
                   AppServer.run_turn(session, "anything", issue_fixture())
        after
          AppServer.stop_session(session)
        end
      after
        File.rm_rf(test_root)
      end
    end

    test "subprocess that exits with non-zero status yields port_exit" do
      {test_root, workspace_root, workspace} = setup_workspace("nonzero-exit")

      droid =
        fake_droid_binary(test_root, """
        #!/bin/sh
        echo 'boom' >&2
        exit 7
        """)

      try do
        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_driver: "droid",
          droid_command: droid
        )

        {:ok, session} = AppServer.start_session(workspace)

        try do
          assert {:error, {:port_exit, 7}} = AppServer.run_turn(session, "anything", issue_fixture())
        after
          AppServer.stop_session(session)
        end
      after
        File.rm_rf(test_root)
      end
    end

    test "malformed JSON line emits a malformed event but does not crash the turn" do
      {test_root, workspace_root, workspace} = setup_workspace("malformed")

      droid =
        fake_droid_binary(test_root, """
        #!/bin/sh
        printf '%s\\n' 'not json'
        printf '%s\\n' '{"type":"system","subtype":"init","session_id":"droid-sess-mf"}'
        printf '%s\\n' '{"type":"completion","finalText":"ok"}'
        """)

      try do
        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_driver: "droid",
          droid_command: droid
        )

        {:ok, session} = AppServer.start_session(workspace)
        test_pid = self()
        on_message = fn message -> send(test_pid, {:droid_event, message.event, message}) end

        try do
          assert {:ok, %{thread_id: "droid-sess-mf"}} =
                   AppServer.run_turn(session, "x", issue_fixture(), on_message: on_message)

          assert_receive {:droid_event, :malformed, %{payload: "not json"}}, 500
        after
          AppServer.stop_session(session)
        end
      after
        File.rm_rf(test_root)
      end
    end

    test "non-typed JSON object is emitted as :other_message" do
      {test_root, workspace_root, workspace} = setup_workspace("other-msg")

      droid =
        fake_droid_binary(test_root, """
        #!/bin/sh
        printf '%s\\n' '{"system":"weird"}'
        printf '%s\\n' '{"type":"system","subtype":"init","session_id":"droid-sess-om"}'
        printf '%s\\n' '{"type":"completion","finalText":"ok"}'
        """)

      try do
        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          agent_driver: "droid",
          droid_command: droid
        )

        {:ok, session} = AppServer.start_session(workspace)
        test_pid = self()
        on_message = fn message -> send(test_pid, {:droid_event, message.event, message}) end

        try do
          assert {:ok, _} = AppServer.run_turn(session, "x", issue_fixture(), on_message: on_message)
          assert_receive {:droid_event, :other_message, _}, 500
        after
          AppServer.stop_session(session)
        end
      after
        File.rm_rf(test_root)
      end
    end
  end

  describe "stop_session/1" do
    test "is idempotent when the agent process is already gone" do
      {test_root, workspace_root, workspace} = setup_workspace("idempotent-stop")

      try do
        write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)

        {:ok, session} = AppServer.start_session(workspace)
        assert :ok = AppServer.stop_session(session)
        assert :ok = AppServer.stop_session(session)
      after
        File.rm_rf(test_root)
      end
    end
  end
end
