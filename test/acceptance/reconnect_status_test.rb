# frozen_string_literal: true

require "test_helper"
require "net/http"
require "webrick"
require "json"
require "timeout"

# Slice-03 acceptance: a real agent process survives a receiver outage —
# it reports the drop on its owner-only status socket, redials with
# bounded backoff and delivers a NEWLY submitted webhook after recovery.
# No pattern killing: every subprocess runs in an owned process group and
# only that exact pgid is signalled, reaped and verified dead. The agent
# must never open an inbound TCP port.
#
# Run with: bin/rails test test/acceptance/reconnect_status_test.rb
class ReconnectStatusTest < ActiveSupport::TestCase
  HOOK = "reconnect-hook"
  SECRET = "reconnect-shared-secret"
  STATUS_SOCKET = File.join(Dir.tmpdir, "grapevine-reconnect-status-#{Process.pid}.sock")

  class << self
    attr_reader :receiver_port, :destination_port, :owned_groups, :owned_pids, :shutdown_errors
    attr_reader :destination_requests, :agent_pid, :agent_log_path

    def ensure_running
      return if @running
      @running = true
      @owned_groups = []
      @owned_pids = []
      @shutdown_errors = []
      @receiver_port = Random.rand(41200..42199)
      @destination_port = Random.rand(42200..43199)
      @destination_requests = []
      @config_path = File.join(Dir.tmpdir, "grapevine-reconnect-#{Process.pid}.toml")
      File.delete(STATUS_SOCKET) if File.exist?(STATUS_SOCKET)

      begin
        File.write(@config_path, <<~TOML)
          receiver = "http://127.0.0.1:#{@receiver_port}"

          [hooks."#{HOOK}"]
          token      = "#{SECRET}"
          forward_to = "http://127.0.0.1:#{@destination_port}/events"
        TOML
        start_destination
        start_receiver
        start_agent
      rescue => e
        shutdown
        raise("reconnect startup failed, owned processes torn down: #{e.class}: #{e.message}")
      end
    end

    def config_path = @config_path

    def note_child(pid)
      @owned_pids << pid
      @owned_groups << -pid
      pid
    end

    def kill_group(pgid, signal = "TERM")
      Process.kill(signal, pgid)
    rescue Errno::ESRCH
      nil
    end

    def start_destination
      log = File.open("log/test-reconnect-destination.log", "w")
      server = WEBrick::HTTPServer.new(Port: @destination_port, Logger: WEBrick::Log.new(log),
        AccessLog: [], StartCallback: -> { @destination_ready = true })
      @destination_requests = []
      server.mount_proc "/" do |req, res|
        @destination_requests << {method: req.request_method, path: req.unparsed_uri, body: req.body.to_s}
        res.status = 201
        res["Content-Type"] = "text/plain"
        res.body = "ack-#{req.body.to_s.bytesize}"
      end
      @destination_server = server
      Thread.new { server.start }
      Timeout.timeout(10) { sleep 0.05 until @destination_ready }
    end

    def start_receiver
      @receiver_log = File.open("log/test-reconnect-receiver.log", "w")
      env = {
        "RAILS_ENV" => "test",
        "PORT" => @receiver_port.to_s,
        "GRAPEVINE_PAIR_TOKEN" => SECRET,
        "GRAPEVINE_HOOKS" => HOOK,
        "GRAPEVINE_DELIVERY_TIMEOUT" => "3",
        "GRAPEVINE_MAX_BODY_BYTES" => "65536",
        "GRAPEVINE_MAX_INFLIGHT" => "8"
      }
      puma_bin = File.expand_path("bin/puma", Rails.root)
      raise("puma binstub missing at #{puma_bin}") unless File.executable?(puma_bin)

      @receiver_pid = note_child(Process.spawn(env, RbConfig.ruby, puma_bin,
        "-e", "test", "-b", "tcp://127.0.0.1:#{@receiver_port}",
        pgroup: true, out: @receiver_log, err: @receiver_log))
      wait_for_port(@receiver_port)
      Timeout.timeout(30) do
        sleep 0.1 until File.read(@receiver_log.path).include?("Listening on")
      end
    end

    def stop_receiver
      kill_group(-@receiver_pid)
      Timeout.timeout(10) { Process.wait(@receiver_pid) }
    rescue Timeout::Error
      kill_group(-@receiver_pid, "KILL")
      @shutdown_errors << "receiver ignored TERM"
    rescue Errno::ECHILD
      nil
    end

    def start_receiver_again
      start_receiver
    end

    def start_agent
      log = File.open("log/test-reconnect-agent.log", "w")
      @agent_log_path = log.path
      @agent_pid = note_child(Process.spawn(
        {"RAILS_ENV" => "test", "GRAPEVINE_STATUS_SOCKET" => STATUS_SOCKET},
        "bin/grapevine", "start", "--config", @config_path,
        pgroup: true, out: log, err: log
      ))
      wait_for_agent_attached
    end

    def wait_for_agent_attached(deadline: 30)
      Timeout.timeout(deadline) do
        sleep 0.2 until File.read(@agent_log_path).include?("tunnel attached")
      end
    rescue Timeout::Error
      kill_group(-@agent_pid)
      raise("agent never attached; log:\n#{File.read(@agent_log_path)}")
    end

    # TERM the owned agent group, reap it, verify the group is dead and
    # that the status socket was cleaned up by the graceful shutdown.
    def stop_agent
      kill_group(-@agent_pid)
      Timeout.timeout(15) { Process.wait(@agent_pid) }
      begin
        Process.kill(0, -@agent_pid)
        @shutdown_errors << "agent group survived TERM"
      rescue Errno::ESRCH
        nil # proven dead
      end
    rescue Errno::ESRCH
      nil
    rescue Errno::ECHILD
      nil
    end

    def wait_for_port(port, attempts: 200)
      attempts.times do
        TCPSocket.new("127.0.0.1", port).close
        return
      rescue Errno::ECONNREFUSED, Errno::EADDRNOTAVAIL
        sleep 0.1
      end
      raise("nothing listening on port #{port}")
    end

    def post_to_receiver(path, body, deadline: 10)
      uri = URI("http://127.0.0.1:#{@receiver_port}#{path}")
      http = Net::HTTP.new(uri.host, uri.port)
      http.open_timeout = deadline
      http.read_timeout = deadline
      request = Net::HTTP::Post.new(path)
      request["Content-Type"] = "application/octet-stream"
      request.body = body
      response = http.request(request)
      {status: response.code.to_i, body: response.body.to_s}
    end

    # Bounded: during a receiver outage the provider POST must fail fast
    # (connection refused), never hang past the deadline.
    def post_expecting_refusal(path, body, deadline: 5)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = post_to_receiver(path, body, deadline: deadline)
      [result, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started]
    rescue Errno::ECONNREFUSED, EOFError, IOError, Net::OpenTimeout, Net::ReadTimeout
      [nil, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started]
    end

    def status_snapshot
      raw = nil
      Timeout.timeout(5) do
        UNIXSocket.open(STATUS_SOCKET) { |sock| raw = sock.read }
      end
      JSON.parse(raw)
    end

    # The agent process must hold NO inbound TCP listener: none of its
    # socket fds may appear as a LISTEN entry in /proc/net/tcp{,6}.
    def assert_agent_has_no_tcp_listener
      inodes = Dir.children("/proc/#{@agent_pid}/fd").filter_map do |fd|
        link = File.readlink("/proc/#{@agent_pid}/fd/#{fd}")
        link[/\Asocket:\[(\d+)\]\z/, 1]
      end
      listeners = []
      %w[/proc/net/tcp /proc/net/tcp6].each do |table|
        next unless File.file?(table)
        File.readlines(table).drop(1).each do |line|
          cols = line.split
          listeners << cols[9] if cols[3] == "0A" && inodes.include?(cols[9])
        end
      end
      raise("agent opened inbound TCP listener(s): #{listeners.inspect}") if listeners.any?
    end

    def shutdown
      @shutdown_done = true
      # Full-suite runs may invoke after_run in a process where this
      # fixture never started (its state lives in the fork that ran the
      # tests): treat empty state as nothing to tear down, never crash.
      @shutdown_errors ||= []
      @owned_pids ||= []
      @owned_groups ||= []
      kill_group(-@receiver_pid) if @receiver_pid
      kill_group(-@agent_pid) if @agent_pid
      @owned_groups.each { |pgid| kill_group(pgid) }
      @owned_pids.each do |pid|
        Timeout.timeout(10) { Process.wait(pid) }
      rescue Timeout::Error
        kill_group(-pid, "KILL")
        @shutdown_errors << "pid #{pid} did not exit after TERM"
      rescue Errno::ECHILD
        nil
      end
      @owned_groups.each do |pgid|
        begin
          Process.kill(0, pgid)
          kill_group(pgid, "KILL")
          @shutdown_errors << "process group #{pgid} survived TERM"
        rescue Errno::ESRCH
          nil
        end
      end
      @destination_server&.shutdown rescue nil
      File.delete(@config_path) if @config_path && File.exist?(@config_path)
      File.delete(STATUS_SOCKET) if File.exist?(STATUS_SOCKET)
    rescue => e
      @shutdown_errors << "shutdown error: #{e.class}: #{e.message}"
    end

    Minitest.after_run do
      ReconnectStatusTest.shutdown unless ReconnectStatusTest.instance_variable_get(:@shutdown_done)
      raise("shutdown errors: #{ReconnectStatusTest.shutdown_errors.to_a.join(';')}") if ReconnectStatusTest.shutdown_errors.to_a.any?
      survivors = (ReconnectStatusTest.owned_groups || []).reject do |pgid|
        begin
          Process.kill(0, pgid)
          false
        rescue Errno::ESRCH
          true
        end
      end
      raise("leaked subprocess groups: #{survivors.inspect}") if survivors.any?
      warn "reconnect/status acceptance: all owned subprocess groups verified dead"
    end
  end

  def setup
    self.class.ensure_running
  end

  test "delivery succeeds while connected, survives a receiver kill, and delivers a new webhook after recovery" do
    klazz = self.class

    # 1. Connected: a webhook is delivered end to end.
    first = klazz.post_to_receiver("/hooks/#{HOOK}", "before-outage")
    assert_equal 201, first[:status]

    snapshot = klazz.status_snapshot
    assert_equal "connected", snapshot["state"]
    assert_operator snapshot["delivered"], :>=, 1

    # 2. Kill the receiver (owned pgid only).
    klazz.stop_receiver

    # 3. During the outage the provider POST fails fast and bounded.
    result, elapsed = klazz.post_expecting_refusal("/hooks/#{HOOK}", "during-outage")
    assert_nil result, "expected connection refusal during outage, got #{result.inspect}"
    assert_operator elapsed, :<, 5, "outage error was not bounded"

    # 4. The SAME agent process reports the disconnected tunnel on its
    #    status socket and keeps redialing.
    # Heartbeat window is 15s; allow it to lapse.
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 25
    disconnected = nil
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      snapshot = klazz.status_snapshot
      if snapshot && snapshot["state"] == "disconnected"
        disconnected = snapshot
        break
      end
      sleep 0.2
    end
    assert disconnected, "agent never reported disconnected: #{snapshot.inspect}"
    assert disconnect_reason(disconnected)

    # The agent must never open an inbound TCP port — status is a local
    # Unix socket only.
    klazz.assert_agent_has_no_tcp_listener

    # 5. Restore the receiver; the agent must redial automatically.
    klazz.start_receiver_again
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30
    reconnected = nil
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      snapshot = klazz.status_snapshot
      if snapshot && snapshot["state"] == "connected"
        reconnected = snapshot
        break
      end
      sleep 0.2
    end
    assert reconnected, "agent never reconnected after receiver recovery"
    assert_operator reconnected["generation"], :>, 1, "redial did not create a new connection generation"

    # 6. A NEWLY submitted webhook is delivered after recovery — the agent
    #    never replays the outage-era request.
    count_before = klazz.destination_requests.size
    second = klazz.post_to_receiver("/hooks/#{HOOK}", "after-recovery")
    assert_equal 201, second[:status]
    assert_includes klazz.destination_requests.map { |r| r[:body] }, "after-recovery"
    assert_not_includes klazz.destination_requests.map { |r| r[:body] }, "during-outage"
    assert_equal count_before + 1, klazz.destination_requests.size, "agent replayed requests"

    final = klazz.status_snapshot
    assert_equal "connected", final["state"]
    assert_operator final["delivered"], :>=, 2
    assert_equal 0, final["failed"]

    # The destination never saw the outage-era body.
    assert_equal ["before-outage", "after-recovery"], klazz.destination_requests.map { |r| r[:body] }

    # 7. The status CLI reads the same socket.
    status_out = File.popen([{"GRAPEVINE_STATUS_SOCKET" => STATUS_SOCKET}, "bin/grapevine", "status", "--socket", STATUS_SOCKET], &:read)
    assert_includes status_out, "tunnel:      connected"
    assert_match(/delivered:\s+2 webhooks, 0 failures/, status_out)
    assert_includes status_out, "hooks/#{HOOK}"

    # 8. Graceful shutdown: TERM the agent; socket ownership is released.
    klazz.stop_agent
    refute File.exist?(STATUS_SOCKET), "agent left its status socket behind"
    status_out = File.popen(["bin/grapevine", "status", "--socket", STATUS_SOCKET], &:read)
    assert_includes status_out, "no agent running"
  end

  private

  def disconnect_reason(snapshot)
    reason = snapshot["last_error"]
    flunk("disconnect snapshot carried no bounded reason") unless reason.is_a?(String) && !reason.empty?
    # Bounded metadata only: never a payload or secret.
    assert_not_includes reason, SECRET
    reason
  end
end
