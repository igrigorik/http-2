# frozen_string_literal: true

require_relative "2/version"

module HTTP2
  EMPTY = [].freeze
  EMPTY_HASH = {}.freeze
end

require_relative "2/extensions"
require_relative "2/base64"
require_relative "2/error"
require_relative "2/emitter"
require_relative "2/flow_buffer"
require_relative "2/header"
require_relative "2/framer"
require_relative "2/settings"
require_relative "2/connection"
require_relative "2/client"
require_relative "2/server"
require_relative "2/stream"
