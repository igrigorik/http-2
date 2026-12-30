# frozen_string_literal: true

require "helper"
require "shared_examples/connection"

RSpec.describe HTTP2::Client do
  include FrameHelpers

  let(:f) { Framer.new }
  let(:client) do
    client = Client.new
    client << f.generate(settings_frame)
    client
  end

  it_behaves_like "a connection" do
    let(:connected_conn) { client }
  end

  context "initialization and settings" do
    let(:client) { Client.new }
    it "should raise error if first frame is not settings" do
      (frame_types - [settings_frame]).each do |frame|
        conn = Client.new
        expect { conn << f.generate(frame) }.to raise_error(ProtocolError)
        expect(conn).to be_closed
      end
    end

    it "should not raise error if first frame is SETTINGS" do
      expect { client << f.generate(settings_frame) }.to_not raise_error
      expect(client.state).to eq :connected
      expect(client).to_not be_closed
    end

    it "should raise error if SETTINGS stream != 0" do
      frame = set_stream_id(f.generate(settings_frame), 0x1)
      expect { client << frame }.to raise_error(ProtocolError)
    end

    it "should return odd stream IDs" do
      expect(client.new_stream.id).not_to be_even
    end

    it "should emit connection header and SETTINGS on new client connection" do
      frames = []
      client.on(:frame) { |bytes| frames << bytes }
      client.ping("12345678")

      expect(frames[0]).to eq CONNECTION_PREFACE_MAGIC
      expect(f.parse(frames[1])[:type]).to eq :settings
    end

    it "should initialize client with custom connection settings" do
      frames = []

      client = Client.new(settings_max_concurrent_streams: 200)
      client.on(:frame) { |bytes| frames << bytes }
      client.ping("12345678")

      frame = f.parse(frames[1])
      expect(frame[:type]).to eq :settings
      expect(frame[:payload]).to include([:settings_max_concurrent_streams, 200])
    end

    it "should initialize client when receiving server settings before sending ack" do
      frames = []
      client.on(:frame) { |bytes| frames << bytes }
      client << f.generate(settings_frame)

      expect(frames[0]).to eq CONNECTION_PREFACE_MAGIC
      expect(f.parse(frames[1])[:type]).to eq :settings
      ack_frame = f.parse(frames[2])
      expect(ack_frame[:type]).to eq :settings
      expect(ack_frame[:flags]).to be_anybits(ACK)
    end
  end

  context "settings synchronization" do
    let(:client) { Client.new }
    it "should reflect outgoing settings when ack is received" do
      expect(client.local_settings[:settings_header_table_size]).to eq 4096
      client.settings(settings_header_table_size: 256, settings_initial_window_size: 100_000)
      expect(client.local_settings[:settings_header_table_size]).to eq 4096

      stream = client.new_stream
      stream.send headers_frame
      expect(client.local_settings[:settings_initial_window_size]).to eq DEFAULT_FLOW_WINDOW
      expect(client.local_window).to eq DEFAULT_FLOW_WINDOW
      expect(stream.local_window).to eq DEFAULT_FLOW_WINDOW

      ack = { type: :settings, stream: 0, payload: [], flags: ACK }
      client << f.generate(ack)

      expect(client.local_settings[:settings_header_table_size]).to eq 256
      expect(client.local_settings[:settings_initial_window_size]).to eq 100_000
      expect(client.local_window).to eq 100_000
      expect(stream.local_window).to eq 100_000
    end

    it "should raise error if server enables SETTINGS_ENABLE_PUSH" do
      expect { client << f.generate(settings_frame.merge(payload: [[:settings_enable_push, 0]])) }.to_not raise_error
      expect { client << f.generate(settings_frame.merge(payload: [[:settings_enable_push, 1]])) }.to raise_error(ProtocolError)
    end
  end

  context "header table size" do
    def sent_headers(conn)
      frames = []
      conn.on(:frame) { |bytes| frames << f.parse(bytes) }
      yield
      frames.select { |frame| frame[:type] == :headers }
    end

    def peer_settings(payload)
      settings = settings_frame
      settings[:payload] = payload
      f.generate(settings)
    end

    def response_headers(stream, payload)
      f.generate(type: :headers, stream: stream.id, flags: END_HEADERS | END_STREAM, payload: payload)
    end

    it "should signal remote SETTINGS_HEADER_TABLE_SIZE reduction in the next header block" do
      client << peer_settings([[:settings_header_table_size, 0]])

      headers = sent_headers(client) do
        client.new_stream.headers(REQUEST_HEADERS, end_stream: true)
        client.new_stream.headers(REQUEST_HEADERS, end_stream: true)
      end

      # Dynamic table size update to 0.
      expect(headers[0][:payload].getbyte(0)).to eq 0x20
      expect(headers[1][:payload].getbyte(0)).not_to eq 0x20

      peer = Decompressor.new
      peer.max_table_size = 0
      headers.each { |frame| expect(peer.decode(frame[:payload])).to eq REQUEST_HEADERS }
    end

    it "should keep own table size when remote SETTINGS_HEADER_TABLE_SIZE is larger" do
      client << peer_settings([[:settings_header_table_size, 65_536], [:settings_max_concurrent_streams, 1000]])

      # The peer's decoder keeps the default table size until it receives
      # a dynamic table size update.
      peer = Decompressor.new

      # Unique headers fill the table, a repeated one refers to an old entry.
      extra = Array.new(100) { |i| [["x-request-id", format("%<i>03d-%<pad>s", i: i, pad: "a" * 40)], %w[x-app shared]] }
      headers = sent_headers(client) do
        extra.each { |h| client.new_stream.headers(REQUEST_HEADERS + h, end_stream: true) }
      end

      headers.zip(extra).each do |frame, h|
        expect(peer.decode(frame[:payload]).last(2)).to eq h
      end
    end

    it "should accept header blocks with a table size update after local SETTINGS_HEADER_TABLE_SIZE reduction" do
      client = Client.new(settings_header_table_size: 256)
      client << peer_settings([])
      stream = client.new_stream
      stream.headers(REQUEST_HEADERS, end_stream: true)
      client << f.generate(type: :settings, stream: 0, payload: [], flags: ACK)
      expect(client.local_settings[:settings_header_table_size]).to eq 256

      peer = Compressor.new
      peer.max_table_size = 256
      received = nil
      stream.on(:headers) { |h| received = h }
      client << response_headers(stream, peer.encode(RESPONSE_HEADERS + [%w[x-app shared]]))

      expect(received).to eq RESPONSE_HEADERS + [%w[x-app shared]]
    end

    it "should reject header blocks without a table size update after local SETTINGS_HEADER_TABLE_SIZE reduction" do
      client = Client.new(settings_header_table_size: 256)
      client << peer_settings([])
      stream = client.new_stream
      stream.headers(REQUEST_HEADERS, end_stream: true)
      client << f.generate(type: :settings, stream: 0, payload: [], flags: ACK)

      payload = Compressor.new.encode(RESPONSE_HEADERS)
      expect { client << response_headers(stream, payload) }.to raise_error(CompressionError)
    end
  end

  context "upgrade" do
    it "fails when client has already created streams" do
      client.new_stream
      expect { client.upgrade }.to raise_error(HTTP2::Error::ProtocolError)
    end

    it "sends the preface" do
      expect(client).to receive(:send_connection_preface)
      client.upgrade
    end

    it "initializes the first stream in the half-closed state" do
      stream = client.upgrade
      expect(stream.state).to be(:half_closed_local)
    end
  end

  context "push" do
    it "should disallow client initiated push" do
      expect do
        client.promise({}) {}
      end.to raise_error(NoMethodError)
    end

    unless defined?(RBS)
      # RBS detects type unsafety at runtime
      it "should raise error on PUSH_PROMISE against stream 0" do
        expect do
          client << set_stream_id(f.generate(push_promise_frame), 0)
        end.to raise_error(ProtocolError)
      end
    end

    it "should raise error on PUSH_PROMISE against bogus stream" do
      expect do
        client << set_stream_id(f.generate(push_promise_frame), 31_415)
      end.to raise_error(ProtocolError)
    end

    it "should raise error on PUSH_PROMISE against non-idle stream" do
      expect do
        s = client.new_stream
        s.send headers_frame

        client << set_stream_id(f.generate(push_promise_frame), s.id)
        client << set_stream_id(f.generate(push_promise_frame), s.id)
      end.to raise_error(ProtocolError)
    end

    it "should emit stream object for received PUSH_PROMISE" do
      s = client.new_stream
      s.send headers_frame

      promise = nil
      client.on(:promise) { |stream| promise = stream }
      client << set_stream_id(f.generate(push_promise_frame), s.id)

      expect(promise.id).to eq 2
      expect(promise.state).to eq :reserved_remote
    end

    it "should emit promise headers for received PUSH_PROMISE" do
      header = nil
      s = client.new_stream
      s.send headers_frame

      client.on(:promise) do |stream|
        stream.on(:promise_headers) do |h|
          header = h
        end
      end
      client << set_stream_id(f.generate(push_promise_frame), s.id)

      expect(header).to be_a(Array)
      # expect(header).to eq([%w(a b)])
    end

    it "should auto RST_STREAM promises against locally-RST stream" do
      s = client.new_stream
      s.send headers_frame
      s.close

      allow(client).to receive(:send)
      expect(client).to receive(:send) do |frame|
        expect(frame[:type]).to eq :rst_stream
        expect(frame[:stream]).to eq 2
      end

      client << set_stream_id(f.generate(push_promise_frame), s.id)
    end

    it "should raise error on PUSH_PROMISE when push is disabled" do
      client = Client.new(settings_enable_push: 0)
      client << f.generate(settings_frame)
      s = client.new_stream
      s.send headers_frame

      expect do
        client << set_stream_id(f.generate(push_promise_frame), s.id)
      end.to raise_error(ProtocolError, /push promises are disabled/)
    end

    it "should raise error on PUSH_PROMISE against half-closed (remote) stream" do
      s = client.new_stream
      s.send headers_frame
      client << f.generate(headers_frame.merge(stream: s.id, flags: END_HEADERS | END_STREAM,
                                               payload: Compressor.new.encode(RESPONSE_HEADERS)))
      expect(s.state).to eq :half_closed_remote

      expect do
        client << set_stream_id(f.generate(push_promise_frame), s.id)
      end.to raise_error(ProtocolError)
    end

    it "should refuse PUSH_PROMISE exceeding the local stream limit" do
      client = Client.new(settings_max_concurrent_streams: 2)
      client << f.generate(settings_frame)
      s = client.new_stream
      s.send headers_frame

      promises = []
      client.on(:promise) { |stream| promises << stream }
      client << set_stream_id(f.generate(push_promise_frame), s.id)
      client << set_stream_id(f.generate(push_promise_frame.merge(promise_stream: 4)), s.id)

      expect(client).to receive(:send) do |frame|
        expect(frame[:type]).to eq :rst_stream
        expect(frame[:stream]).to eq 6
        expect(frame[:error]).to eq :refused_stream
      end
      client << set_stream_id(f.generate(push_promise_frame.merge(promise_stream: 6)), s.id)

      expect(promises.map(&:id)).to eq [2, 4]
    end
  end

  context "frames received after a local RST_STREAM" do
    it "should ignore in-flight DATA frames without closing the connection" do
      stream = client.new_stream
      stream.send headers_frame
      stream.close(:cancel)
      expect(stream.closed).to eq :local_rst

      received = []
      stream.on(:data) { |chunk| received << chunk }
      sent = []
      client.on(:frame_sent) { |frame| sent << frame[:type] }

      expect do
        client << f.generate(data_frame.merge(stream: stream.id, flags: 0))
        client << f.generate(data_frame.merge(stream: stream.id))
      end.not_to raise_error

      expect(received).to be_empty
      expect(sent).not_to include(:goaway)
      expect(client.state).to eq :connected

      # other streams are unaffected
      other = client.new_stream
      expect { other.send headers_frame }.not_to raise_error
    end

    it "should ignore in-flight HEADERS (i.e. trailers) without closing the connection" do
      stream = client.new_stream
      stream.send headers_frame
      client << f.generate(headers_frame.merge(stream: stream.id, payload: Compressor.new.encode([[":status", "200"]])))
      stream.close(:cancel)

      received = []
      stream.on(:headers) { |headers| received << headers }

      expect do
        trailers = Compressor.new.encode([%w[grpc-status 1]])
        client << f.generate(headers_frame.merge(stream: stream.id, flags: END_HEADERS | END_STREAM, payload: trailers))
      end.not_to raise_error

      expect(received).to be_empty
      expect(client.state).to eq :connected
    end

    it "should count ignored DATA towards the connection flow-control window" do
      stream = client.new_stream
      stream.send headers_frame
      stream.close(:cancel)

      payload = "x" * 1024
      expect do
        client << f.generate(data_frame.merge(stream: stream.id, flags: 0, payload: payload))
      end.to change(client, :local_window).by(-payload.bytesize)
    end

    it "should ignore in-flight DATA exceeding the stream content-length" do
      stream = client.new_stream
      stream.send headers_frame
      response_headers = Compressor.new.encode([[":status", "200"], %w[content-length 4]])
      client << f.generate(headers_frame.merge(stream: stream.id, payload: response_headers))
      client << f.generate(data_frame.merge(stream: stream.id, flags: 0, payload: "ab"))
      stream.close(:cancel)

      expect do
        client << f.generate(data_frame.merge(stream: stream.id, flags: 0, payload: "cdefgh"))
      end.not_to raise_error
      expect(client.state).to eq :connected
    end

    it "should stop tracking the reset stream once it is no longer recently closed" do
      now = 0
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { now }

      reset = client.new_stream
      reset.send headers_frame
      reset.close(:cancel)

      now = 10
      recent_reset = client.new_stream
      recent_reset.send headers_frame
      recent_reset.close(:cancel)

      # recently closed streams are purged when another stream closes, after 15 seconds
      now = 16
      other = client.new_stream
      other.send headers_frame
      other.close(:cancel)

      # streams closed less than 15 seconds ago are still tracked
      expect do
        client << f.generate(data_frame.merge(stream: recent_reset.id))
      end.not_to raise_error

      expect do
        client << f.generate(data_frame.merge(stream: reset.id))
      end.to raise_error(ProtocolError)
    end
  end

  context "alt-svc" do
    context "received in the connection" do
      it "should emit :altsvc when receiving one" do
        client << f.generate(settings_frame)
        frame = nil
        client.on(:altsvc) do |f|
          frame = f
        end
        client << f.generate(altsvc_frame)
        expect(frame).to be_a(Hash)
      end
      it "should not emit :altsvc when the frame when contains no host" do
        client << f.generate(settings_frame)
        frame = nil
        client.on(:altsvc) do |f|
          frame = f
        end

        client << f.generate(altsvc_frame.merge(origin: nil))
        expect(frame).to be_nil
      end
    end
    context "received in a stream" do
      it "should emit :altsvc" do
        s = client.new_stream
        s.send headers_frame

        frame = nil
        s.on(:altsvc) { |f| frame = f }

        client << set_stream_id(f.generate(altsvc_frame.merge(origin: nil)), s.id)

        expect(frame).to be_a(Hash)
      end
      it "should not emit :alt_svc when the frame when contains a origin" do
        s = client.new_stream
        s.send headers_frame

        frame = nil
        s.on(:altsvc) { |f| frame = f }

        client << set_stream_id(f.generate(altsvc_frame), s.id)

        expect(frame).to be_nil
      end
    end
  end

  context "origin" do
    let(:orig_frame) { origin_frame.merge(payload: %w[https://www.google.com https://www.youtube.com]) }
    context "received in the connection" do
      it "should emit :origin when receiving one" do
        client << f.generate(settings_frame)
        origins = []
        client.on(:origin) do |origin|
          origins << origin
        end
        client << f.generate(orig_frame)
        expect(origins).to include("https://www.google.com")
        expect(origins).to include("https://www.youtube.com")
      end
      context "initialized as h2c" do
        it "should be ignored" do
          client.upgrade
          origins = []
          client.on(:origin) do |origin|
            origins << origin
          end
          client << f.generate(orig_frame)
          expect(origins).to be_empty
        end
      end
      context "when receiving a reserved flag" do
        let(:orig_frame) { origin_frame.merge(flags: RESERVED) }
        it "should be ignored" do
          client << f.generate(settings_frame)
          origins = []
          client.on(:origin) do |origin|
            origins << origin
          end
          client << f.generate(orig_frame)
          expect(origins).to be_empty
        end
      end
    end
    context "received in a stream" do
      unless defined?(RBS)
        it "should be ignored" do
          s = client.new_stream
          s.send headers_frame

          expect do
            client << set_stream_id(f.generate(orig_frame), s.id)
          end.not_to raise_error
        end
      end
    end
  end

  context "connection management" do
    let(:conn) { Client.new }
    it "should send GOAWAY frame on connection error" do
      stream = conn.new_stream

      expect(conn).to receive(:encode) do |frame|
        expect(frame[:type]).to eq :settings
        [frame]
      end
      expect(conn).to receive(:encode) do |frame|
        expect(frame[:type]).to eq :goaway
        expect(frame[:last_stream]).to eq stream.id
        expect(frame[:error]).to eq :protocol_error
        [frame]
      end

      expect { conn << f.generate(data_frame) }.to raise_error(ProtocolError)
    end
  end

  context "stream management" do
    it "should process connection management frames after GOAWAY" do
      stream = client.new_stream
      stream.send headers_frame
      client << f.generate(goaway_frame)
      client << f.generate(push_promise_frame)
      expect(client.active_stream_count).to eq 1
    end

    it "should deliver response headers for a stream the GOAWAY promised to finish" do
      stream = client.new_stream # id 1
      stream.send headers_frame

      received = nil
      stream.on(:headers) { |h| received = h }

      # GOAWAY (last_stream: 2) covers this stream (id 1), so the server
      # promised to finish it: its response, arriving after the GOAWAY, must
      # still be delivered rather than dropped once the connection is :closed.
      client << f.generate(goaway_frame)
      client << f.generate(headers_frame.merge(payload: Compressor.new.encode(RESPONSE_HEADERS)))

      expect(received).to eq(RESPONSE_HEADERS)
    end

    it "should drop response headers for a stream the GOAWAY refused" do
      client << f.generate(goaway_frame) # last_stream: 2

      opened = false
      client.on(:stream) { opened = true }

      # A stream beyond last_stream_id (id 5) was refused and never processed;
      # its (unexpected) headers must not open a stream on the closed connection.
      client << f.generate(headers_frame.merge(stream: 5, payload: Compressor.new.encode(RESPONSE_HEADERS)))

      expect(opened).to be(false)
      expect(client.active_stream_count).to eq 0
    end

    it "should drop response headers for a stream it no longer tracks once closed" do
      stream = client.new_stream
      stream.send headers_frame
      stream.close # locally reset: no longer tracked

      client << f.generate(goaway_frame) # nothing left to drain: :closed
      expect(client).to be_closed

      # Response HEADERS racing the local reset must not kill the closed
      # connection.
      client << f.generate(headers_frame.merge(payload: Compressor.new.encode(RESPONSE_HEADERS)))
      expect(client).to be_closed
    end
  end

  context "graceful shutdown (GOAWAY)" do
    it "should keep the connection operating for in-flight streams after a graceful GOAWAY" do
      stream = client.new_stream
      stream.send headers_frame

      client << f.generate(goaway_frame)
      expect(client).to be_closing
      # closed? reports "no new work" from GOAWAY receipt on, as it always did.
      expect(client).to be_closed

      # Connection-level flow control must keep working while closing.
      client << f.generate(window_update_frame.merge(stream: 0, increment: 1000))
      expect(client.remote_window).to eq DEFAULT_FLOW_WINDOW + 1000
    end

    it "should ack SETTINGS and answer PING while closing" do
      stream = client.new_stream
      stream.send headers_frame

      client << f.generate(goaway_frame)

      acks = []
      client.on(:frame_sent) { |frame| acks << frame[:type] if frame[:flags].anybits?(ACK) }

      client << f.generate(settings_frame)
      client << f.generate(ping_frame)

      expect(acks).to eq(%i[settings ping])
    end

    it "should deliver in-flight streams' responses and discard untracked ones' while closing" do
      finished = client.new_stream
      finished.send headers_frame
      finished.close # locally reset: no longer tracked

      survivor = client.new_stream
      survivor.send headers_frame.merge(stream: survivor.id)

      received = nil
      survivor.on(:headers) { |headers| received = headers }

      client << f.generate(goaway_frame.merge(last_stream: survivor.id))
      expect(client).to be_closing

      # One read, two responses: HEADERS racing the local reset must not
      # kill the closing connection, and discarding them (decoded, so the
      # compression state stays intact) must not defer the survivor's.
      compressor = Compressor.new
      reset_response = f.generate(headers_frame.merge(payload: compressor.encode(RESPONSE_HEADERS)))
      survivor_response = f.generate(headers_frame.merge(stream: survivor.id,
                                                         payload: compressor.encode(RESPONSE_HEADERS)))
      client << (reset_response + survivor_response)

      expect(received).to eq(RESPONSE_HEADERS)
      expect(client).to be_closing

      client << f.generate(rst_stream_frame.merge(stream: survivor.id))
      expect(client).to be_closed
    end

    it "should not resurrect a finished stream on a late PRIORITY while closing" do
      finished = client.new_stream
      finished.send headers_frame
      finished.close # locally reset: no longer tracked

      survivor = client.new_stream
      survivor.send headers_frame.merge(stream: survivor.id)

      client << f.generate(goaway_frame.merge(last_stream: survivor.id))
      expect(client).to be_closing

      opened = false
      client.on(:stream) { opened = true }
      client << f.generate(priority_frame.merge(stream: finished.id))
      expect(opened).to be(false)

      # A resurrected phantom stream would also hold the drain open.
      client << f.generate(rst_stream_frame.merge(stream: survivor.id))
      expect(client).not_to be_closing
      expect(client).to be_closed
    end

    it "should not deliver HEADERS that would open a new stream while closing" do
      client.new_stream.send headers_frame

      opened = false
      client.on(:stream) { opened = true }

      client << f.generate(goaway_frame)
      client << f.generate(headers_frame.merge(stream: 5, payload: Compressor.new.encode(RESPONSE_HEADERS)))

      expect(opened).to be(false)
      expect(client.active_stream_count).to eq 1
    end

    it "should not let HEADERS on an unpromised push stream open it while closing" do
      stream = client.new_stream
      stream.send headers_frame
      second = client.new_stream
      second.send headers_frame.merge(stream: second.id)

      client << f.generate(goaway_frame.merge(last_stream: second.id))

      opened = false
      client.on(:stream) { opened = true }
      client << f.generate(headers_frame.merge(stream: 2, payload: Compressor.new.encode(RESPONSE_HEADERS)))

      expect(opened).to be(false)

      client << f.generate(rst_stream_frame.merge(stream: stream.id))
      client << f.generate(rst_stream_frame.merge(stream: second.id))
      expect(client).to be_closed
    end

    it "should not wait for streams the GOAWAY refused" do
      promised = client.new_stream
      promised.send headers_frame
      refused = client.new_stream
      refused.send headers_frame.merge(stream: refused.id)

      client << f.generate(goaway_frame.merge(last_stream: promised.id))
      expect(client).to be_closing

      # The refused stream (above last_stream_id) never completes; only the
      # promised one holds the drain open.
      client << f.generate(rst_stream_frame.merge(stream: promised.id))
      expect(client).to be_closed
    end

    it "should report closed when only idle or reserved streams remain" do
      client << f.generate(priority_frame.merge(stream: 2)) # idle, never completes

      client << f.generate(goaway_frame)

      expect(client).to be_closed
    end

    it "should not wait for an undelivered push promise" do
      stream = client.new_stream
      stream.send headers_frame
      client << f.generate(push_promise_frame) # reserves stream 2, never delivered

      client << f.generate(goaway_frame)
      expect(client).to be_closing

      client << f.generate(rst_stream_frame.merge(stream: stream.id))
      expect(client).to be_closed
    end

    it "should close once the last in-flight stream finishes" do
      stream = client.new_stream
      stream.send headers_frame

      client << f.generate(goaway_frame)
      client << f.generate(rst_stream_frame.merge(stream: stream.id))

      expect(client).not_to be_closing
      expect(client).to be_closed
    end

    it "should close when a subsequent GOAWAY reports an error while closing" do
      client.new_stream.send headers_frame
      client << f.generate(goaway_frame)
      expect(client).to be_closing

      client << f.generate(goaway_frame.merge(error: :internal_error))
      expect(client).to be_closed
    end
  end

  context "framing" do
    it "should buffer incomplete frames" do
      frame = f.generate(window_update_frame.merge(stream: 0, increment: 1000))
      client << frame
      expect(client.remote_window).to eq DEFAULT_FLOW_WINDOW + 1000

      client << frame.slice!(0, 1)
      client << frame
      expect(client.remote_window).to eq DEFAULT_FLOW_WINDOW + 2000
    end

    context "HEADERS on streams which were not opened" do
      let(:response) { headers_frame.merge(payload: Compressor.new.encode(RESPONSE_HEADERS)) }

      it "should raise error on HEADERS for an odd stream the client did not open" do
        expect { client << f.generate(response.merge(stream: 1)) }.to raise_error(ProtocolError, /unopened stream/)
      end

      it "should raise error on HEADERS for an even stream which was not promised" do
        expect { client << f.generate(response.merge(stream: 2)) }.to raise_error(ProtocolError, /unopened stream/)
      end

      it "should raise error on HEADERS for a stream the client created, but did not send HEADERS for yet" do
        stream = client.new_stream
        expect { client << f.generate(response.merge(stream: stream.id)) }.to raise_error(ProtocolError, /unopened stream/)
      end

      it "should not let the server take over stream ids the client will use next" do
        expect { client << f.generate(response.merge(stream: 1)) }.to raise_error(ProtocolError)
        expect(client.instance_variable_get(:@streams)).to be_empty
      end

      it "should accept HEADERS for a stream the client opened" do
        stream = client.new_stream
        stream.send headers_frame
        headers = nil
        stream.on(:headers) { |h| headers = h }

        expect { client << f.generate(response.merge(stream: stream.id)) }.not_to raise_error
        expect(headers).to eq RESPONSE_HEADERS
      end

      it "should accept HEADERS for a promised stream" do
        stream = client.new_stream
        stream.send headers_frame
        promise = nil
        client.on(:promise) { |s| promise = s }
        client << f.generate(push_promise_frame.merge(stream: stream.id, promise_stream: 2,
                                                      payload: Compressor.new.encode(REQUEST_HEADERS)))

        expect { client << f.generate(response.merge(stream: 2)) }.not_to raise_error
        expect(promise).not_to be_nil
      end
    end

    context "#verify_pseudo_headers" do
      def verify(headers)
        client.__send__(:verify_pseudo_headers, headers_frame.merge(payload: headers))
      end

      it "should accept a response with :status as its only pseudo-header" do
        expect { verify(RESPONSE_HEADERS) }.not_to raise_error
        expect { verify([%w[:status 200], %w[x-foo bar]]) }.not_to raise_error
      end

      it "should accept header blocks which were not decoded yet" do
        expect { verify(Compressor.new.encode(RESPONSE_HEADERS)) }.not_to raise_error
      end

      it "should raise error on a response without :status" do
        expect { verify([%w[x-foo bar]]) }.to raise_error(ProtocolError, /invalid pseudo-headers/)
        expect { verify([]) }.to raise_error(ProtocolError, /invalid pseudo-headers/)
      end

      it "should raise error on a response with request pseudo-headers" do
        expect { verify(REQUEST_HEADERS) }.to raise_error(ProtocolError, /invalid pseudo-headers/)
        expect { verify([*RESPONSE_HEADERS, %w[:method GET]]) }.to raise_error(ProtocolError, /invalid pseudo-headers/)
      end

      it "should raise error on a response with an empty :path" do
        expect { verify([*RESPONSE_HEADERS, [":path", ""]]) }.to raise_error(ProtocolError, /path is empty/)
      end
    end

    it "should decompress header blocks regardless of stream state" do
      req_headers = [
        %w[:status 200],
        %w[x-my-header first]
      ]

      cc = Compressor.new
      stream = client.new_stream
      stream.send headers_frame
      headers = headers_frame.merge(stream: stream.id)
      headers[:payload] = cc.encode(req_headers)

      client.on(:stream) do |stream|
        expect(stream).to receive(:<<) do |frame|
          expect(frame[:payload]).to eq req_headers
        end
      end

      client << f.generate(headers)
    end

    it "should decode non-contiguous header blocks" do
      req_headers = [
        %w[:status 200],
        %w[x-my-header first]
      ]

      cc = Compressor.new
      stream = client.new_stream
      stream.send headers_frame
      h1 = headers_frame
      h2 = continuation_frame

      # Header block fragment might not complete for decompression
      payload = cc.encode(req_headers)
      h1[:payload] = payload.slice!(0, payload.size / 2) # first half
      h1[:stream] = stream.id
      h1[:flags] = 0

      h2[:payload] = payload # the remaining
      h2[:stream] = stream.id

      client.on(:stream) do |stream|
        expect(stream).to receive(:<<) do |frame|
          expect(frame[:payload]).to eq req_headers
        end
      end

      client << f.generate(h1)
      client << f.generate(h2)
    end
  end

  context "API" do
    it ".goaway should generate GOAWAY frame with last processed stream ID" do
      stream = client.new_stream
      stream.send headers_frame

      expect(client).to receive(:send) do |frame|
        expect(frame[:type]).to eq :goaway
        expect(frame[:last_stream]).to eq 1
        expect(frame[:error]).to eq :internal_error
        expect(frame[:payload]).to eq "payload"
      end

      client.goaway(:internal_error, "payload")
    end
  end

  context ".settings_header" do
    it "encodes the settings frame in base64" do
      settings_header = described_class.settings_header(settings_frame[:payload])
      expect(f.generate(settings_frame)).to end_with(Base64.urlsafe_decode64(settings_header))
    end
  end
end
