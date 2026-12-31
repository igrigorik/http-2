# frozen_string_literal: true

require "helper"
require "shared_examples/connection"

describe HTTP2::Server do
  include FrameHelpers

  describe "a connection" do
    class_exec(&CONNECTION_EXAMPLES)
    let(:conn) do
      srv = Server.new
      srv << CONNECTION_PREFACE_MAGIC
      srv
    end
    let(:connected_conn) do
      srv = Server.new
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)
      srv
    end
  end

  let(:srv) { Server.new }
  let(:f) { Framer.new }

  describe "initialization and settings" do
    it "should return even stream IDs" do
      assert_predicate srv.new_stream.id, :even?
    end

    it "should emit SETTINGS on new connection" do
      frames = []
      srv.on(:frame) { |recv| frames << recv }
      srv << CONNECTION_PREFACE_MAGIC

      assert_equal :settings, f.parse(frames[0])[:type]
    end

    it "should initialize client with custom connection settings" do
      frames = []

      srv = Server.new(settings_max_concurrent_streams: 200,
                       settings_initial_window_size: 2**10)
      srv.on(:frame) { |recv| frames << recv }
      srv << CONNECTION_PREFACE_MAGIC

      frame = f.parse(frames[0])
      assert_equal :settings, frame[:type]
      assert_includes frame[:payload], [:settings_max_concurrent_streams, 200]
      assert_includes frame[:payload], [:settings_initial_window_size, 2**10]
    end
  end

  it "should allow server push" do
    client = Client.new
    client.on(:frame) { |bytes| srv << bytes }

    srv.on(:stream) do |stream|
      stream.promise({ ":method" => "GET" }) {}
    end

    client.new_stream
    client.send_frame headers_frame
  end

  describe "should allow upgrade" do
    let(:settings) { Client.settings_header(settings_frame[:payload]) }

    it "for bodyless responses" do
      assert_equal 0, srv.active_stream_count

      srv.upgrade(settings, RESPONSE_HEADERS, "")

      assert_equal 1, srv.active_stream_count
    end

    it "for responses with body" do
      assert_equal 0, srv.active_stream_count
      srv.upgrade(settings, RESPONSE_HEADERS + [[:content_length, 4]], "bang")

      assert_equal 1, srv.active_stream_count
    end
  end

  it "should allow to send supported origins" do
    srv.origin_set = %w[https://www.youtube.com]
    origins = []
    client = Client.new
    client.on(:frame) { |bytes| srv << bytes }
    client.on(:origin) { |origin| origins << origin }
    srv.on(:frame) { |bytes| client << bytes }

    client.new_stream
    client.send_frame headers_frame
    assert_equal %w[https://www.youtube.com], origins
  end

  describe "connection management" do
    it "should raise error on invalid connection header" do
      srv = Server.new
      assert_raises(HandshakeError) { srv << f.generate(settings_frame) }

      srv = Server.new
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)
    end

    it "should wait for the complete connection header" do
      srv << CONNECTION_PREFACE_MAGIC[0, 10]
      assert_equal :waiting_magic, srv.state

      srv << CONNECTION_PREFACE_MAGIC[10..]
      assert_equal :waiting_connection_preface, srv.state
    end

    it "should raise error on invalid connection header of the expected size" do
      assert_raises(HandshakeError) { srv << ("x" * CONNECTION_PREFACE_MAGIC.bytesize) }
    end

    it "should raise error if first frame is not SETTINGS" do
      srv << CONNECTION_PREFACE_MAGIC

      assert_raises(ProtocolError) { srv << f.generate(ping_frame) }
    end

    it "should raise error on invalid SETTINGS_ENABLE_PUSH value" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame.merge(payload: [[:settings_enable_push, 1]]))
      assert_raises(ProtocolError) { srv << f.generate(settings_frame.merge(payload: [[:settings_enable_push, 2]])) }
    end

    it "should raise error on PUSH_PROMISE sent by the client" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)
      srv << f.generate(headers_frame)

      err = assert_raises(ProtocolError) { srv << f.generate(push_promise_frame) }
      assert_match(/clients cannot send PUSH_PROMISE/, err.message)
    end

    it "should not raise an error on frame for a closed stream ID" do
      srv = Server.new
      srv << CONNECTION_PREFACE_MAGIC

      stream = srv.new_stream
      stream.send_frame headers_frame
      stream.send_frame data_frame
      stream.close

      # WINDOW_UPDATE or RST_STREAM frames can be received in this state
      # for a short period
      srv << f.generate(rst_stream_frame.merge(stream: stream.id))

      srv << f.generate(window_update_frame.merge(stream: stream.id))

      # PRIORITY frames can be sent on closed streams to prioritize
      # streams that are dependent on the closed stream.
      srv << f.generate(priority_frame.merge(stream: stream.id))
    end
  end

  describe "CONTINUATION flood" do
    let(:srv) do
      srv = Server.new
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)
      srv
    end
    let(:headers) { f.generate(headers_frame.merge(flags: 0)) }

    it "should close the connection on too many empty CONTINUATION frames" do
      srv << headers
      empty = f.generate(continuation_frame.merge(flags: 0, payload: ""))

      err = assert_raises(ProtocolError) do
        (MAX_CONTINUATION_FRAMES + 1).times { srv << empty }
      end
      assert_match(/too many continuations/, err.message)
      assert_operator srv.instance_variable_get(:@continuation).size, :<=, MAX_CONTINUATION_FRAMES + 2
    end

    it "should still accept a block split in a few small CONTINUATION frames" do
      stream = nil
      srv.on(:stream) { |s| stream = s }
      payload = Compressor.new.encode(REQUEST_HEADERS)
      first = payload[0, 4]
      rest = payload[4..]
      srv << f.generate(headers_frame.merge(flags: 0, payload: first))
      rest.each_char.each_slice(4) do |chunk|
        srv << f.generate(continuation_frame.merge(flags: 0, payload: chunk.join))
      end
      srv << f.generate(continuation_frame.merge(flags: END_HEADERS, payload: "".b))
      refute_nil stream
    end
  end

  describe "stream management" do
    it "should raise an error if receiving a header block over the local header list size" do
      srv = Server.new(settings_max_header_list_size: 128)
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)

      err = assert_raises(HTTP2::Error::ProtocolError) { srv << f.generate(headers_frame) }
      assert_match(/header list exceeds/, err.message)
    end

    it "should apply the local header list size renegotiated via SETTINGS once acknowledged" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)
      srv << f.generate(settings_frame.merge(flags: ACK, payload: [])) # acknowledges the initial settings
      srv.settings(settings_max_header_list_size: 128)
      srv << f.generate(settings_frame.merge(flags: ACK, payload: []))

      err = assert_raises(HTTP2::Error::ProtocolError) { srv << f.generate(headers_frame) }
      assert_match(/header list exceeds/, err.message)
    end

    it "should not let the peer's header list size setting change the local limit" do
      srv = Server.new(settings_max_header_list_size: 8192)
      srv << CONNECTION_PREFACE_MAGIC
      settings = settings_frame
      settings[:payload] << [:settings_max_header_list_size, 0xffffffff]
      srv << f.generate(settings)
      comp = Compressor.new
      big = REQUEST_HEADERS + [["x-big", "a" * 9000]]

      err = assert_raises(HTTP2::Error::ProtocolError) do
        srv << f.generate(headers_frame.merge(payload: comp.encode(big)))
      end
      assert_match(/header list exceeds/, err.message)
    end

    it "should not let a small peer header list size setting reject headers within the local limit" do
      srv << CONNECTION_PREFACE_MAGIC
      settings = settings_frame
      settings[:payload] << [:settings_max_header_list_size, 128]
      srv << f.generate(settings)

      srv << f.generate(headers_frame)
    end

    it "should initialize stream with HEADERS priority value" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)

      stream = nil
      headers = headers_frame
      headers[:weight] = 20
      headers[:dependency] = 0
      headers[:exclusive] = false

      srv.on(:stream) { |s| stream = s }
      srv << f.generate(headers)

      assert_equal 20, stream.weight
    end

    it "should preserve updated PRIORITY values when an idle stream opens" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)

      streams = []
      srv.on(:stream) { |stream| streams << stream }
      srv << f.generate(priority_frame.merge(stream: 1, weight: 20))
      srv << f.generate(priority_frame.merge(stream: 1, weight: 30))
      assert_empty streams
      srv << f.generate(headers_frame)

      refute_empty streams
      assert_equal 30, streams.last.weight
    end

    describe "when PRIORITY frame pre-creates the stream" do
      before do
        srv << CONNECTION_PREFACE_MAGIC
        srv << f.generate(settings_frame)
      end

      let(:invalid_headers) { Compressor.new.encode([%w[x-foo bar]]) }

      it "should still validate the pseudo-headers of the HEADERS which opens it" do
        streams = []
        srv.on(:stream) { |stream| streams << stream }
        srv << f.generate(priority_frame.merge(stream: 1))

        err = assert_raises(ProtocolError) do
          srv << f.generate(headers_frame.merge(payload: invalid_headers))
        end
        assert_match(/invalid pseudo-headers/, err.message)
        assert_empty streams
      end

      it "should still validate the stream order of the HEADERS which opens it" do
        srv << f.generate(priority_frame.merge(stream: 3))
        srv << f.generate(priority_frame.merge(stream: 1))
        srv << f.generate(headers_frame.merge(stream: 3))

        err = assert_raises(ProtocolError) { srv << f.generate(headers_frame.merge(stream: 1)) }
        assert_match(/smaller than previous/, err.message)
      end

      it "should not run the validation again for HEADERS on an already opened stream" do
        srv << f.generate(priority_frame.merge(stream: 1))
        srv << f.generate(headers_frame.merge(flags: END_HEADERS))
        # trailers carry no pseudo-headers
        srv << f.generate(headers_frame.merge(flags: END_HEADERS | END_STREAM, payload: invalid_headers))
      end
    end

    it "should not accept pseudo-headers in a second HEADERS frame of an open stream" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)
      comp = Compressor.new
      srv << f.generate(headers_frame.merge(payload: comp.encode(REQUEST_HEADERS), flags: END_HEADERS))

      err = assert_raises(ProtocolError) do
        srv << f.generate(headers_frame.merge(payload: comp.encode([%w[:method POST], %w[:path /admin]]),
                                              flags: END_HEADERS | END_STREAM))
      end
      assert_match(/pseudo-header received in trailers/, err.message)
    end

    describe "request content-length" do
      let(:comp) { Compressor.new }
      let(:srv) do
        srv = Server.new
        srv << CONNECTION_PREFACE_MAGIC
        srv << f.generate(settings_frame)
        srv
      end

      def request(content_length, flags: END_HEADERS)
        headers_frame.merge(payload: comp.encode(REQUEST_HEADERS + [["content-length", content_length.to_s]]), flags: flags)
      end

      it "should raise error on a request ending without any of the announced DATA" do
        err = assert_raises(ProtocolError) do
          srv << f.generate(request(100, flags: END_HEADERS | END_STREAM))
        end
        assert_match(/less data than/, err.message)
      end

      it "should raise error on a request ending with less DATA than announced" do
        srv << f.generate(request(100))
        err = assert_raises(ProtocolError) do
          srv << f.generate(data_frame.merge(payload: "abc", flags: END_STREAM))
        end
        assert_match(/less data than/, err.message)
      end

      it "should accept a request ending with exactly the announced DATA" do
        srv << f.generate(request(3))
        srv << f.generate(data_frame.merge(payload: "abc", flags: END_STREAM))
      end

      it "should accept a request with content-length 0 and no DATA" do
        srv << f.generate(request(0, flags: END_HEADERS | END_STREAM))
      end
    end

    it "should process connection management frames after GOAWAY" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)
      srv << f.generate(headers_frame)
      srv << f.generate(goaway_frame)
      srv << f.generate(headers_frame.merge(stream: 3))
      assert_equal 1, srv.active_stream_count
    end

    it "should not initialize idle stream on PRIORITY frame for an already used stream ID after GOAWAY" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)
      srv << f.generate(headers_frame.merge(stream: 3))
      srv.goaway

      srv << f.generate(priority_frame.merge(stream: 1))
      assert_equal [3], srv.instance_variable_get(:@streams).keys
    end

    describe "invalid HEADERS" do
      before do
        srv << CONNECTION_PREFACE_MAGIC
        srv << f.generate(settings_frame)
      end

      it "should raise error on HEADERS with an even stream ID" do
        assert_raises(ProtocolError) { srv << f.generate(headers_frame.merge(stream: 2)) }
      end

      it "should raise error on HEADERS with a stream ID smaller than the previous one" do
        srv << f.generate(headers_frame.merge(stream: 3))

        err = assert_raises(ProtocolError) { srv << f.generate(headers_frame) }
        assert_match(/smaller than previous/, err.message)
      end

      it "should raise error on HEADERS for a stream depending on itself" do
        headers = headers_frame.merge(weight: 20, dependency: 1, exclusive: false)

        err = assert_raises(ProtocolError) { srv << f.generate(headers) }
        assert_match(/depend on itself/, err.message)
      end

      it "should raise error on HEADERS with missing pseudo-headers" do
        headers = headers_frame.merge(payload: Compressor.new.encode([%w[:method GET], %w[a b]]))

        err = assert_raises(ProtocolError) { srv << f.generate(headers) }
        assert_match(/invalid pseudo-headers/, err.message)
      end

      it "should raise error on HEADERS with an empty :path" do
        # literal header field without indexing, indexed name (:path), empty value
        payload = "\x04\x00".b + Compressor.new.encode(REQUEST_HEADERS.reject { |k, _| k == ":path" })

        err = assert_raises(ProtocolError) { srv << f.generate(headers_frame.merge(payload: payload)) }
        assert_match(/path is empty/, err.message)
      end

      it "should raise error on HEADERS with an invalid content-length" do
        headers = headers_frame.merge(payload: Compressor.new.encode([*REQUEST_HEADERS, %w[content-length abc]]))

        assert_raises(InternalError) { srv << f.generate(headers) }
      end
    end
  end

  describe "API" do
    it ".goaway should generate GOAWAY frame with last processed stream ID" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)
      srv << f.generate(headers_frame)

      frames = []
      srv.stub(:send_frame, ->(frame) { frames << frame }) do
        srv.goaway(:internal_error, "payload")
      end

      assert_equal 1, frames.size
      assert_equal :goaway, frames.first[:type]
      assert_equal 1, frames.first[:last_stream]
      assert_equal :internal_error, frames.first[:error]
      assert_equal "payload", frames.first[:payload]
    end
  end
end
