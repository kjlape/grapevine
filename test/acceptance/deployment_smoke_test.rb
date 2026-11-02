# frozen_string_literal: true

require "test_helper"
require "net/http"
require "webrick"
require "timeout"

# Slice-04 acceptance: run `bin/grapevine-smoke` against a locally booted
# receiver + agent + catch destination, including the proxy allowlist
# policy (mimicked in-process from deploy/Caddyfile) and tunnel-down
# error surfacing. All subprocesses run in owned process groups; nothing
# is ever killed by name — only owned pgids are signalled, reaped, and
# verified dead.
#
# This verifies the smoke tooling and the deployed *behavior contract*.
# The actual public deployment (real DNS/TLS, credentials, providers) is
# operator-owned and NOT performed by this test.
#
# Run with: bin/rails test test/acceptance/deployment_smoke_test.rb
class DeploymentSmokeTest < ActiveSupport::TestCase
  HOOK = "smoke-hook"
  SECRET = "deployment-smoke-shared-secret"

  class << self
    attr_reader :receiver_port, :proxy_port, :destination_port, :owned_groups, :owned_pids, :shutdown_errors

    def ensure_running
      return if @running
      @running = true
      @owned_groups = []
      @owned_pids = []
      @shutdown_errors = []
      @receiver_port = Random.rand(40200..41199)
      @proxy_port = Random.rand(41200..42199)
      @destination_port = Random.rand(42200..43199)
      @destination_requests = []
      @config_path = File.join(Dir.tmpdir, "grapevine-deploy-smoke-#{Process.pid}.toml")
      @smoke_log = File.open("log/test-deploy-smoke-tool.log", "a")

      begin
        write_config
        start_destination
        start_receiver
        start_proxy
        start_agent
      rescue => e
        shutdown
        raise("deployment smoke startup failed, owned processes torn down: #{e.class}: #{e.message}")
      end
    end

    def shutdown
      @shutdown_done = true
      # Full-suite runs may invoke after_run where this fixture never
      # started (state lives in the process that ran the tests): empty
      # state means nothing to tear down, never a crash.
      @shutdown_errors ||= []
      @owned_pids ||= []
      @owned_groups ||= []
      kill_owned_groups(signal: "TERM")
      reap_owned_pids(deadline: 10)
      verify_no_survivors
      [@destination_server, @proxy_server].each do |s|
        s&.shutdown
      rescue StandardError
        nil
      end
      [@agent_log, @receiver_log, @proxy_log, @smoke_log].compact.each(&:close)
      File.delete(@config_path) if @config_path && File.exist?(@config_path)
    rescue => e
      @shutdown_errors << "shutdown error: #{e.class}: #{e.message}"
    end

    def assert_clean_shutdown!
      raise("shutdown errors: #{@shutdown_errors.join("; ")}") if @shutdown_errors.any?
    end

    def write_config
      File.write(@config_path, <<~TOML)
        receiver = "http://127.0.0.1:#{@receiver_port}"

        [hooks."#{HOOK}"]
        token      = "#{SECRET}"
        forward_to = "http://127.0.0.1:#{@destination_port}/internal-events"
      TOML
    end

    def config_path = @config_path

    def note_child(pid)
      @owned_pids << pid
      @owned_groups << -pid
      pid
    end

    def kill_group(pgid)
      Process.kill("TERM", pgid)
    rescue Errno::ESRCH
      nil
    end

    # Only owned pids/pgids are ever signalled.
    def kill_owned_groups(signal: "TERM")
      @owned_groups.each do |pgid|
        Process.kill(signal, pgid)
      rescue Errno::ESRCH
        nil
      end
    end

    def reap_owned_pids(deadline:)
      @owned_pids.dup.each do |pid|
        Timeout.timeout(deadline) { Process.wait(pid) }
        @owned_pids.delete(pid)
        @owned_groups.delete(-pid)
      rescue Timeout::Error
        @shutdown_errors << "pid #{pid} did not exit after TERM"
      rescue Errno::ECHILD
        @owned_pids.delete(pid)
      end
    end

    def verify_no_survivors
      @owned_groups.each do |pgid|
        Process.kill(0, pgid)
        @shutdown_errors << "owned group #{pgid} still alive after shutdown"
      rescue Errno::ESRCH
        nil
      end
    end

    def run_smoke(args, deadline: 60)
      pid = note_child(Process.spawn("bin/grapevine-smoke", *args,
        pgroup: true, out: @smoke_log, err: @smoke_log))
      status = nil
      Timeout.timeout(deadline) do
        _, status = Process.wait2(pid)
      end
      [status.exitstatus, File.read(@smoke_log.path).split("\n").select { |l| l =~ /^[✓✗]|\d+\/\d+ checks/ }]
    rescue Timeout::Error
      kill_group(-pid)
      raise "grapevine-smoke #{args.join(' ')} hung past #{deadline}s"
    end

    def start_destination
      log = File.open("log/test-deploy-smoke-destination.log", "w")
      server = WEBrick::HTTPServer.new(Port: @destination_port, Logger: WEBrick::Log.new(log), AccessLog: [],
        StartCallback: -> { @destination_ready = true })
      server.mount_proc "/" do |req, res|
        @destination_requests << {method: req.request_method, path: req.unparsed_uri, body: req.body.to_s}
        res.status = 200
        res["Content-Type"] = "text/plain"
        res.body = "destination-ack"
      end
      @destination_server = server
      Thread.new { server.start }
      Timeout.timeout(10) { sleep 0.05 until @destination_ready }
    end

    def start_receiver
      @receiver_log = File.open("log/test-deploy-smoke-receiver.log", "w")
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

      @puma_pid = note_child(Process.spawn(env, RbConfig.ruby, puma_bin,
        "-e", "test", "-b", "tcp://127.0.0.1:#{@receiver_port}",
        pgroup: true, out: @receiver_log, err: @receiver_log))
      wait_for_port(@receiver_port)
      Timeout.timeout(30) do
        sleep 0.1 until File.read(@receiver_log.path).include?("Listening on")
      end
    end

    def start_agent
      @agent_log = File.open("log/test-deploy-smoke-agent.log", "w")
      @agent_pid = note_child(Process.spawn({"RAILS_ENV" => "test"}, "bin/grapevine", "start",
        "--config", @config_path, pgroup: true, out: @agent_log, err: @agent_log))
      Timeout.timeout(30) do
        sleep 0.2 until File.read(@agent_log.path).include?("tunnel attached")
      end
    rescue Timeout::Error
      kill_group(-@agent_pid)
      raise("smoke agent never attached")
    end

    # The agent may have been detached by an earlier test; a fresh agent
    # process re-attaches the tunnel (slice 03 owns in-process reconnect;
    # here we only prove the smoke contract across restarts).
    def ensure_agent
      alive = @agent_pid && begin
        Process.kill(0, @agent_pid)
        true
      rescue Errno::ESRCH
        false
      end
      start_agent unless alive
    end

    def stop_agent
      pid = @agent_pid
      Process.kill("TERM", -pid)
      Timeout.timeout(10) { Process.wait(pid) }
      @owned_pids.delete(pid)
      @owned_groups.delete(-pid)
      @agent_pid = nil
      Timeout.timeout(10) do
        sleep 0.1 until receiver_sees_no_agent?
      end
    rescue Errno::ESRCH, Timeout::Error
      @shutdown_errors << "smoke agent stop did not settle cleanly"
    end

    def receiver_sees_no_agent?
      uri = URI("http://127.0.0.1:#{@receiver_port}/hooks/#{HOOK}")
      http = Net::HTTP.new(uri.host, uri.port)
      req = Net::HTTP::Post.new(uri)
      req["Content-Type"] = "application/octet-stream"
      req.body = "probe-tunnel-down"
      http.open_timeout = 2
      http.read_timeout = 5
      http.request(req).code.to_i == 503
    rescue StandardError
      false
    end

    # In-process mimic of deploy/Caddyfile policy: only /hooks/*, /cable
    # and /up are forwarded; everything else is denied with 404.
    def start_proxy
      @proxy_log = File.open("log/test-deploy-smoke-proxy.log", "w")
      server = WEBrick::HTTPServer.new(Port: @proxy_port, Logger: WEBrick::Log.new(@proxy_log), AccessLog: [],
        StartCallback: -> { @proxy_ready = true })
      allowed = %r{\A(/hooks/.+|/cable|/up)\z}
      server.mount_proc "/" do |req, res|
        unless allowed.match?(req.unparsed_uri.split("?").first)
          res.status = 404
          res.body = "denied by proxy policy"
          next
        end
        forward = Net::HTTP.new("127.0.0.1", @receiver_port)
        sub = case req.request_method
              when "GET" then Net::HTTP::Get.new(req.unparsed_uri)
              when "POST" then Net::HTTP::Post.new(req.unparsed_uri)
              when "PUT" then Net::HTTP::Put.new(req.unparsed_uri)
              when "DELETE" then Net::HTTP::Delete.new(req.unparsed_uri)
              else Net::HTTP::Get.new(req.unparsed_uri)
              end
        req.header.each { |k, v| sub[k] = v unless k.downcase == "host" }
        sub.body = req.body unless %w[GET HEAD].include?(req.request_method)
        upstream = forward.request(sub)
        res.status = upstream.code.to_i
        upstream.each_header { |k, v| res[k] = v unless %w[transfer-encoding connection].include?(k.downcase) }
        res.body = upstream.body
      end
      @proxy_server = server
      Thread.new { server.start }
      Timeout.timeout(10) { sleep 0.05 until @proxy_ready }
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
  end

  # Prove no owned subprocess survives, on every code path (success,
  # test failure, startup failure). Raises — failing the invocation —
  # if any owned group leaks or teardown reported errors.
  Minitest.after_run do
    DeploymentSmokeTest.shutdown unless DeploymentSmokeTest.instance_variable_get(:@shutdown_done)
    DeploymentSmokeTest.assert_clean_shutdown!
    survivors = DeploymentSmokeTest.owned_groups.reject do |pgid|
      begin
        Process.kill(0, pgid)
        false
      rescue Errno::ESRCH
        true
      end
    end
    raise("leaked subprocess groups: #{survivors.inspect}") if survivors.any?
    warn "deployment smoke: all owned subprocess groups verified dead"
  end

  setup do
    self.class.ensure_running
    self.class.ensure_agent
  end

  def teardown
    return if self.class.instance_variable_get(:@shutdown_done)
    errors = self.class.shutdown_errors.to_a
    assert_empty errors, "owned process teardown must be clean"
  end

  test "smoke passes against the running topology (direct receiver)" do
    code, lines = self.class.run_smoke([
      "--receiver", "http://127.0.0.1:#{self.class.receiver_port}",
      "--hook", HOOK
    ])
    assert_equal 0, code, "smoke output: #{lines.join("\n")}"
    assert lines.any? { |l| l.include?("provisioned_hook_delivery") && l.start_with?("✓") }
    assert lines.any? { |l| l.include?("unknown_hook_is_404") && l.start_with?("✓") }
  end

  test "smoke verifies the delivered request reached the real destination" do
    self.class.run_smoke([
      "--receiver", "http://127.0.0.1:#{self.class.receiver_port}",
      "--hook", HOOK
    ])
    requests = self.class.instance_variable_get(:@destination_requests)
    smoke_req = requests.find { |r| r[:body].to_s.start_with?("grapevine-smoke ") }
    assert_not_nil smoke_req, "synthetic smoke payload must reach the internal destination"
    assert_equal "/internal-events", smoke_req[:path]
  end

  test "with the agent detached, tunnel-down errors surface and smoke reports them" do
    self.class.stop_agent
    code, lines = self.class.run_smoke([
      "--receiver", "http://127.0.0.1:#{self.class.receiver_port}",
      "--hook", HOOK,
      "--expect-tunnel-down"
    ])
    assert_equal 0, code, "tunnel-down smoke output: #{lines.join("\n")}"
    # A detached tunnel must NEVER be reported as a successful delivery.
    strict_code, = self.class.run_smoke([
      "--receiver", "http://127.0.0.1:#{self.class.receiver_port}",
      "--hook", HOOK
    ])
    refute_equal 0, strict_code, "delivery through a detached tunnel must fail the smoke test"
  end

  test "smoke --public verifies deny-by-default routing through the proxy policy" do
    code, lines = self.class.run_smoke([
      "--receiver", "http://127.0.0.1:#{self.class.proxy_port}",
      "--hook", HOOK,
      "--public"
    ])
    assert_equal 0, code, "public smoke output: #{lines.join("\n")}"
    ["root_page_denied", "sign_in_denied", "registration_denied", "health_probe_allowed"].each do |check|
      assert lines.any? { |l| l.include?(check) && l.start_with?("✓") },
        "#{check} must pass through the proxy policy (#{lines.join("; ")})"
    end
  end
end
