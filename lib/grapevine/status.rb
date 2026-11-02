# frozen_string_literal: true

require "socket"
require "json"
require "fileutils"

module Grapevine
  # Owner-only local status IPC for the agent: a single Unix-domain socket
  # that answers each connection with one JSON lifecycle snapshot, then
  # closes. The agent dials OUT for its tunnel; the status socket is the
  # ONLY local listener and it is:
  #   - filesystem-permission restricted (0600 socket, private directory)
  #   - never a TCP listener
  #   - disposable runtime state (no persistence, no history)
  #
  # Snapshots carry counters and bounded last-event metadata only — never
  # request bodies, tokens or destination URLs.
  module Status
    DEFAULT_SOCKET = File.join(Dir.tmpdir, "grapevine-agent-status.sock")

    class InUseError < StandardError; end

    # Serves snapshots from a Lifecycle. One client at a time; a hung or
    # dead client never blocks the agent (accept loop is isolated).
    class Server
      def initialize(lifecycle:, path: Status.socket_path, logger: nil)
        @lifecycle = lifecycle
        @path = path
        @logger = logger
        @server = nil
        @thread = nil
      end

      attr_reader :path

      # Bind, restrict and serve. Raises InUseError when another LIVE agent
      # already owns the socket path. A stale socket (no one answering) is
      # unlinked — only ever this exact, verified path, never a pattern.
      def start
        prepare_path!
        @server = UNIXServer.new(@path)
        File.chmod(0o600, @path)
        @thread = Thread.new { accept_loop }
        self
      end

      def stop
        @thread&.kill
        @thread&.join(1)
        @server&.close rescue nil
        File.delete(@path) if File.socket?(@path)
      rescue StandardError
        nil
      end

      private

      def prepare_path!
        dir = File.dirname(@path)
        begin
          FileUtils.mkdir_p(dir)
          File.chmod(0o700, dir) if dir == File.dirname(DEFAULT_SOCKET) && File.stat(dir).mode & 0o077 != 0
        rescue StandardError
          nil
        end
        return unless File.exist?(@path) || File.socket?(@path)

        if live_socket?
          raise InUseError, "status socket #{@path} is already served by a running agent"
        end
        # Stale: previous agent died without cleanup. Verified dead above;
        # remove exactly this path.
        File.delete(@path)
      end

      def live_socket?
        Status.query(@path)
        true
      rescue StandardError
        false
      end

      def accept_loop
        loop do
          client = @server.accept
          serve(client)
        end
      rescue StandardError => e
        @logger&.warn("grapevine status: server stopped: #{e.class}: #{e.message}") unless @server.closed?
      end

      def serve(client)
        begin
          client.write(JSON.generate(@lifecycle.snapshot))
          client.write("\n")
        rescue StandardError
          nil
        ensure
          client.close rescue nil
        end
      end
    end

    # Fetch one snapshot. Returns the parsed hash or nil when no live agent
    # owns the socket — the caller must distinguish "no agent process"
    # from "agent reports a disconnected tunnel".
    def self.query(path = Status.socket_path)
      raw = nil
      UNIXSocket.open(path) { |sock| raw = sock.read }
      JSON.parse(raw)
    rescue Errno::ENOENT, Errno::ECONNREFUSED, Errno::ECONNRESET, IOError
      nil
    end

    def self.socket_path
      ENV["GRAPEVINE_STATUS_SOCKET"] || DEFAULT_SOCKET
    end
  end
end
