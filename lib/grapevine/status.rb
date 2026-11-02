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

    # Raised when the configured socket path holds a regular file or a
    # symlink: that path is never removed — binding fails instead.
    class UnsafePathError < StandardError; end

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
      # already owns the socket path — including a live agent that binds
      # between our probe and ours (the bind itself fails with
      # EADDRINUSE, which is reported as InUseError rather than crashing
      # the tunnel). Raises UnsafePathError when the path holds a regular
      # file or symlink, which is never removed. A stale socket (no one
      # answering, verified by an actual connect) is unlinked — only ever
      # this exact, verified, socket-typed path, never a pattern.
      def start
        prepare_dir!
        prepare_socket_path!
        begin
          # Owner-only from creation: the umask guarantees the freshly
          # bound socket is born 0600 — there is no window where it is
          # world-readable/writable before the chmod below.
          previous_umask = File.umask(0o077)
          begin
            @server = UNIXServer.new(@path)
          ensure
            File.umask(previous_umask)
          end
        rescue Errno::EADDRINUSE, Errno::EACCES
          raise InUseError, "status socket #{@path} is already served by a running agent"
        end
        @owns_socket = true
        # Record the exact inode we bound: stop() unlinks the path only
        # while it still holds THIS socket, so a socket placed at the
        # path by another process after our bind is never destroyed.
        st = File.lstat(@path)
        @socket_id = [st.dev, st.ino]
        begin
          File.chmod(0o600, @path)
        rescue StandardError
          nil
        end
        @thread = Thread.new { accept_loop }
        self
      end

      # Unlinks only the socket THIS server created, and only if the path
      # still holds that exact inode (dev/ino): a path that was replaced
      # by another process (or was never bound here) is left alone.
      def stop
        @thread&.kill
        @thread&.join(1)
        @server&.close rescue nil
        return unless @owns_socket && @socket_id
        st = File.lstat(@path) rescue nil
        File.unlink(@path) if st&.socket? && [st.dev, st.ino] == @socket_id
      rescue StandardError
        nil
      end

      private

      def prepare_dir!
        dir = File.dirname(@path)
        return if File.directory?(dir)
        FileUtils.mkdir_p(dir)
        # Only a directory created for this socket is restricted; shared
        # directories (e.g. Dir.tmpdir) are never re-chmod'd.
        File.chmod(0o700, dir)
      rescue StandardError
        nil
      end

      def prepare_socket_path!
        st = begin
          File.lstat(@path)
        rescue StandardError
          nil
        end
        return unless st

        # Never unlink anything that is not a socket: a regular file or
        # symlink placed at the configured path must fail the bind, never
        # be destroyed. (lstat: symlinks are never followed here.)
        raise UnsafePathError,
              "refusing to bind status socket #{@path}: path holds a #{st.ftype}" unless st.socket?

        # Live: another agent is listening on the path — never remove its
        # socket. Anything that ACCEPTS a connection counts as live: a
        # responsive-but-slow listener whose answer times out must not be
        # unlinked, so silence conservatively counts as "in use".
        raise InUseError, "status socket #{@path} is already served by a running agent" if live_socket?

        # Stale: previous agent died without cleanup. Verified dead above;
        # remove exactly this path.
        File.unlink(@path)
      end

      # Conservative liveness: a path is only "dead" when nothing accepts
      # a connection on it (ENOENT, ECONNREFUSED, not a socket). A hung,
      # slow or silent listener ACCEPTS — it stays live, its socket is
      # never unlinked, and binding fails with InUseError instead.
      def live_socket?
        Status.listening?(@path)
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

    # Conservative liveness probe: true only when something ACCEPTS a
    # connection on the path. Read timeouts or malformed answers do NOT
    # make a listener "dead" — a path whose listener accepts but never
    # answers is reported live (in use) so its socket is never unlinked.
    # Callers that need an actual snapshot use .query instead.
    def self.listening?(path)
      UNIXSocket.new(path).close
      true
    rescue Errno::ENOENT, Errno::ECONNREFUSED, Errno::ENOTSOCK, IOError
      # Nothing answered the connection attempt: nothing live to preserve.
      false
    rescue Errno::EACCES, Errno::EPERM
      # A permission barrier prevents proving the path dead; conservatively
      # report it live so it is never unlinked.
      true
    end

    # Fetch one snapshot. Returns the parsed hash or nil when no live agent
    # owns the socket — the caller must distinguish "no agent process"
    # from "agent reports a disconnected tunnel".
    def self.query(path = Status.socket_path)
      raw = nil
      UNIXSocket.open(path) do |sock|
        # Bounded read: a hung or malicious listener that never answers
        # must not block the caller (e.g. a starting agent's stale-socket
        # probe) — treat silence as "no live agent".
        unless IO.select([sock], nil, nil, 5)
          raise Errno::ETIMEDOUT
        end
        raw = sock.read
      end
      JSON.parse(raw)
    rescue Errno::ENOENT, Errno::ECONNREFUSED, Errno::ECONNRESET, Errno::ENOTSOCK,
           Errno::ETIMEDOUT, IOError
      nil
    end

    def self.socket_path
      ENV["GRAPEVINE_STATUS_SOCKET"] || DEFAULT_SOCKET
    end
  end
end
