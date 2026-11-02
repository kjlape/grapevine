# frozen_string_literal: true

require "uri"
require "toml-rb"

module Grapevine
  # Agent-side configuration (grapevine.toml). Pure parsing/validation:
  # no networking, no secrets in error output. Destinations come only
  # from this file — nothing on the wire can change them.
  class Config
    HOOK_NAME_RE = /\A[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,63}\z/.freeze
    OWNER_MODE_MASK = 0o077 # group/other must have no access

    class InvalidError < StandardError; end

    Hook = Struct.new(:name, :token, :destination)

    attr_reader :receiver, :hooks, :path, :warnings

    def initialize(receiver:, hooks:, path:, warnings: [])
      @receiver = receiver
      @hooks = hooks
      @path = path
      @warnings = warnings
    end

    class << self
      # Load + validate. Raises InvalidError with actionable messages that
      # never contain secret values. Network errors cannot happen here.
      def load(path)
        raise InvalidError, "config file #{path} does not exist" unless File.file?(path)

        warnings = []
        mode = File.stat(path).mode & 0o777
        warnings << "config file #{path} is readable by group/others " \
                    "(mode #{mode.to_s(8)}); chmod 600 is recommended" if (mode & OWNER_MODE_MASK).positive?

        raw = begin
          TomlRB.parse(File.read(path))
        rescue StandardError
          # TOML parse errors can quote file content, which would leak
          # secrets; never surface them.
          raise InvalidError, "#{path} is not valid TOML"
        end

        receiver = parse_receiver(raw, path)
        hooks = parse_hooks(raw, path)
        check_conflicting_tokens(hooks, path)

        new(receiver: receiver, hooks: hooks, path: path, warnings: warnings)
      end
    end

    def hook_names
      hooks.keys
    end

    def destination_for(hook)
      hooks.fetch(hook).destination
    end

    # The token is receiver-wide; every hook must carry the same one.
    def token
      hooks.values.first&.token
    end

    # Public hook URL as printed by `pair`.
    def public_url_for(hook)
      "#{receiver_base}#{"/hooks/#{hook}"}"
    end

    def receiver_base
      @receiver_base ||= begin
        if %r{\Ahttps?://}.match?(receiver)
          receiver.delete_suffix("/")
        else
          "https://#{receiver}"
        end
      end
    end

    private

    class << self
      def parse_receiver(raw, path)
        receiver = raw["receiver"]
        raise InvalidError, "#{path}: missing `receiver` setting" if receiver.nil? || receiver.to_s.strip.empty?

        receiver = receiver.to_s.delete_suffix("/")
        unless %r{\A(https?://)?[a-zA-Z0-9._-]+(:\d+)?\z}.match?(receiver)
          raise InvalidError, "#{path}: `receiver` must be a bare hostname (optionally with scheme and port)"
        end

        receiver
      end

      def parse_hooks(raw, path)
        hooks_section = raw["hooks"]
        raise InvalidError, "#{path}: missing [hooks] section" unless hooks_section.is_a?(Hash)
        raise InvalidError, "#{path}: no hooks configured" if hooks_section.empty?

        hooks = {}
        hooks_section.each do |name, body|
          name = name.to_s
          unless name.match?(HOOK_NAME_RE)
            raise InvalidError, "#{path}: invalid hook name `#{name}` (letters, digits, _ . - only)"
          end
          unless body.is_a?(Hash)
            raise InvalidError, "#{path}: hook `#{name}` must be a [hooks.#{name}] table"
          end

          token = body["token"]
          if !token.is_a?(String) || token.empty?
            raise InvalidError, "#{path}: hook `#{name}` is missing `token` (provisioned out of band; never committed)"
          end

          destination = body["forward_to"]
          begin
            uri = URI(destination.to_s)
            valid = uri.is_a?(URI::HTTP) && uri.host && uri.port
          rescue StandardError
            valid = false
          end
          unless valid
            raise InvalidError,
                  "#{path}: hook `#{name}` `forward_to` must be an absolute http(s) URL to a fixed local destination"
          end

          unknown = body.keys - %w[token forward_to]
          unless unknown.empty?
            raise InvalidError, "#{path}: hook `#{name}` has unknown settings: #{unknown.join(", ")}"
          end

          hooks[name] = Hook.new(name: name, token: token, destination: destination)
        end
        hooks
      end

      def check_conflicting_tokens(hooks, path)
        distinct = hooks.values.map(&:token).uniq
        return unless distinct.size > 1

        # The token is receiver-wide; per-hook values must agree. Never
        # echo the values themselves.
        raise InvalidError,
              "#{path}: conflicting `token` values across hooks — the token is receiver-wide and must be identical everywhere"
      end
    end
  end
end
