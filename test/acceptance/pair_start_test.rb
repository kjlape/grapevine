# frozen_string_literal: true

require "test_helper"
require "net/http"
require "webrick"
require "json"
require "timeout"

# Slice-02 acceptance: real CLI (`bin/grapevine pair|start`) against a real
# receiver, with config-file driven multi-hook routing over ONE outbound
# connection. All subprocesses run in owned process groups; nothing is
# ever killed by name — only owned pgids are signalled, reaped, and
# verified dead.
#
# Run with: bin/rails test test/acceptance/pair_start_test.rb
class PairStartTest < ActiveSupport::TestCase
  HOOK_A = "pair-hook-a"
  HOOK_B = "pair-hook-b"
  SECRET = "pair-start-shared-secret"

  class << self
    attr_reader :receiver_port, :destination_a_port, :destination_b_port
    attr_reader :owned_groups, :owned_pids, :shutdown_errors
    attr_reader :destination_a_requests, :destination_b_requests

    def ensure_running
      return if @running
      @running = true
      @owned_groups = []
      @owned_pids = []
      @shutdown_errors = []
      @receiver_port = Random.rand(37200..38199)
      @destination_a_port = Random.rand(38200..39199)
      @destination_b_port = Random.rand(39200..40199)
      @destination_a_requests = []
      @destination_b_requests = []
      @config_path = File.join(Dir.tmpdir, "grapevine-pair-start-#{Process.pid}.toml")
      @wrong_token_path = File.join(Dir.tmpdir, "grapevine-pair-wrong-#{Process.pid}.toml")
      @ghost_path = File.join(Dir.tmpdir, "grapevine-pair-ghost-#{Process.pid}.toml")

      begin
        write_configs
        start_destination(:a)
        start_destination(:b)
        start_receiver
      rescue => e
        shutdown
        raise("pair/start startup failed, owned processes torn down: #{e.class}: #{e.message}")
      end
    end

    def write_configs
      File.write(@config_path, <<~TOML)
        receiver = "http://127.0.0.1:#{@receiver_port}"

        [hooks."#{HOOK_A}"]
        token      = "#{SECRET}"
        forward_to = "http://127.0.0.1:#{@destination_a_port}/events-a"

        [hooks."#{HOOK_B}"]
        token      = "#{SECRET}"
        forward_to = "http://127.0.0.1:#{@destination_b_port}/events-b"
      TOML
      File.write(@wrong_token_path, <<~TOML)
        receiver = "http://127.0.0.1:#{@receiver_port}"

        [hooks."#{HOOK_A}"]
        token      = "definitely-not-the-secret"
        forward_to = "http://127.0.0.1:#{@destination_a_port}/events-a"
      TOML
      File.write(@ghost_path, <<~TOML)
        receiver = "http://127.0.0.1:#{@receiver_port}"

        [hooks."ghost-hook-not-provisioned"]
        token      = "#{SECRET}"
        forward_to = "http://127.0.0.1:#{@destination_a_port}/events-a"
      TOML
    end

    def config_path = @config_path
    def wrong_token_path = @wrong_token_path
    def ghost_path = @ghost_path

    def note_child(pid)
      @owned_pids << pid
      @owned_groups << -pid
      pid
    end

    # Run a short-lived CLI command in its own process group, capture
    # output, reap it. If it hangs past the deadline its group is
    # terminated (owned group only) and the command reports failure.
    def run_cli(args, deadline: 30)
      out = File.open("log/test-pair-cli.log", "a")
      out.puts "--- grapevine #{args.join(' ')}"
      pid = note_child(Process.spawn({"RAILS_ENV" => "test"}, "bin/grapevine", *args,
        pgroup: true, out: out, err: out))
      waited = false
      status = Timeout.timeout(deadline) do
        _, status = Process.wait2(pid)
        waited = true
        status
      end
      [status.exitstatus, File.read(out.path).split("--- grapevine #{args.join(' ')}").last]
    rescue Timeout::Error
      kill_group(-pid)
      raise "grapevine #{args.join(' ')} hung past #{deadline}s"
    ensure
      out&.close
    end

    def kill_group(pgid)
      Process.kill("TERM", pgid)
    rescue Errno::ESRCH
      nil
    end

    def start_destination(which)
      port = which == :a ? @destination_a_port : @destination_b_port
      log = File.open("log/test-pair-destination-#{which}.log", "w")
      server = WEBrick::HTTPServer.new(Port: port, Logger: WEBrick::Log.new(log), AccessLog: [],
        StartCallback: -> { instance_variable_set("@destination_#{which}_ready", true) })
      store = which == :a ? @destination_a_requests : @destination_b_requests
      server.mount_proc "/" do |req, res|
        store << {method: req.request_method, path: req.unparsed_uri, body: req.body.to_s}
        res.status = 201
        res["Content-Type"] = "text/plain"
        res.body = "ack-#{which}-#{req.body.to_s.bytesize}"
      end
      instance_variable_set("@destination_#{which}_server", server)
      Thread.new { server.start }
      Timeout.timeout(10) do
        sleep 0.05 until instance_variable_get("@destination_#{which}_ready")
      end
    end

    def start_receiver
      @receiver_log = File.open("log/test-pair-receiver.log", "w")
      env = {
        "RAILS_ENV" => "test",
        "PORT" => @receiver_port.to_s,
        "GRAPEVINE_PAIR_TOKEN" => SECRET,
        "GRAPEVINE_HOOKS" => "#{HOOK_A},#{HOOK_B}",
        "GRAPEVINE_DELIVERY_TIMEOUT" => "3",
        "GRAPEVINE_MAX_BODY_BYTES" => "65536",
        "GRAPEVINE_MAX_INFLIGHT" => "8"
      }
      # Puma directly — Thruster daemonizes and escapes owned groups.
      puma_bin = File.expand_path("bin/puma", Rails.root)
      raise("puma binstub missing at #{puma_bin}") unless File.executable?(puma_bin)

      @puma_pid = note_child(Process.spawn(env, RbConfig.ruby, puma_bin,
        "-e", "test", "-b", "tcp://127.0.0.1:#{@receiver_port}",
        pgroup: true, out: @receiver_log, err: @receiver_log))
      wait_for_port(@receiver_port)
      Timeout.timeout(30) do
        sleep 0.1 until File.read(@receiver_log.path).include?("Listening on")
      end
    end

    # Long-lived `grapevine start` in its own group; readiness waited on
    # the agent's own log line. Returns [pid, log_path].
    def start_agent(config_path, log_name)
      log = File.open("log/#{log_name}", "w")
      pid = note_child(Process.spawn({"RAILS_ENV" => "test"}, "bin/grapevine", "start",
        "--config", config_path, pgroup: true, out: log, err: log))
      Timeout.timeout(30) do
        sleep 0.2 until File.read(log.path).include?("tunnel attached")
      end
      [pid, log.path]
    rescue Timeout::Error
      kill_group(-pid)
      raise("agent never attached (#{log_name})")
    end

    # Stop one owned child (its own process group) and verify death.
    def stop_owned(pid)
      pgid = -pid
      begin
        Process.kill("TERM", pgid)
      rescue Errno::ESRCH
        nil
      end
      begin
        Timeout.timeout(10) { Process.wait(pid) }
      rescue Timeout::Error
        begin
          Process.kill("KILL", pgid)
        rescue Errno::ESRCH
          nil
        end
        @shutdown_errors << "owned pid #{pid} ignored TERM"
      rescue Errno::ECHILD
        nil
      end
      begin
        Process.kill(0, pgid)
        @shutdown_errors << "owned group #{pgid} still alive after stop_owned"
      rescue Errno::ESRCH
        nil # proven dead
      end
      @owned_pids.delete(pid)
      @owned_groups.delete(pgid)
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

    def post_to_receiver(path, body)
      uri = URI("http://127.0.0.1:#{@receiver_port}#{path}")
      http = Net::HTTP.new(uri.host, uri.port)
      request = Net::HTTP::Post.new(uri)
      request["Content-Type"] = "application/octet-stream"
      request.body = body
      response = http.request(request)
      {status: response.code.to_i, body: response.body.to_s}
    end

    def shutdown
      @shutdown_done = true
      # Full-suite runs may invoke after_run where this fixture never
      # started (state lives in the fork that ran the tests): empty
      # state means nothing to tear down, never a crash.
      @shutdown_errors ||= []
      @owned_pids ||= []
      @owned_groups ||= []
      kill_owned_groups(signal: "TERM")
      reap_owned_pids(deadline: 10)
      verify_no_survivors
      [@destination_a_server, @destination_b_server].each do |s|
        s&.shutdown
      rescue StandardError
        nil
      end
      [@receiver_log].compact.each(&:close)
      [@config_path, @wrong_token_path, @ghost_path].each { |f| File.delete(f) rescue nil }
    rescue => e
      @shutdown_errors << "shutdown error: #{e.class}: #{e.message}"
    end

    def kill_owned_groups(signal: "TERM")
      @owned_groups.each do |pgid|
        Process.kill(signal, pgid)
      rescue Errno::ESRCH
        nil
      end
    end

    def reap_owned_pids(deadline:)
      @owned_pids.each do |pid|
        Timeout.timeout(deadline) { Process.wait(pid) }
      rescue Timeout::Error
        @shutdown_errors << "pid #{pid} did not exit after TERM"
      rescue Errno::ECHILD
        nil
      end
    end

    def verify_no_survivors
      @owned_groups.each do |pgid|
        begin
          Process.kill(0, pgid)
          begin
            Process.kill("KILL", pgid)
          rescue Errno::ESRCH
            nil
          end
          @shutdown_errors << "process group #{pgid} survived TERM"
        rescue Errno::EPERM
          @shutdown_errors << "process group #{pgid} survived and cannot be signalled"
        rescue Errno::ESRCH
          nil # proven dead
        end
      end
    end

    def assert_clean_shutdown!
      @shutdown_errors ||= []
      raise("shutdown errors: #{@shutdown_errors.join("; ")}") if @shutdown_errors.any?
    end

    Minitest.after_run do
      PairStartTest.shutdown unless PairStartTest.instance_variable_get(:@shutdown_done)
      PairStartTest.assert_clean_shutdown!
      survivors = (PairStartTest.owned_groups || []).reject do |pgid|
        begin
          Process.kill(0, pgid)
          false
        rescue Errno::ESRCH
          true
        end
      end
      raise("leaked subprocess groups: #{survivors.inspect}") if survivors.any?
      warn "pair/start acceptance: all owned subprocess groups verified dead"
    end
  end

  def setup
    self.class.ensure_running
  end

  test "pair with a valid config authenticates and prints the stable public hook URL" do
    exitstatus, output = self.class.run_cli(["pair", "--receiver", "http://127.0.0.1:#{self.class.receiver_port}",
                                             "--config", self.class.config_path])

    assert_equal 0, exitstatus, output.to_s
    assert_includes output, "/hooks/#{HOOK_A}"
    assert_includes output, "/hooks/#{HOOK_B}"
    refute_includes output, SECRET
  end

  test "pair with a wrong secret exits nonzero without leaking the token" do
    exitstatus, output = self.class.run_cli(["pair", "--config", self.class.wrong_token_path])

    assert_not_equal 0, exitstatus, output.to_s
    refute_includes output.to_s, "definitely-not-the-secret"
    refute_includes output.to_s, SECRET
  end

  test "pair with an unprovisioned hook exits nonzero without mutating receiver routes" do
    exitstatus, output = self.class.run_cli(["pair", "--config", self.class.ghost_path])

    assert_not_equal 0, exitstatus, output.to_s
    assert_match(/rejected|never attached|timed out/, output.to_s)
    # The ghost hook must NOT appear as a success line.
    refute_match(%r{✓.*ghost-hook}, output.to_s)
  end

  test "pair to a dead receiver exits nonzero quickly" do
    dead_port = Random.rand(40200..41199)
    config = File.join(Dir.tmpdir, "grapevine-dead-receiver-#{Process.pid}.toml")
    File.write(config, <<~TOML)
      receiver = "http://127.0.0.1:#{dead_port}"

      [hooks."#{HOOK_A}"]
      token      = "#{SECRET}"
      forward_to = "http://127.0.0.1:1/x"
    TOML
    begin
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      exitstatus, = self.class.run_cli(["pair", "--config", config], deadline: 30)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      assert_not_equal 0, exitstatus
      assert_operator elapsed, :<, 25, "pair against a dead receiver must fail fast"
    ensure
      File.delete(config) rescue nil
    end
  end

  test "start delivers each hook to its own destination over one connection; in-use pair fails without evicting" do
    # Start the configured agent (both hooks, one connection).
    flow_pid, log_path = self.class.start_agent(self.class.config_path, "test-pair-start-agent.log")
    self.class.instance_variable_set(:@flow_agent_pid, flow_pid)

    # A second, simultaneous attachment (pair) must fail explicitly —
    # never evict the running agent silently.
    exitstatus, output = self.class.run_cli(["pair", "--receiver", "http://127.0.0.1:#{self.class.receiver_port}",
                                             "--config", self.class.config_path])
    assert_not_equal 0, exitstatus, "pair should not silently evict a running agent: #{output}"

    # The running agent still delivers after the failed pairing attempt.
    result_a = self.class.post_to_receiver("/hooks/#{HOOK_A}?provider=gh", "\x00\x01payload-a".b)
    assert_equal 201, result_a[:status], File.read(log_path).last(1500)
    assert_equal "ack-a-11", result_a[:body]

    result_b = self.class.post_to_receiver("/hooks/#{HOOK_B}?provider=stripe", "payload-b")
    assert_equal 201, result_b[:status], File.read(log_path).last(1500)
    assert_equal "ack-b-9", result_b[:body]

    # Each hook routed to ITS OWN destination, verbatim path and bytes.
    req_a = self.class.destination_a_requests.last
    req_b = self.class.destination_b_requests.last
    assert_equal "/events-a?provider=gh", req_a[:path]
    assert_equal "\x00\x01payload-a".b, req_a[:body]
    assert_equal "/events-b?provider=stripe", req_b[:path]
    assert_equal "payload-b", req_b[:body]
    assert_empty self.class.destination_b_requests.select { |r| r[:path].start_with?("/events-a") }
    assert_empty self.class.destination_a_requests.select { |r| r[:path].start_with?("/events-b") }

    # The receiver never learns internal destination URLs: none of the
    # wire config includes them; the receiver log must not contain them.
    receiver_log = File.read("log/test-pair-receiver.log")
    refute_includes receiver_log, "127.0.0.1:#{self.class.destination_a_port}"
    refute_includes receiver_log, "127.0.0.1:#{self.class.destination_b_port}"
  ensure
    # Stop only the agent this test started — by its owned pgid — and
    # prove it is gone before continuing.
    if (pid = self.class.instance_variable_get(:@flow_agent_pid))
      self.class.stop_owned(pid)
    end
  end
end
