# frozen_string_literal: true

require "test_helper"

module Grapevine
  class ConfigTest < ActiveSupport::TestCase
    CONFIG_DIR = File.join(Dir.tmpdir, "grapevine-config-test")

    setup do
      FileUtils.rm_rf(CONFIG_DIR)
      FileUtils.mkdir_p(CONFIG_DIR)
      @path = File.join(CONFIG_DIR, "grapevine.toml")
    end

    teardown do
      FileUtils.rm_rf(CONFIG_DIR)
    end

    def write_config(content, mode: 0o600)
      File.write(@path, content)
      File.chmod(mode, @path)
      @path
    end

    def write_hook_config(name: "gh-ci", token: "shared-secret-1",
                          destination: "http://ci.internal:8080/github-events",
                          receiver: "grapevine.example.com", extra_hook: nil, mode: 0o600)
      content = +<<~TOML
        receiver = "#{receiver}"

        [hooks."#{name}"]
        token      = "#{token}"
        forward_to = "#{destination}"
      TOML
      if extra_hook
        content << +<<~TOML

          [hooks."#{extra_hook[:name]}"]
          token      = "#{extra_hook[:token]}"
          forward_to = "#{extra_hook[:destination]}"
        TOML
      end
      File.write(@path, content)
      File.chmod(mode, @path)
      @path
    end

    test "valid pitch-shaped config parses with receiver, hooks and destinations" do
      config = Config.load(write_hook_config(
        extra_hook: {name: "stripe", token: "shared-secret-1",
                     destination: "https://billing.internal:9000/stripe"}
      ))

      assert_equal "grapevine.example.com", config.receiver
      assert_equal %w[gh-ci stripe], config.hook_names.sort
      assert_equal "http://ci.internal:8080/github-events", config.destination_for("gh-ci")
      assert_equal "https://billing.internal:9000/stripe", config.destination_for("stripe")
      assert_equal "shared-secret-1", config.token # receiver-wide
      assert_equal "https://grapevine.example.com/hooks/gh-ci", config.public_url_for("gh-ci")
      assert_empty config.warnings
    end

    test "receiver with explicit scheme is preserved in the public URL" do
      config = Config.load(write_hook_config(receiver: "http://127.0.0.1:31600"))
      assert_equal "http://127.0.0.1:31600/hooks/gh-ci", config.public_url_for("gh-ci")
    end

    test "missing file fails before networking" do
      error = assert_raises(Config::InvalidError) { Config.load(File.join(CONFIG_DIR, "nope.toml")) }
      assert_match(/does not exist/, error.message)
    end

    test "malformed TOML fails without leaking file contents" do
      secret = "SUPER-SECRET-TOKEN-VALUE"
      File.write(@path, "receiver = [hooks.bad\n{ token = \"#{secret}\"")
      error = assert_raises(Config::InvalidError) { Config.load(@path) }
      assert_match(/not valid TOML/, error.message)
      refute_includes error.message, secret
    end

    test "missing receiver fails" do
      write_hook_config(receiver: "")
      error = assert_raises(Config::InvalidError) { Config.load(@path) }
      assert_match(/missing `receiver`/, error.message)
    end

    test "receiver with path, bad scheme or garbage is rejected" do
      ["https://host.example/hooks/x", "host.example/some/path", "ftp://host.example", "$(evil)"].each do |bad|
        write_hook_config(receiver: bad)
        error = assert_raises(Config::InvalidError) { Config.load(@path) }
        assert_match(/`receiver` must be/, error.message)
      end
    end

    test "missing hooks section or empty hooks fail" do
      File.write(@path, 'receiver = "grapevine.example.com"')
      assert_raises(Config::InvalidError) { Config.load(@path) }

      File.write(@path, "receiver = \"grapevine.example.com\"\n[hooks]\n")
      assert_raises(Config::InvalidError) { Config.load(@path) }
    end

    test "unsupported forward_to schemes are rejected" do
      ["ftp://ci.internal/x", "file:///etc/passwd", "ci.internal:8080/x", "not a url"].each do |bad|
        write_hook_config(destination: bad)
        error = assert_raises(Config::InvalidError) { Config.load(@path) }
        assert_match(/`forward_to` must be an absolute http/, error.message)
      end
    end

    test "invalid hook names are rejected" do
      ["bad name", "slash/name", "emoji\u{1F525}"].each do |bad|
        write_hook_config(name: bad)
        error = assert_raises(Config::InvalidError) { Config.load(@path) }
        assert_match(/invalid hook name/, error.message)
      end
    end

    test "hook missing token or forward_to is rejected" do
      File.write(@path, <<~TOML)
        receiver = "grapevine.example.com"

        [hooks.gh-ci]
        forward_to = "http://ci.internal:8080/github-events"
      TOML
      error = assert_raises(Config::InvalidError) { Config.load(@path) }
      assert_match(/missing `token`/, error.message)

      File.write(@path, <<~TOML)
        receiver = "grapevine.example.com"

        [hooks.gh-ci]
        token = "s"
      TOML
      error = assert_raises(Config::InvalidError) { Config.load(@path) }
      assert_match(/forward_to/, error.message)
    end

    test "unknown hook settings are rejected" do
      File.write(@path, <<~TOML)
        receiver = "grapevine.example.com"

        [hooks.gh-ci]
        token = "s"
        forward_to = "http://a.internal/"
        retry = true
      TOML
      error = assert_raises(Config::InvalidError) { Config.load(@path) }
      assert_match(/unknown settings: retry/, error.message)
    end

    test "conflicting receiver-wide tokens are rejected before networking" do
      write_hook_config(
        extra_hook: {name: "stripe", token: "a-different-secret",
                     destination: "https://billing.internal:9000/stripe"}
      )
      error = assert_raises(Config::InvalidError) { Config.load(@path) }
      assert_match(/conflicting `token` values/, error.message)
      refute_includes error.message, "a-different-secret"
      refute_includes error.message, "shared-secret-1"
    end

    test "loose file permissions produce a warning, not a failure" do
      config = Config.load(write_hook_config(mode: 0o644))
      assert_not_empty config.warnings.grep(/chmod 600/)
    end

    test "error messages never contain the shared secret" do
      secret = "THE-REAL-SECRET-42"
      write_hook_config(
        token: secret,
        extra_hook: {name: "stripe", token: "other", destination: "https://b.internal/"}
      )
      error = assert_raises(Config::InvalidError) { Config.load(@path) } # conflicting tokens
      refute_includes error.message, secret
    end
  end
end
