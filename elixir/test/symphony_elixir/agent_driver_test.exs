defmodule SymphonyElixir.AgentDriverTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentDriver
  alias SymphonyElixir.Config.Schema

  describe "default_name/0" do
    test "returns codex" do
      assert AgentDriver.default_name() == "codex"
    end
  end

  describe "known_names/0" do
    test "includes the built-in drivers" do
      names = AgentDriver.known_names()
      assert "codex" in names
      assert "droid" in names
    end
  end

  describe "resolve/1 — droid" do
    test "resolves droid to Droid.AppServer" do
      assert {:ok, SymphonyElixir.Droid.AppServer} = AgentDriver.resolve("droid")
    end
  end

  describe "resolve/1" do
    test "resolves codex to Codex.AppServer" do
      assert {:ok, SymphonyElixir.Codex.AppServer} = AgentDriver.resolve("codex")
    end

    test "resolves nil to the default driver" do
      assert {:ok, SymphonyElixir.Codex.AppServer} = AgentDriver.resolve(nil)
    end

    test "normalizes case and whitespace" do
      assert {:ok, SymphonyElixir.Codex.AppServer} = AgentDriver.resolve("  CODEX  ")
    end

    test "returns an error tuple for unknown driver names" do
      assert {:error, {:unknown_agent_driver, "nope"}} = AgentDriver.resolve("nope")
    end
  end

  describe "resolve!/1" do
    test "raises ArgumentError for unknown drivers" do
      assert_raise ArgumentError, ~r/Unknown agent driver "nope"/, fn ->
        AgentDriver.resolve!("nope")
      end
    end

    test "returns the module for known drivers" do
      assert AgentDriver.resolve!("codex") == SymphonyElixir.Codex.AppServer
    end
  end

  describe "registry override (test extension hook)" do
    test "honors :agent_driver_registry application env" do
      previous = Application.get_env(:symphony_elixir, :agent_driver_registry)

      Application.put_env(:symphony_elixir, :agent_driver_registry, %{
        "codex" => SymphonyElixir.Codex.AppServer,
        "fake" => __MODULE__.FakeDriver
      })

      try do
        assert "fake" in AgentDriver.known_names()
        assert {:ok, __MODULE__.FakeDriver} = AgentDriver.resolve("fake")
      after
        if is_nil(previous) do
          Application.delete_env(:symphony_elixir, :agent_driver_registry)
        else
          Application.put_env(:symphony_elixir, :agent_driver_registry, previous)
        end
      end
    end
  end

  describe "Schema.normalize_agent_driver/1" do
    test "returns the default driver name when given nil" do
      assert Schema.normalize_agent_driver(nil) == "codex"
    end

    test "downcases and trims string values" do
      assert Schema.normalize_agent_driver("  CODEX  ") == "codex"
    end
  end

  describe "config schema validation" do
    test "defaults agent.driver to codex" do
      write_workflow_file!(Workflow.workflow_file_path())
      assert Config.settings!().agent.driver == "codex"
    end

    test "accepts an explicitly configured codex driver" do
      write_workflow_file!(Workflow.workflow_file_path(), agent_driver: "codex")
      assert Config.settings!().agent.driver == "codex"
    end

    test "rejects unknown driver names" do
      write_workflow_file!(Workflow.workflow_file_path(), agent_driver: "totally-fake")

      assert_raise ArgumentError, ~r/driver/, fn -> Config.settings!() end
    end
  end

  defmodule FakeDriver do
    @moduledoc false
    @behaviour SymphonyElixir.AgentDriver

    @impl true
    def start_session(_workspace, _opts), do: {:ok, %{}}

    @impl true
    def run_turn(_session, _prompt, _issue, _opts) do
      {:ok, %{result: %{}, session_id: "fake", thread_id: "fake", turn_id: "fake"}}
    end

    @impl true
    def stop_session(_session), do: :ok
  end
end
