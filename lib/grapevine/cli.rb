# frozen_string_literal: true

require "tmpdir"

require_relative "config"

module Grapevine
  # Agent CLI: `pair`, `start` and `status` against a grapevine.toml.
  # No Rails environment is loaded: the agent is a plain Ruby process.
  #
  # Secret handling: tokens are read from the config file only, are never
  # logged, never printed, and never included in error messages. Exit
  # codes: 0 success, 1 usage/configuration/pairing failure.
  class CLI
    USAGE = <<~TEXT
      usage: grapevine <command> [options]

      commands:
        pair   authenticate to the receiver and verify every configured
               hook can attach; prints each public hook URL. Never creates
               accounts or mutates receiver routes.
        start  attach the tunnel and forward webhooks to the configured
               destinations until stopped. Automatically redials with
               bounded backoff when the tunnel drops.
        status print one snapshot of the RUNNING agent's tunnel state,
               uptime and delivery counters via its owner-only local
               Unix socket. Never talks to the network.

      options:
        -c, --config PATH     path to grapevine.toml (default: ./grapevine.toml,
                              or $GRAPEVINE_CONFIG)
            --receiver HOST   receiver host; must match the config's
                              `receiver` when both are given (pair only)
            --socket PATH     status socket path (default: $GRAPEVINE_STATUS_SOCKET
                              or the documented default; status only)
        -h, --help            show this help
    TEXT

    class UsageError < StandardError; end

    class << self
      def run(argv, stdin: $stdin, stdout: $stdout, stderr: $stderr)
        new(stdout: stdout, stderr: stderr).run(argv)
      end
    end

    def initialize(stdout: $stdout, stderr: $stderr)
      @stdout = stdout
      @stderr = stderr
    end

    def run(argv)
      command, options = parse(argv)
      case command
      when "pair" then pair(options)
      when "start" then start(options)
      when "status" then status(options)
      when "help" then @stdout.write(USAGE)
      end
      0
    rescue UsageError => e
      @stderr.puts "grapevine: #{e.message}"
      @stderr.write(USAGE)
      1
    rescue Config::InvalidError => e
      @stderr.puts "grapevine: #{e.message}"
      1
    rescue StandardError => e
      if defined?(Grapevine::Agent) && e.is_a?(Grapevine::Agent::PairError)
        # Pairing errors are pre-sanitized: they never contain secrets.
        @stderr.puts "grapevine: #{e.message}"
      else
        @stderr.puts "grapevine: #{e.class}: #{e.message}"
      end
      1
    end

    private

    def parse(argv)
      command = nil
      options = {config: ENV["GRAPEVINE_CONFIG"] || "grapevine.toml", receiver: nil,
                 socket: ENV["GRAPEVINE_STATUS_SOCKET"]}

      until argv.empty?
        arg = argv.shift
        case arg
        when "pair", "start", "status", "help"
          raise UsageError, "unknown extra command `#{argv.first}`" if command && argv
          command = arg
        when "-c", "--config"
          raise UsageError, "#{arg} requires a PATH" if argv.empty?
          options[:config] = argv.shift
        when "--receiver"
          raise UsageError, "#{arg} requires a HOST" if argv.empty?
          options[:receiver] = argv.shift
        when "--socket"
          raise UsageError, "#{arg} requires a PATH" if argv.empty?
          options[:socket] = argv.shift
        when "-h", "--help"
          options[:help] = true
          command ||= "help"
        else
          raise UsageError, "unknown argument `#{arg}`"
        end
      end

      raise UsageError, "missing command" unless command
      [command, options]
    end

    # The receiver is taken from --receiver (pair) or the config; when
    # both are present they must name the same host. The URL scheme
    # defaults to https for bare hostnames.
    def resolve_receiver_url(config, options)
      given = options[:receiver]
      if given && normalize_host(given) != normalize_host(config.receiver)
        raise Config::InvalidError,
              "--receiver #{given} does not match the configured receiver (#{config.receiver})"
      end

      base = given || config.receiver
      base.include?("://") ? base.delete_suffix("/") : "https://#{base}"
    end

    def build_agent(options)
      require_relative "agent"
      config = Config.load(options[:config])
      @config = config
      Agent.new(
        receiver_url: resolve_receiver_url(config, options),
        token: config.token,
        hooks: config.hooks.to_h { |name, hook| [name, hook.destination] },
        timeout: Float(ENV["GRAPEVINE_DELIVERY_TIMEOUT"] || 15)
      )
    end

    def normalize_host(host)
      host.to_s.sub(%r{\Ahttps?://}, "").delete_suffix("/")
    end

    def pair(options)
      config = Config.load(options[:config])
      resolve_receiver_url(config, options) # fail fast on mismatch
      agent = build_agent(options)
      agent.pair!

      config.hook_names.each do |hook|
        @stdout.puts "✓ Agent paired. Public URL: #{config.public_url_for(hook)}"
      end
    end

    def start(options)
      agent = build_agent(options)
      @stopping = false
      # Trap handlers must not lock Mutexes (ThreadError in trap context)
      # or touch sockets: they only set a flag. The agent's run loop
      # observes it and performs the entire graceful shutdown — socket
      # close, lifecycle stop and status-server teardown — in normal run
      # context, so TERM exits 0. A second signal exits hard.
      %w[TERM INT].each do |sig|
        Signal.trap(sig) do
          exit!(130) if @stopping
          @stopping = true
          agent.signal_stop
        end
      end
      @config.hook_names.each do |hook|
        @stdout.puts "listening for webhooks → #{@config.destination_for(hook)} (hooks/#{hook})"
      end
      agent.run
    end

    # One snapshot from the local owner-only socket. Output distinguishes
    # "no agent process owns the socket" from "the agent's tunnel is
    # disconnected" — two different failures with different fixes.
    def status(options)
      require_relative "status"
      path = options[:socket] || Grapevine::Status.socket_path
      snapshot = Grapevine::Status.query(path)
      unless snapshot
        @stdout.puts "no agent running (status socket #{path} is not answering)"
        return
      end

      state = snapshot["state"]
      @stdout.puts "tunnel:      #{state}#{uptime_suffix(snapshot)}"
      @stdout.puts "delivered:   #{snapshot["delivered"]} webhooks, #{snapshot["failed"]} failures"
      if (event = snapshot["last_event"])
        @stdout.puts "last event:  #{format_time(event["at"])} #{event["ok"] ? "delivered" : "FAILED"} from hooks/#{event["hook"]} (#{event["id"]})"
      end
      @stdout.puts "last error:  #{snapshot["last_error"]}" if snapshot["last_error"] && state != "connected"
    end

    def uptime_suffix(snapshot)
      secs = snapshot["connected_seconds"]
      return "" unless snapshot["state"] == "connected" && secs
      " (uptime #{human_duration(secs)})"
    end

    def format_time(monotonic_seconds)
      # Snapshot timestamps are monotonic-clock offsets from the agent's
      # start; render them as offsets, not wall-clock fabrications.
      "+#{human_duration(monotonic_seconds)} after agent start"
    end

    def human_duration(seconds)
      seconds = seconds.to_i
      h, rem = seconds.divmod(3600)
      m, s = rem.divmod(60)
      return "#{s}s" if h.zero? && m.zero?
      return "#{m}m #{s}s" if h.zero?
      "#{h}h #{m}m"
    end
  end
end
