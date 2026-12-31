# frozen_string_literal: true

GC.auto_compact = true if GC.respond_to?(:auto_compact=)

if ENV.key?("CI") && RUBY_VERSION >= "3.2.0"
  require "simplecov"
  SimpleCov.start do
    merging true
    finalize_merge false
  end
end

require "minitest/autorun"
require "minitest/mock"
require "minitest/reporters"
Minitest::Test.parallelize_me! if ENV.key?("CI")

require "timecop"
# thread safe, so that parallel tests don't see each other's time travel
Timecop.thread_safe = true
Timecop.mock_process_clock = true

reporters = [Minitest::Reporters::DefaultReporter.new]
# JUnit XML, consumable by GitHub Actions test-report tooling
reporters << Minitest::Reporters::JUnitReporter.new("reports") if ENV.key?("CI")
Minitest::Reporters.use! reporters

require "json"

# rubocop: disable Style/MixinUsage
require "http/2"
include HTTP2
include HTTP2::Header
include HTTP2::Error
# rubocop: enable Style/MixinUsage

REQUEST_HEADERS = [%w[:scheme https],
                   %w[:path /],
                   %w[:authority example.com],
                   %w[:method GET],
                   %w[a b]].freeze
RESPONSE_HEADERS = [%w[:status 200]].freeze

HTTP2::Connection.__send__ :public, :send_buffer
HTTP2::Stream.__send__ :public, :send_buffer, :send_frame

module FrameHelpers
  def data_frame
    {
      type: :data,
      flags: END_STREAM,
      stream: 1,
      payload: "text"
    }
  end

  def headers_frame
    {
      type: :headers,
      flags: END_HEADERS,
      stream: 1,
      payload: Compressor.new.encode(REQUEST_HEADERS)
    }
  end

  def priority_frame
    {
      type: :priority,
      stream: 1,
      flags: 0,
      exclusive: false,
      dependency: 0,
      weight: 20
    }
  end

  def rst_stream_frame
    {
      type: :rst_stream,
      stream: 1,
      flags: 0,
      error: :stream_closed
    }
  end

  def settings_frame
    {
      type: :settings,
      stream: 0,
      flags: 0,
      payload: [
        [:settings_max_concurrent_streams, 10],
        [:settings_initial_window_size, 0x7fffffff]
      ]
    }
  end

  def push_promise_frame
    {
      type: :push_promise,
      flags: END_HEADERS,
      stream: 1,
      promise_stream: 2,
      payload: Compressor.new.encode(REQUEST_HEADERS)
    }
  end

  def ping_frame
    {
      stream: 0,
      type: :ping,
      payload: "12345678"
    }
  end

  def pong_frame
    {
      stream: 0,
      type: :ping,
      flags: ACK,
      payload: "12345678"
    }
  end

  def goaway_frame
    {
      type: :goaway,
      stream: 0,
      last_stream: 2,
      error: :no_error,
      payload: "debug"
    }
  end

  def window_update_frame
    {
      type: :window_update,
      increment: 10,
      flags: 0,
      stream: 0
    }
  end

  def continuation_frame
    {
      type: :continuation,
      stream: 1,
      flags: END_HEADERS,
      payload: "-second-block"
    }
  end

  def altsvc_frame
    {
      stream: 0,
      type: :altsvc,
      max_age: 1_402_290_402,           # 4
      port: 8080,                       # 2    reserved 1
      proto: "h2-12",                   # 1 + 5
      host: "www.example.com",          # 1 + 15
      origin: "www.example.com"         # 15
    }
  end

  def origin_frame
    {
      type: :origin,
      stream: 0,
      payload: %w[https://www.example.com https://www.example.org]
    }
  end

  DATA_FRAMES = %w[headers continuation push_promise data].freeze

  def control_frames
    methods.select { |meth| meth.to_s.end_with?("_frame") }
           .reject { |meth| DATA_FRAMES.include?(meth.to_s.gsub(/_frame$/, "")) }
           .map { |meth| __send__(meth) }
  end

  def frame_types
    methods.select { |meth| meth.to_s.end_with?("_frame") }
           .map { |meth| __send__(meth) }
  end

  def stream_frame_types
    %i[data headers priority rst_stream push_promise window_update continuation].map do |type|
      __send__(:"#{type}_frame")
    end
  end
end

def set_stream_id(bytes, id)
  scheme = "CnCCN"
  head = bytes.slice!(0, 9).unpack(scheme)
  head[4] = id

  head.pack(scheme) + bytes
end
