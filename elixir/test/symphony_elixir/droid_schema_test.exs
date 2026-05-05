defmodule SymphonyElixir.DroidSchemaTest do
  use SymphonyElixir.TestSupport

  describe "default droid settings" do
    test "uses default command, auto_level high, output stream-json" do
      write_workflow_file!(Workflow.workflow_file_path())
      droid = Config.settings!().droid

      assert droid.command == "droid exec"
      assert droid.auto_level == "high"
      assert droid.output_format == "stream-json"
      assert droid.skip_permissions_unsafe == false
      assert is_nil(droid.model)
      assert is_nil(droid.reasoning_effort)
      assert droid.turn_timeout_ms == 3_600_000
      assert droid.read_timeout_ms == 5_000
      assert droid.stall_timeout_ms == 300_000
    end
  end

  describe "explicit droid configuration" do
    test "honors all configurable fields" do
      write_workflow_file!(Workflow.workflow_file_path(),
        droid_command: "droid exec --foo",
        droid_auto_level: "medium",
        droid_skip_permissions_unsafe: true,
        droid_output_format: "stream-jsonrpc",
        droid_model: "custom-model",
        droid_reasoning_effort: "high",
        droid_turn_timeout_ms: 1_000,
        droid_read_timeout_ms: 2_000,
        droid_stall_timeout_ms: 0
      )

      droid = Config.settings!().droid

      assert droid.command == "droid exec --foo"
      assert droid.auto_level == "medium"
      assert droid.skip_permissions_unsafe == true
      assert droid.output_format == "stream-jsonrpc"
      assert droid.model == "custom-model"
      assert droid.reasoning_effort == "high"
      assert droid.turn_timeout_ms == 1_000
      assert droid.read_timeout_ms == 2_000
      assert droid.stall_timeout_ms == 0
    end
  end

  describe "validation" do
    test "rejects unknown auto_level" do
      write_workflow_file!(Workflow.workflow_file_path(), droid_auto_level: "ludicrous")
      assert_raise ArgumentError, ~r/auto_level/, fn -> Config.settings!() end
    end

    test "rejects unknown output_format" do
      write_workflow_file!(Workflow.workflow_file_path(), droid_output_format: "yaml")
      assert_raise ArgumentError, ~r/output_format/, fn -> Config.settings!() end
    end

    test "rejects unknown reasoning_effort" do
      write_workflow_file!(Workflow.workflow_file_path(), droid_reasoning_effort: "xhigh")
      assert_raise ArgumentError, ~r/reasoning_effort/, fn -> Config.settings!() end
    end

    test "rejects non-positive turn_timeout_ms" do
      write_workflow_file!(Workflow.workflow_file_path(), droid_turn_timeout_ms: 0)
      assert_raise ArgumentError, ~r/turn_timeout_ms/, fn -> Config.settings!() end
    end

    test "rejects non-positive read_timeout_ms" do
      write_workflow_file!(Workflow.workflow_file_path(), droid_read_timeout_ms: 0)
      assert_raise ArgumentError, ~r/read_timeout_ms/, fn -> Config.settings!() end
    end

    test "rejects negative stall_timeout_ms" do
      write_workflow_file!(Workflow.workflow_file_path(), droid_stall_timeout_ms: -1)
      assert_raise ArgumentError, ~r/stall_timeout_ms/, fn -> Config.settings!() end
    end
  end
end
