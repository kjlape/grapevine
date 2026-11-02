# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "socket"
require "timeout"

# Slice-03 review fixes: the status socket server must never destroy
# anything that is not a socket at its configured path, must treat a
# lost bind race as "in use" (not a crash), and must only ever unlink
# the socket it created itself.
class StatusTest < ActiveSupport::TestCase
  setup do
    @dir = File.join(Dir.tmpdir, "grapevine-status-test-#{Process.pid}-#{Random.rand(1 << 30)}")
    FileUtils.mkdir_p(@dir)
    FileUtils.chmod(0o700, @dir)
    @path = File.join(@dir, "status.sock")
  end

  teardown do
    FileUtils.rm_rf(@dir)
  end

  def lifecycle
    Grapevine::Lifecycle.new
  end

  def start_server(path = @path)
    Grapevine::Status::Server.new(lifecycle: lifecycle, path: path).start
  end

  test "refuses to bind over a regular file and leaves the file intact" do
    content = "precious regular file"
    File.write(@path, content)

    error = assert_raises(Grapevine::Status::UnsafePathError) { start_server }
    assert_match(/holds a (regular )?file|path holds a file/, error.message)
    assert File.file?(@path), "the regular file was removed"
    assert_equal content, File.read(@path)
  end

  test "refuses to bind over a symlink and leaves the link intact" do
    target = File.join(@dir, "link-target.txt")
    File.write(target, "target")
    File.symlink(target, @path)

    error = assert_raises(Grapevine::Status::UnsafePathError) { start_server }
    assert_match(/link/, error.message)
    assert File.symlink?(@path), "the symlink was removed"
    assert File.file?(target), "the symlink target was removed"
  end

  test "a live socket is never unlinked or replaced by a second server" do
    server = start_server
    snapshot = Grapevine::Status.query(@path)
    assert snapshot, "live server must answer"

    error = assert_raises(Grapevine::Status::InUseError) { start_server }
    assert_match(/already served/, error.message)

    # The original owner still answers on the same path.
    assert Grapevine::Status.query(@path), "live server was disrupted"
  ensure
    server&.stop
  end

  test "bind race is reported as InUseError and the socket path is left untouched" do
    # Simulate the race: another process holds a live unix server on the
    # path between our probe and our bind. It must actually ANSWER the
    # liveness probe (a real agent would), or the probe would block.
    holder = UNIXServer.new(@path)
    answered = Queue.new
    holder_thread = Thread.new do
      loop do
        client = holder.accept
        answered << 1 # probe connected: that is all we need to prove
        client.write("{}\n") rescue nil
        client.close rescue nil
      end
    rescue StandardError
      nil
    end
    error = assert_raises(Grapevine::Status::InUseError) { start_server }
    assert_match(/already served/, error.message)
    Timeout.timeout(5) { answered.pop } # probe connected (accept may lag)
    assert File.socket?(@path), "the live socket was removed"
  ensure
    holder_thread&.kill
    holder_thread&.join(1)
    holder&.close
    File.unlink(@path) if File.socket?(@path)
  end

  test "socket is owner-only from creation" do
    server = start_server
    mode = File.stat(@path).mode & 0o777
    assert_equal 0o600, mode, "socket permissions were #{mode.to_s(8)}, expected 600"
  ensure
    server&.stop
  end

  test "stop unlinks only the socket this server created" do
    server = start_server
    assert File.socket?(@path)
    server.stop
    refute File.exist?(@path), "own socket must be unlinked on shutdown"

    # A path replaced after the bind by something else is never touched:
    # move the owned socket away, put a regular file in its place, then
    # stop — the file must survive.
    server = start_server
    moved = File.join(@dir, "moved.sock")
    FileUtils.mv(@path, moved)
    File.write(@path, "not ours anymore")
    server.stop
    assert File.file?(@path), "stop removed a path it did not create"
    assert File.socket?(moved), "stop removed the moved socket path"
  ensure
    File.delete(moved) if defined?(moved) && moved && File.socket?(moved)
  end

  test "a responsive-but-silent listener is conservatively live and never unlinked" do
    # Accepts connections but never answers: a read timeout must count as
    # "in use", not "stale" — the socket of a slow/hung live agent must
    # never be unlinked by a starting agent.
    holder = UNIXServer.new(@path)
    accepted = Queue.new
    holder_thread = Thread.new do
      loop do
        client = holder.accept
        accepted << 1
        sleep 30 # hold the connection open, never answer
      end
    rescue StandardError
      nil
    end
    error = assert_raises(Grapevine::Status::InUseError) { start_server }
    assert_match(/already served/, error.message)
    Timeout.timeout(5) { accepted.pop } # probe connected (accept may lag)
    assert File.socket?(@path), "the silent listener's socket was unlinked"
  ensure
    holder_thread&.kill
    holder_thread&.join(1)
    holder&.close
    File.unlink(@path) if File.socket?(@path)
  end

  test "stop preserves a replacement socket bound at the same path" do
    server = start_server
    assert File.socket?(@path)

    # Another agent takes over the path with its OWN socket after ours was
    # moved aside: our stop must unlink only our inode, never the newcomer.
    moved = File.join(@dir, "ours.sock")
    FileUtils.mv(@path, moved)
    newcomer = UNIXServer.new(@path)

    server.stop
    assert File.socket?(@path), "stop unlinked a socket it did not create"
    begin
      UNIXSocket.new(@path).close # replacement socket still connectable
    rescue StandardError
      flunk "replacement socket was damaged"
    end
    newcomer.close
    File.unlink(@path)
    File.delete(moved) if File.socket?(moved)
  end

  test "query returns nil for a path holding a regular file instead of raising" do
    File.write(@path, "not a socket")
    assert_nil Grapevine::Status.query(@path)
  end
end
