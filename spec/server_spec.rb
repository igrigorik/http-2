# frozen_string_literal: true

require "helper"
require "shared_examples/connection"

RSpec.describe HTTP2::Server do
  include FrameHelpers

  it_behaves_like "a connection" do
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

  context "initialization and settings" do
    it "should return even stream IDs" do
      expect(srv.new_stream.id).to be_even
    end

    it "should emit SETTINGS on new connection" do
      frames = []
      srv.on(:frame) { |recv| frames << recv }
      srv << CONNECTION_PREFACE_MAGIC

      expect(f.parse(frames[0])[:type]).to eq :settings
    end

    it "should initialize client with custom connection settings" do
      frames = []

      srv = Server.new(settings_max_concurrent_streams: 200,
                       settings_initial_window_size: 2**10)
      srv.on(:frame) { |recv| frames << recv }
      srv << CONNECTION_PREFACE_MAGIC

      frame = f.parse(frames[0])
      expect(frame[:type]).to eq :settings
      expect(frame[:payload]).to include([:settings_max_concurrent_streams, 200])
      expect(frame[:payload]).to include([:settings_initial_window_size, 2**10])
    end
  end

  it "should allow server push" do
    client = Client.new
    client.on(:frame) { |bytes| srv << bytes }

    srv.on(:stream) do |stream|
      expect do
        stream.promise({ ":method" => "GET" }) {}
      end.to_not raise_error
    end

    client.new_stream
    client.send headers_frame
  end

  context "should allow upgrade" do
    let(:settings) { Client.settings_header(settings_frame[:payload]) }

    it "for bodyless responses" do
      expect(srv.active_stream_count).to eq(0)

      srv.upgrade(settings, RESPONSE_HEADERS, "")

      expect(srv.active_stream_count).to eq(1)
    end

    it "for responses with body" do
      expect(srv.active_stream_count).to eq(0)
      srv.upgrade(settings, RESPONSE_HEADERS + [[:content_length, 4]], "bang")

      expect(srv.active_stream_count).to eq(1)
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
    client.send headers_frame
    expect(origins).to eq(%w[https://www.youtube.com])
  end

  context "connection management" do
    it "should raise error on invalid connection header" do
      srv = Server.new
      expect { srv << f.generate(settings_frame) }.to raise_error(HandshakeError)

      srv = Server.new
      expect do
        srv << CONNECTION_PREFACE_MAGIC
        srv << f.generate(settings_frame)
      end.to_not raise_error
    end

    it "should wait for the complete connection header" do
      srv << CONNECTION_PREFACE_MAGIC[0, 10]
      expect(srv.state).to eq :waiting_magic

      srv << CONNECTION_PREFACE_MAGIC[10..]
      expect(srv.state).to eq :waiting_connection_preface
    end

    it "should raise error on invalid connection header of the expected size" do
      expect { srv << ("x" * CONNECTION_PREFACE_MAGIC.bytesize) }.to raise_error(HandshakeError)
    end

    it "should raise error if first frame is not SETTINGS" do
      srv << CONNECTION_PREFACE_MAGIC

      expect { srv << f.generate(ping_frame) }.to raise_error(ProtocolError)
    end

    it "should raise error on invalid SETTINGS_ENABLE_PUSH value" do
      srv << CONNECTION_PREFACE_MAGIC
      expect { srv << f.generate(settings_frame.merge(payload: [[:settings_enable_push, 1]])) }.to_not raise_error
      expect { srv << f.generate(settings_frame.merge(payload: [[:settings_enable_push, 2]])) }.to raise_error(ProtocolError)
    end

    it "should raise error on PUSH_PROMISE sent by the client" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)
      srv << f.generate(headers_frame)

      expect { srv << f.generate(push_promise_frame) }.to raise_error(ProtocolError, /clients cannot send PUSH_PROMISE/)
    end

    it "should not raise an error on frame for a closed stream ID" do
      srv = Server.new
      srv << CONNECTION_PREFACE_MAGIC

      stream = srv.new_stream
      stream.send headers_frame
      stream.send data_frame
      stream.close

      # WINDOW_UPDATE or RST_STREAM frames can be received in this state
      # for a short period
      expect do
        srv << f.generate(rst_stream_frame.merge(stream: stream.id))
      end.to_not raise_error

      expect do
        srv << f.generate(window_update_frame.merge(stream: stream.id))
      end.to_not raise_error

      # PRIORITY frames can be sent on closed streams to prioritize
      # streams that are dependent on the closed stream.
      expect do
        srv << f.generate(priority_frame.merge(stream: stream.id))
      end.to_not raise_error
    end
  end

  context "CONTINUATION flood" do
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

      expect do
        (MAX_CONTINUATION_FRAMES + 1).times { srv << empty }
      end.to raise_error(ProtocolError, /too many continuations/)
      expect(srv.instance_variable_get(:@continuation).size).to be <= MAX_CONTINUATION_FRAMES + 2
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
      expect(stream).not_to be_nil
    end
  end

  context "stream management" do
    it "should raise an error if receiving a header block over the local header list size" do
      srv = Server.new(settings_max_header_list_size: 128)
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)

      expect do
        srv << f.generate(headers_frame)
      end.to raise_error(HTTP2::Error::ProtocolError, /header list exceeds/)
    end

    it "should apply the local header list size renegotiated via SETTINGS once acknowledged" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)
      srv << f.generate(settings_frame.merge(flags: ACK, payload: [])) # acknowledges the initial settings
      srv.settings(settings_max_header_list_size: 128)
      srv << f.generate(settings_frame.merge(flags: ACK, payload: []))

      expect do
        srv << f.generate(headers_frame)
      end.to raise_error(HTTP2::Error::ProtocolError, /header list exceeds/)
    end

    it "should not let the peer's header list size setting change the local limit" do
      srv = Server.new(settings_max_header_list_size: 8192)
      srv << CONNECTION_PREFACE_MAGIC
      settings = settings_frame
      settings[:payload] << [:settings_max_header_list_size, 0xffffffff]
      srv << f.generate(settings)
      comp = Compressor.new
      big = REQUEST_HEADERS + [["x-big", "a" * 9000]]

      expect do
        srv << f.generate(headers_frame.merge(payload: comp.encode(big)))
      end.to raise_error(HTTP2::Error::ProtocolError, /header list exceeds/)
    end

    it "should not let a small peer header list size setting reject headers within the local limit" do
      srv << CONNECTION_PREFACE_MAGIC
      settings = settings_frame
      settings[:payload] << [:settings_max_header_list_size, 128]
      srv << f.generate(settings)

      expect { srv << f.generate(headers_frame) }.not_to raise_error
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

      expect(stream.weight).to eq 20
    end

    it "should preserve updated PRIORITY values when an idle stream opens" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)

      streams = []
      srv.on(:stream) { |stream| streams << stream }
      srv << f.generate(priority_frame.merge(stream: 1, weight: 20))
      srv << f.generate(priority_frame.merge(stream: 1, weight: 30))
      expect(streams).to be_empty
      srv << f.generate(headers_frame)

      expect(streams).not_to be_empty
      expect(streams.last.weight).to eq 30
    end

    context "when PRIORITY frame pre-creates the stream" do
      before do
        srv << CONNECTION_PREFACE_MAGIC
        srv << f.generate(settings_frame)
      end

      let(:invalid_headers) { Compressor.new.encode([%w[x-foo bar]]) }

      it "should still validate the pseudo-headers of the HEADERS which opens it" do
        streams = []
        srv.on(:stream) { |stream| streams << stream }
        srv << f.generate(priority_frame.merge(stream: 1))

        expect do
          srv << f.generate(headers_frame.merge(payload: invalid_headers))
        end.to raise_error(ProtocolError, /invalid pseudo-headers/)
        expect(streams).to be_empty
      end

      it "should still validate the stream order of the HEADERS which opens it" do
        srv << f.generate(priority_frame.merge(stream: 3))
        srv << f.generate(priority_frame.merge(stream: 1))
        srv << f.generate(headers_frame.merge(stream: 3))

        expect { srv << f.generate(headers_frame.merge(stream: 1)) }.to raise_error(ProtocolError, /smaller than previous/)
      end

      it "should not run the validation again for HEADERS on an already opened stream" do
        srv << f.generate(priority_frame.merge(stream: 1))
        srv << f.generate(headers_frame.merge(flags: END_HEADERS))
        # trailers carry no pseudo-headers
        expect do
          srv << f.generate(headers_frame.merge(flags: END_HEADERS | END_STREAM, payload: invalid_headers))
        end.not_to raise_error
      end
    end

    it "should not accept pseudo-headers in a second HEADERS frame of an open stream" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)
      comp = Compressor.new
      srv << f.generate(headers_frame.merge(payload: comp.encode(REQUEST_HEADERS), flags: END_HEADERS))

      expect do
        srv << f.generate(headers_frame.merge(payload: comp.encode([%w[:method POST], %w[:path /admin]]),
                                              flags: END_HEADERS | END_STREAM))
      end.to raise_error(ProtocolError, /pseudo-header received in trailers/)
    end

    context "request content-length" do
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
        expect do
          srv << f.generate(request(100, flags: END_HEADERS | END_STREAM))
        end.to raise_error(ProtocolError, /less data than/)
      end

      it "should raise error on a request ending with less DATA than announced" do
        srv << f.generate(request(100))
        expect do
          srv << f.generate(data_frame.merge(payload: "abc", flags: END_STREAM))
        end.to raise_error(ProtocolError, /less data than/)
      end

      it "should accept a request ending with exactly the announced DATA" do
        srv << f.generate(request(3))
        expect { srv << f.generate(data_frame.merge(payload: "abc", flags: END_STREAM)) }.not_to raise_error
      end

      it "should accept a request with content-length 0 and no DATA" do
        expect { srv << f.generate(request(0, flags: END_HEADERS | END_STREAM)) }.not_to raise_error
      end
    end

    it "should process connection management frames after GOAWAY" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)
      srv << f.generate(headers_frame)
      srv << f.generate(goaway_frame)
      srv << f.generate(headers_frame.merge(stream: 3))
      expect(srv.active_stream_count).to eq 1
    end

    it "should not initialize idle stream on PRIORITY frame for an already used stream ID after GOAWAY" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)
      srv << f.generate(headers_frame.merge(stream: 3))
      srv.goaway

      expect { srv << f.generate(priority_frame.merge(stream: 1)) }.to_not raise_error
      expect(srv.instance_variable_get(:@streams).keys).to eq [3]
    end

    context "invalid HEADERS" do
      before do
        srv << CONNECTION_PREFACE_MAGIC
        srv << f.generate(settings_frame)
      end

      it "should raise error on HEADERS with an even stream ID" do
        expect { srv << f.generate(headers_frame.merge(stream: 2)) }.to raise_error(ProtocolError)
      end

      it "should raise error on HEADERS with a stream ID smaller than the previous one" do
        srv << f.generate(headers_frame.merge(stream: 3))

        expect { srv << f.generate(headers_frame) }.to raise_error(ProtocolError, /smaller than previous/)
      end

      it "should raise error on HEADERS for a stream depending on itself" do
        headers = headers_frame.merge(weight: 20, dependency: 1, exclusive: false)

        expect { srv << f.generate(headers) }.to raise_error(ProtocolError, /depend on itself/)
      end

      it "should raise error on HEADERS with missing pseudo-headers" do
        headers = headers_frame.merge(payload: Compressor.new.encode([%w[:method GET], %w[a b]]))

        expect { srv << f.generate(headers) }.to raise_error(ProtocolError, /invalid pseudo-headers/)
      end

      it "should raise error on HEADERS with an empty :path" do
        # literal header field without indexing, indexed name (:path), empty value
        payload = "\x04\x00".b + Compressor.new.encode(REQUEST_HEADERS.reject { |k, _| k == ":path" })

        expect { srv << f.generate(headers_frame.merge(payload: payload)) }.to raise_error(ProtocolError, /path is empty/)
      end

      it "should raise error on HEADERS with an invalid content-length" do
        headers = headers_frame.merge(payload: Compressor.new.encode([*REQUEST_HEADERS, %w[content-length abc]]))

        expect { srv << f.generate(headers) }.to raise_error(InternalError)
      end
    end
  end

  context "API" do
    it ".goaway should generate GOAWAY frame with last processed stream ID" do
      srv << CONNECTION_PREFACE_MAGIC
      srv << f.generate(settings_frame)
      srv << f.generate(headers_frame)

      expect(srv).to receive(:send) do |frame|
        expect(frame[:type]).to eq :goaway
        expect(frame[:last_stream]).to eq 1
        expect(frame[:error]).to eq :internal_error
        expect(frame[:payload]).to eq "payload"
      end

      srv.goaway(:internal_error, "payload")
    end
  end
end
