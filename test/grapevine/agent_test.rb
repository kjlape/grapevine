# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "logger"

# Integration regression: a status socket path the agent must never touch
# (regular file, symlink) must degrade to "status unavailable" logging —
# never crash tunnel startup. The tunnel keeps running without status.
class AgentTest < ActiveSupport::TestCase
  setup do
    @dir = File.join(Dir.tmpdir, "grapevine-agent-test-#{Process.pid}-#{Random.rand(1 << 30)}")
    FileUtils.mkdir_p(@dir)
    FileUtils.chmod(0o700, @dir)
    @path = File.join(@dir, "status.sock")
    @logs = StringIO.new
    @logger = Logger.new(@logs)
  end

  teardown do
    FileUtils.rm_rf(@dir)
  end

  def agent(status_path: @path)
    Grapevine::Agent.new(
      receiver_url: "http://127.0.0.1:1",
      token: "test-token",
      hooks: {},
      logger: @logger,
      status_path: status_path
    )
  end

  test "unsafe status path logs status unavailable and the tunnel keeps starting" do
    File.write(@path, "precious regular file")

    a = agent
    # Must not raise: startup continues instead of crashing the tunnel.
    a.start_status_server

    assert @logs.string.include?("status unavailable"),
           "operator was not warned that status is unobservable: #{@logs.string.inspect}"
    assert @logs.string.include?("regular file") || @logs.string.include?("file"),
           "warning does not explain the unsafe path: #{@logs.string.inspect}"
    assert File.file?(@path), "the regular file at the status path was removed"
    assert_nil a.instance_variable_get(:@status_server), "no server should be installed"
  ensure
    a&.stop_status_server
  end

  test "in-use status socket logs status unavailable and the tunnel keeps starting" do
    server = Grapevine::Status::Server.new(lifecycle: Grapevine::Lifecycle.new, path: @path).start
    a = agent
    a.start_status_server

    assert @logs.string.include?("status unavailable"),
           "operator was not warned that status is in use: #{@logs.string.inspect}"
    assert File.socket?(@path), "the live owner's socket was disturbed"
  ensure
    a&.stop_status_server
    server&.stop
  end
end
