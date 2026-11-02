# frozen_string_literal: true

module Grapevine
  # Captures the raw request body into memory before any Rack middleware
  # (form param parsing, method override) can consume rack.input. Webhook
  # bodies are then always available verbatim, bytes in memory only, and
  # never spill to parser tempfiles.
  class RawBodyBuffer
    MAX_BUFFER_BYTES = 32 * 1024 * 1024 # absolute upper bound; per-hook limit enforced later

    def initialize(app)
      @app = app
    end

    def call(env)
      if env["REQUEST_METHOD"] == "GET" || env["REQUEST_METHOD"] == "HEAD"
        return @app.call(env)
      end

      input = env["rack.input"]
      if input.respond_to?(:rewind)
        begin
          input.rewind
        rescue IOError
          # not rewritable; leave as-is
        end
      end
      raw = input ? input.read(MAX_BUFFER_BYTES + 1).to_s.b : +"".b
      rewound = StringIO.new(raw)
      env["rack.input"] = rewound
      env["grapevine.raw_body"] = raw

      @app.call(env)
    end
  end
end
