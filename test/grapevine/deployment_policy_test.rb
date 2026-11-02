# frozen_string_literal: true

require "test_helper"
require "fileutils"

# Slice-04 deployment policy tests: verify the packaging and proxy
# configuration as text. These run without Docker, DNS or credentials —
# they pin the *policy* the deployment must follow. Actual deployed
# behavior is covered by test/acceptance/deployment_smoke_test.rb; the
# real deployment itself is operator-owned and NOT performed here.
class DeploymentPolicyTest < ActiveSupport::TestCase
  ROOT = Rails.root

  test "puma pins exactly one receiver process" do
    puma = read("config/puma.rb")
    assert_includes puma, "workers 0", "receiver must run single-process"
    assert_match(/WEB_CONCURRENCY is deliberately ignored/, puma)
    refute_match(/workers\s+ENV/, puma, "worker count must not be env-configurable")
  end

  test "production cable adapter never persists webhook envelopes" do
    cable = read("config/cable.yml")
    assert_match(/production:\s*\n\s*adapter: async/, cable)
    %w[solid_cable solid-cable].each do |forbidden|
      refute_match(/^\s*adapter:\s*.*#{forbidden}/, cable)
    end
  end

  test "docker image excludes secrets, fixtures and local artifacts" do
    ignore = read(".dockerignore")
    assert_includes ignore, "/config/master.key"
    assert_includes ignore, "/grapevine.toml", "shared tunnel token file must not be baked"
    assert_includes ignore, "/deploy"
    assert_includes ignore, "/tmp/grapevine-*", "local status sockets must not be baked"

    dockerfile = read("Dockerfile")
    code_only = dockerfile.lines.reject { |l| l.strip.start_with?("#") }.join
    refute_match(/GRAPEVINE_PAIR_TOKEN|RAILS_MASTER_KEY/, code_only,
      "no secret value or name may be baked into the image")
    assert_includes dockerfile, "USER 1000:1000", "runtime must not run as root"
  end

  test "proxy allowlist is deny-by-default with only MVP routes public" do
    caddy = read("deploy/Caddyfile")
    allowlisted = caddy[/@mvp\s+path\s+([^\n]+)/, 1]
    assert_not_nil allowlisted, "proxy must define an explicit allowlist matcher"
    paths = allowlisted.split(/\s+/)
    assert_equal ["/hooks/*", "/cable", "/up"], paths, <<~MSG
      exactly hook ingress, the authenticated Cable mount and /up are public
    MSG
    assert_includes caddy, "respond 404", "everything not allowlisted must be denied"
    # Generated scaffold surface must never appear in the allowlist.
    %w[sign_in sign_up password identity masquerade sessions].each do |route|
      refute paths.any? { |p| p.include?(route) }, "#{route} must stay proxy-denied"
    end
  end

  test "compose publishes ports only on the proxy and scales receiver to one" do
    compose = read("deploy/compose.yml")
    assert_includes compose, '"80:80"', "proxy must terminate public TLS"
    refute_match(/ports:\s*\n\s+- "3000/, compose, "receiver must have no published ports")
    refute_match(/deploy:\s*\n.*replicas/, compose, "receiver must never be scaled")
    assert_includes compose, "env_file: receiver.env", "secrets come from an untracked env file"
    assert_includes compose, "./data:/rails/storage", "scaffold data is volume-backed for backup"
  end

  test "receiver.env with real secrets is never committed" do
    refute File.exist?(ROOT.join("deploy/receiver.env")),
      "deploy/receiver.env holds live secrets; provide it on the host, not in git"
  end

  test "agent unit supervises an outbound-only process with no inbound listener" do
    unit = read("deploy/grapevine-agent.service")
    assert_includes unit, "grapevine start"
    assert_includes unit, "Restart=always"
    assert_includes unit, "NoNewPrivileges=true"
    assert_includes unit, "ProtectSystem=strict"
    refute_match(/ListenStream|ListenPort/, unit, "agent must never listen inbound")
    refute_match(/IPAddressAllow/, unit, "destination ACL stays in the operator's network config")
  end

  test "smoke tool exists, is executable and never stores payloads" do
    path = ROOT.join("bin/grapevine-smoke")
    assert File.executable?(path)
    source = path.read
    refute_match(%r{File\.(write|open\(.*"w)|HTTP\.(post|put)\b.*(File|storage)}, source)
    assert_includes source, "SecureRandom", "synthetic payloads must be nonce-based"
  end

  test "production initializer still requires explicit Cable origins" do
    init = read("config/initializers/grapevine.rb")
    assert_includes init, "allowed_request_origins"
    assert_includes init, "GRAPEVINE_ALLOWED_ORIGINS"
  end

  private

  def read(relative)
    path = ROOT.join(relative)
    assert File.exist?(path), "#{relative} is a required deployment artifact"
    path.read
  end
end
