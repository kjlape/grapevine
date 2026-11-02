# frozen_string_literal: true

require "test_helper"
require "json"
require "timeout"

# Slice-03 review regression: SIGTERM/SIGINT must shut the agent down
# gracefully (exit 0). The trap handler may only set a stop flag — calling
# mutex-synchronizing or socket code from trap context raises
# ThreadError ("can't be called from trap context") and killed the agent
# with exit 1 before this fix.
#
# Subprocess hygiene: each agent runs in its OWN process group (pgid =
# pid); only that exact owned pgid is signalled, reaped and verified dead.
# No pattern killing.
class GracefulStopTest < ActiveSupport::TestCase
  DIR = File.join(Dir.tmpdir, "grapevine-graceful-stop-#{Process.pid}")

  def run_agent(signal)
    FileUtils.mkdir_p(DIR)
    port = Random.rand(44200..45199)
    config_path = File.join(DIR, "grapevine-#{signal}.toml")
    socket_path = File.join(DIR, "status-#{signal}.sock")
    File.write(config_path, <<~TOML)
      receiver = "http://127.0.0.1:#{port}"

      [hooks."g"]
      token      = "graceful-stop-secret"
      forward_to = "http://127.0.0.1:#{port + 1}/events"
    TOML
    log_path = File.join(DIR, "agent-#{signal}.log")
    log = File.open(log_path, "w")

    pid = Process.spawn(
      {"GRAPEVINE_STATUS_SOCKET" => socket_path},
      "bin/grapevine", "start", "--config", config_path,
      pgroup: true, out: log, err: log
    )
    log.close

    # Give the agent time to enter its run loop (it redials forever at
    # the unreachable receiver; the trap arrives mid-loop).
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      break if File.read(log_path).include?("redialing")
      sleep 0.1
    end

    # Signal the owned process group only — never a pattern.
    Process.kill(signal, -pid)
    status = nil
    Timeout.timeout(15) { status = Process.wait2(pid)[1] }

    [status, File.read(log_path), socket_path]
  ensure
    if pid && status.nil?
      begin
        Process.kill("KILL", -pid)
        Process.wait(pid)
      rescue Errno::ESRCH, Errno::ECHILD
        nil
      end
    end
    File.delete(config_path) if config_path && File.exist?(config_path)
    File.delete(socket_path) if socket_path && File.socket?(socket_path)
  end

  test "SIGTERM exits 0 gracefully with no ThreadError and cleans up the status socket" do
    status, log, socket_path = run_agent("TERM")

    assert_predicate status, :success?, "agent did not exit 0 on TERM: #{status&.inspect}\nlog:\n#{log}"
    assert_equal 0, status.exitstatus
    refute log.include?("ThreadError"), "trap-context ThreadError in log:\n#{log}"

    # Graceful shutdown unlinks the agent's own status socket.
    refute File.socket?(socket_path), "status socket survived graceful shutdown"
  end

  test "SIGINT exits 0 gracefully with no ThreadError" do
    status, log, = run_agent("INT")

    assert_predicate status, :success?, "agent did not exit 0 on INT: #{status&.inspect}\nlog:\n#{log}"
    assert_equal 0, status.exitstatus
    refute log.include?("ThreadError"), "trap-context ThreadError in log:\n#{log}"
  end
end
