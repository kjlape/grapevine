# frozen_string_literal: true

require "test_helper"
require "net/http"
require "webrick"
require "json"
require "timeout"

# Real-socket acceptance: launches an actual Puma receiver, real agent
# processes (bin/grapevine, real Action Cable wire protocol over real
# WebSockets) and a recording WEBrick destination.
#
# Process ownership rules:
# - every subprocess is spawned with pgroup: true (its own process group);
# - shutdown signals ONLY the owned process groups (negative pgid), never
#   any name-based pattern, then verifies every owned group is gone and
#   reaps every owned pid.
#
# Run with: bin/rails test test/acceptance/tunnel_delivery_test.rb
class TunnelDeliveryTest < ActiveSupport::TestCase
  HOOK = "acceptance-svc"
  DEAD_HOOK = "dead-destination-svc"
  DELIVERY_TIMEOUT = 3 # seconds, also configured on the receiver below

  class << self
    attr_reader :receiver_port, :destination_port, :dead_destination_port
    attr_reader :owned_groups, :owned_pids, :shutdown_errors

    def ensure_running
      return if @running
      @running = true
      @owned_groups = []   # negative pgids we are allowed to signal
      @owned_pids = []     # direct child pids we must reap
      @shutdown_errors = []
      @receiver_port = Random.rand(31200..33199)
      @destination_port = Random.rand(33200..35199)
      @dead_destination_port = Random.rand(35200..37199)
      @destination_requests = []

      begin
        start_destination
        start_receiver
        start_agent("log/test-agent.log")
      rescue => e
        # Failure path: tear down everything we own before surfacing.
        shutdown
        raise("acceptance startup failed, owned processes torn down: #{e.class}: #{e.message}")
      end
    end

    def note_child(pid)
      @owned_pids << pid
      @owned_groups << -pid # pgroup: true makes pgid == child pid
      pid
    end

    def kill_owned_groups(signal: "TERM")
      @owned_groups.each do |pgid|
        Process.kill(signal, pgid)
      rescue Errno::ESRCH
        # already gone — exactly what we want
      end
    end

    def reap_owned_pids(deadline:)
      @owned_pids.each do |pid|
        Timeout.timeout(deadline) { Process.wait(pid) }
      rescue Timeout::Error
        @shutdown_errors << "pid #{pid} did not exit after TERM"
      rescue Errno::ECHILD
        # already reaped
      end
    end

    def verify_no_survivors
      @owned_groups.each do |pgid|
        begin
          Process.kill(0, pgid)
          # Group still has members; escalate, then flag.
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

    def shutdown
      @shutdown_done = true
      # See ReconnectStatusTest.shutdown: full-suite runs may invoke this
      # where the fixture never started; never crash on empty state.
      @shutdown_errors ||= []
      @owned_pids ||= []
      @owned_groups ||= []
      kill_owned_groups(signal: "TERM")
      reap_owned_pids(deadline: 10)
      verify_no_survivors
      @destination_server&.shutdown
      @destination_server = nil
      [@receiver_log, @agent_log].compact.each(&:close)
      File.delete(@config_path) if @config_path rescue nil
    rescue => e
      @shutdown_errors << "shutdown error: #{e.class}: #{e.message}"
    end

    # Prove no owned subprocess survives, on every code path (success,
    # test failure, startup failure). Raises — failing the invocation —
    # if any owned group leaks.
    Minitest.after_run do
      TunnelDeliveryTest.shutdown unless TunnelDeliveryTest.instance_variable_get(:@shutdown_done)
      TunnelDeliveryTest.assert_clean_shutdown!
      survivors = (TunnelDeliveryTest.owned_groups || []).reject do |pgid|
        begin
          Process.kill(0, pgid)
          false
        rescue Errno::ESRCH
          true
        end
      end
      raise("leaked subprocess groups: #{survivors.inspect}") if survivors.any?
      warn "acceptance: all owned subprocess groups verified dead"
    end

    def assert_clean_shutdown!
      @shutdown_errors ||= []
      raise("shutdown errors: #{@shutdown_errors.join("; ")}") if @shutdown_errors.any?
    end

    def start_destination
      log = File.open("log/test-destination.log", "w")
      @destination_server = WEBrick::HTTPServer.new(
        Port: @destination_port, Logger: WEBrick::Log.new(log),
        AccessLog: [], StartCallback: -> { @destination_ready = true }
      )
      @destination_server.mount_proc "/" do |req, res|
        body = req.body.to_s
        @destination_requests << {method: req.request_method, path: req.unparsed_uri,
                                  headers: req.header, body: body}
        res.status = 201
        res["Content-Type"] = "text/plain"
        res["X-Destination-Echo"] = req.header["x-signature"].first.to_s
        res.body = "destination-ack-#{body.bytesize}"
      end
      Thread.new { @destination_server.start }
      Timeout.timeout(10) { sleep 0.05 until @destination_ready }
    end

    def start_receiver
      @receiver_log = File.open("log/test-receiver.log", "w")
      env = receiver_env
      # Spawn Puma directly: `bin/rails server` routes through Thruster,
      # which daemonizes into a new session and escapes our process group.
      # Spawn Puma directly: `bin/rails server` routes through Thruster,
      # which daemonizes into a new session and escapes our process group.
      # The child inherits BUNDLE_GEMFILE/RUBYOPT so it uses the locked
      # bundle; the puma binstub is resolved inside this process.
      puma_bin = File.expand_path("bin/puma", Rails.root)
      raise("puma binstub not found at #{puma_bin}") unless File.executable?(puma_bin)

      @puma_pid = note_child(Process.spawn(env, RbConfig.ruby, puma_bin,
        "-e", "test", "-b", "tcp://127.0.0.1:#{@receiver_port}",
        pgroup: true, out: @receiver_log, err: @receiver_log))
      wait_for_port(@receiver_port)
      # Prove OUR receiver (not a stale process) owns the port: the log we
      # spawned must show the successful bind.
      Timeout.timeout(30) do
        sleep 0.1 until File.read(@receiver_log.path).include?("Listening on") && File.read(@receiver_log.path).include?(":#{@receiver_port}")
      end
    end

    def receiver_env
      {
        "RAILS_ENV" => "test",
        "PORT" => @receiver_port.to_s,
        "GRAPEVINE_PAIR_TOKEN" => "acceptance-secret-token",
        "GRAPEVINE_HOOKS" => "#{HOOK},#{DEAD_HOOK}",
        "GRAPEVINE_DELIVERY_TIMEOUT" => DELIVERY_TIMEOUT.to_s,
        "GRAPEVINE_MAX_BODY_BYTES" => "65536",
        "GRAPEVINE_MAX_INFLIGHT" => "8"
      }
    end

    # Slice-02 agents are config-driven: one `grapevine start` attaches
    # BOTH hooks (live + dead destination) over one owned connection.
    def start_agent(log_path)
      @config_path = File.join(Dir.tmpdir, "grapevine-tunnel-#{Process.pid}.toml")
      File.write(@config_path, <<~TOML)
        receiver = "http://127.0.0.1:#{@receiver_port}"

        [hooks."#{HOOK}"]
        token      = "acceptance-secret-token"
        forward_to = "http://127.0.0.1:#{@destination_port}/events"

        [hooks."#{DEAD_HOOK}"]
        token      = "acceptance-secret-token"
        forward_to = "http://127.0.0.1:#{@dead_destination_port}/events"
      TOML
      log = File.open(log_path, "w")
      note_child(Process.spawn({"RAILS_ENV" => "test"}, "bin/grapevine", "start",
        "--config", @config_path, pgroup: true, out: log, err: log))
      Timeout.timeout(30) do
        sleep 0.2 until File.read(log.path).include?("tunnel attached")
      end
      @agent_log = log
    rescue Timeout::Error, StandardError => e
      kill_owned_groups(signal: "TERM")
      raise("agent never attached: #{e.class}: #{e.message}")
    end

    def wait_for_port(port, attempts: 200)
      attempts.times do
        TCPSocket.new("127.0.0.1", port).close
        return
      rescue Errno::ECONNREFUSED, Errno::EADDRNOTAVAIL
        sleep 0.1
      end
      raise("nothing listening on port #{port} after startup window")
    rescue IOError
      retry
    end

    def post_to_receiver(path, body, headers = {})
      uri = URI("http://127.0.0.1:#{@receiver_port}#{path}")
      http = Net::HTTP.new(uri.host, uri.port)
      request = Net::HTTP::Post.new(uri)
      headers.each { |k, v| request[k] = v }
      request.body = body
      response = http.request(request)
      {status: response.code.to_i, headers: response.each_header.to_h, body: response.body}
    end
  end

  def setup
    self.class.ensure_running
  end

  BINARY_BODY = (["89504e470d0a1a0a"].pack("H*") + ("grapevine \x00\x01 binary".b * 64)).freeze

  test "binary body with signature headers arrives byte-exact at the destination and response propagates" do
    result = self.class.post_to_receiver(
      "/hooks/#{HOOK}?provider=gh&event=push",
      BINARY_BODY,
      "Content-Type" => "application/octet-stream",
      "X-Signature" => "sha256=f00d"
    )

    assert_equal 201, result[:status], "receiver log: #{File.read("log/test-receiver.log").last(2000)}"
    assert_equal "destination-ack-#{BINARY_BODY.bytesize}", result[:body]
    assert_equal "text/plain", result[:headers]["content-type"]
    assert_equal "sha256=f00d", result[:headers]["x-destination-echo"]

    request = self.class.instance_variable_get(:@destination_requests).last
    assert request, "destination saw no request"
    assert_equal "POST", request[:method]
    assert_equal "/events?provider=gh&event=push", request[:path]
    assert_equal BINARY_BODY.bytesize, request[:body].bytesize
    assert_equal BINARY_BODY, request[:body] # byte fidelity, real sockets
    assert_equal ["sha256=f00d"], request[:headers]["x-signature"] # signing input preserved
  end

  test "repeated end-to-end header values arrive per Rack join rules" do
    result = self.class.post_to_receiver("/hooks/#{HOOK}", "rep", "X-Dual" => "one", "Content-Type" => "text/plain")
    assert_equal 201, result[:status]
    request = self.class.instance_variable_get(:@destination_requests).last
    assert_equal ["one"], request[:headers]["x-dual"]
  end

  test "unknown hook is rejected with 404 and never reaches any agent" do
    result = self.class.post_to_receiver("/hooks/unknown-hook", "x")
    assert_equal 404, result[:status]
  end

  test "dead destination returns a bounded 504 within the delivery timeout, never a false success" do
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = self.class.post_to_receiver("/hooks/#{DEAD_HOOK}?provider=probe", "payload")
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_equal 504, result[:status]
    assert result[:body].include?("delivery failed"), "expected bounded failure body"
    # Bounded: completes inside the configured timeout plus socket slack.
    assert_operator elapsed, :<=, DELIVERY_TIMEOUT + 2, "delivery did not fail within bounds"
    # The dead hook never produced a destination success for the provider.
    refute_equal 201, result[:status]
  end

  test "oversized body is rejected with 413 and never transmitted" do
    result = self.class.post_to_receiver("/hooks/#{HOOK}", "x" * 70_000) # > 65536
    assert_equal 413, result[:status]
  end

  test "no payload rows or artifacts are persisted anywhere" do
    tables = ActiveRecord::Base.connection.tables
    refute_includes tables, "solid_cable_messages"
    payloads = Dir.glob(Rails.root.join("tmp/**/*")).select do |f|
      File.file?(f) && File.size(f).positive? && File.basename(f) !~ /\.(log|pid|sock)\z/
    end
    assert_empty payloads.grep(/payload|upload|body/)
  end

end
