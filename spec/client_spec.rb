# frozen_string_literal: true

require "helper"
require "shared_examples/connection"

describe HTTP2::Client do
  include FrameHelpers

  let(:f) { Framer.new }
  let(:client) do
    client = Client.new
    client << f.generate(settings_frame)
    client
  end

  describe "a connection" do
    class_exec(&CONNECTION_EXAMPLES)
    let(:conn) { Client.new }
    let(:connected_conn) { client }
  end

  describe "initialization and settings" do
    let(:client) { Client.new }
    it "should raise error if first frame is not settings" do
      (frame_types - [settings_frame]).each do |frame|
        conn = Client.new
        assert_raises(ProtocolError) { conn << f.generate(frame) }
        assert_predicate conn, :closed?
      end
    end

    it "should not raise error if first frame is SETTINGS" do
      client << f.generate(settings_frame)
      assert_equal :connected, client.state
      refute_predicate client, :closed?
    end

    it "should raise error if SETTINGS stream != 0" do
      frame = set_stream_id(f.generate(settings_frame), 0x1)
      assert_raises(ProtocolError) { client << frame }
    end

    it "should return odd stream IDs" do
      refute_predicate client.new_stream.id, :even?
    end

    it "should emit connection header and SETTINGS on new client connection" do
      frames = []
      client.on(:frame) { |bytes| frames << bytes }
      client.ping("12345678")

      assert_equal CONNECTION_PREFACE_MAGIC, frames[0]
      assert_equal :settings, f.parse(frames[1])[:type]
    end

    it "should initialize client with custom connection settings" do
      frames = []

      client = Client.new(settings_max_concurrent_streams: 200)
      client.on(:frame) { |bytes| frames << bytes }
      client.ping("12345678")

      frame = f.parse(frames[1])
      assert_equal :settings, frame[:type]
      assert_includes frame[:payload], [:settings_max_concurrent_streams, 200]
    end

    it "should initialize client when receiving server settings before sending ack" do
      frames = []
      client.on(:frame) { |bytes| frames << bytes }
      client << f.generate(settings_frame)

      assert_equal CONNECTION_PREFACE_MAGIC, frames[0]
      assert_equal :settings, f.parse(frames[1])[:type]
      ack_frame = f.parse(frames[2])
      assert_equal :settings, ack_frame[:type]
      assert ack_frame[:flags].anybits?(ACK)
    end
  end

  describe "settings synchronization" do
    let(:client) { Client.new }
    it "should reflect outgoing settings when ack is received" do
      assert_equal 4096, client.local_settings[:settings_header_table_size]
      client.settings(settings_header_table_size: 256, settings_initial_window_size: 100_000)
      assert_equal 4096, client.local_settings[:settings_header_table_size]

      stream = client.new_stream
      stream.send_frame headers_frame
      assert_equal DEFAULT_FLOW_WINDOW, client.local_settings[:settings_initial_window_size]
      assert_equal DEFAULT_FLOW_WINDOW, client.local_window
      assert_equal DEFAULT_FLOW_WINDOW, stream.local_window

      ack = { type: :settings, stream: 0, payload: [], flags: ACK }
      client << f.generate(ack)

      assert_equal 256, client.local_settings[:settings_header_table_size]
      assert_equal 100_000, client.local_settings[:settings_initial_window_size]
      assert_equal 100_000, client.local_window
      assert_equal 100_000, stream.local_window
    end

    it "should raise error if server enables SETTINGS_ENABLE_PUSH" do
      client << f.generate(settings_frame.merge(payload: [[:settings_enable_push, 0]]))
      assert_raises(ProtocolError) { client << f.generate(settings_frame.merge(payload: [[:settings_enable_push, 1]])) }
    end
  end

  describe "header table size" do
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
      assert_equal 0x20, headers[0][:payload].getbyte(0)
      refute_equal 0x20, headers[1][:payload].getbyte(0)

      peer = Decompressor.new
      peer.max_table_size = 0
      headers.each { |frame| assert_equal REQUEST_HEADERS, peer.decode(frame[:payload]) }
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
        assert_equal h, peer.decode(frame[:payload]).last(2)
      end
    end

    it "should accept header blocks with a table size update after local SETTINGS_HEADER_TABLE_SIZE reduction" do
      client = Client.new(settings_header_table_size: 256)
      client << peer_settings([])
      stream = client.new_stream
      stream.headers(REQUEST_HEADERS, end_stream: true)
      client << f.generate(type: :settings, stream: 0, payload: [], flags: ACK)
      assert_equal 256, client.local_settings[:settings_header_table_size]

      peer = Compressor.new
      peer.max_table_size = 256
      received = nil
      stream.on(:headers) { |h| received = h }
      client << response_headers(stream, peer.encode(RESPONSE_HEADERS + [%w[x-app shared]]))

      assert_equal RESPONSE_HEADERS + [%w[x-app shared]], received
    end

    it "should reject header blocks without a table size update after local SETTINGS_HEADER_TABLE_SIZE reduction" do
      client = Client.new(settings_header_table_size: 256)
      client << peer_settings([])
      stream = client.new_stream
      stream.headers(REQUEST_HEADERS, end_stream: true)
      client << f.generate(type: :settings, stream: 0, payload: [], flags: ACK)

      payload = Compressor.new.encode(RESPONSE_HEADERS)
      assert_raises(CompressionError) { client << response_headers(stream, payload) }
    end
  end

  describe "upgrade" do
    it "fails when client has already created streams" do
      client.new_stream
      assert_raises(HTTP2::Error::ProtocolError) { client.upgrade }
    end

    it "sends the preface" do
      called = false
      client.stub(:send_connection_preface, -> { called = true }) do
        client.upgrade
      end
      assert called
    end

    it "initializes the first stream in the half-closed state" do
      stream = client.upgrade
      assert_same :half_closed_local, stream.state
    end
  end

  describe "push" do
    it "should disallow client initiated push" do
      assert_raises(NoMethodError) do
        client.promise({}) {}
      end
    end

    unless defined?(RBS)
      # RBS detects type unsafety at runtime
      it "should raise error on PUSH_PROMISE against stream 0" do
        assert_raises(ProtocolError) do
          client << set_stream_id(f.generate(push_promise_frame), 0)
        end
      end
    end

    it "should raise error on PUSH_PROMISE against bogus stream" do
      assert_raises(ProtocolError) do
        client << set_stream_id(f.generate(push_promise_frame), 31_415)
      end
    end

    it "should raise error on PUSH_PROMISE against non-idle stream" do
      assert_raises(ProtocolError) do
        s = client.new_stream
        s.send_frame headers_frame

        client << set_stream_id(f.generate(push_promise_frame), s.id)
        client << set_stream_id(f.generate(push_promise_frame), s.id)
      end
    end

    it "should emit stream object for received PUSH_PROMISE" do
      s = client.new_stream
      s.send_frame headers_frame

      promise = nil
      client.on(:promise) { |stream| promise = stream }
      client << set_stream_id(f.generate(push_promise_frame), s.id)

      assert_equal 2, promise.id
      assert_equal :reserved_remote, promise.state
    end

    it "should emit promise headers for received PUSH_PROMISE" do
      header = nil
      s = client.new_stream
      s.send_frame headers_frame

      client.on(:promise) do |stream|
        stream.on(:promise_headers) do |h|
          header = h
        end
      end
      client << set_stream_id(f.generate(push_promise_frame), s.id)

      assert_kind_of Array, header
      # expect(header).to eq([%w(a b)])
    end

    it "should auto RST_STREAM promises against locally-RST stream" do
      s = client.new_stream
      s.send_frame headers_frame
      s.close

      frames = []
      client.stub(:send_frame, ->(frame) { frames << frame }) do
        client << set_stream_id(f.generate(push_promise_frame), s.id)
      end

      assert_equal :rst_stream, frames.first[:type]
      assert_equal 2, frames.first[:stream]
    end

    it "should raise error on PUSH_PROMISE when push is disabled" do
      client = Client.new(settings_enable_push: 0)
      client << f.generate(settings_frame)
      s = client.new_stream
      s.send_frame headers_frame

      err = assert_raises(ProtocolError) do
        client << set_stream_id(f.generate(push_promise_frame), s.id)
      end
      assert_match(/push promises are disabled/, err.message)
    end

    it "should raise error on PUSH_PROMISE against half-closed (remote) stream" do
      s = client.new_stream
      s.send_frame headers_frame
      client << f.generate(headers_frame.merge(stream: s.id, flags: END_HEADERS | END_STREAM,
                                               payload: Compressor.new.encode(RESPONSE_HEADERS)))
      assert_equal :half_closed_remote, s.state

      assert_raises(ProtocolError) do
        client << set_stream_id(f.generate(push_promise_frame), s.id)
      end
    end

    it "should refuse PUSH_PROMISE exceeding the local stream limit" do
      client = Client.new(settings_max_concurrent_streams: 2)
      client << f.generate(settings_frame)
      s = client.new_stream
      s.send_frame headers_frame

      promises = []
      client.on(:promise) { |stream| promises << stream }
      client << set_stream_id(f.generate(push_promise_frame), s.id)
      client << set_stream_id(f.generate(push_promise_frame.merge(promise_stream: 4)), s.id)

      frames = []
      client.stub(:send_frame, ->(frame) { frames << frame }) do
        client << set_stream_id(f.generate(push_promise_frame.merge(promise_stream: 6)), s.id)
      end
      assert_equal 1, frames.size
      assert_equal :rst_stream, frames.first[:type]
      assert_equal 6, frames.first[:stream]
      assert_equal :refused_stream, frames.first[:error]

      assert_equal [2, 4], promises.map(&:id)
    end
  end

  describe "frames received after a local RST_STREAM" do
    it "should ignore in-flight DATA frames without closing the connection" do
      stream = client.new_stream
      stream.send_frame headers_frame
      stream.close(:cancel)
      assert_equal :local_rst, stream.closed

      received = []
      stream.on(:data) { |chunk| received << chunk }
      sent = []
      client.on(:frame_sent) { |frame| sent << frame[:type] }

      client << f.generate(data_frame.merge(stream: stream.id, flags: 0))
      client << f.generate(data_frame.merge(stream: stream.id))

      assert_empty received
      refute_includes sent, :goaway
      assert_equal :connected, client.state

      # other streams are unaffected
      other = client.new_stream
      other.send_frame headers_frame
    end

    it "should ignore in-flight HEADERS (i.e. trailers) without closing the connection" do
      stream = client.new_stream
      stream.send_frame headers_frame
      client << f.generate(headers_frame.merge(stream: stream.id, payload: Compressor.new.encode([[":status", "200"]])))
      stream.close(:cancel)

      received = []
      stream.on(:headers) { |headers| received << headers }

      trailers = Compressor.new.encode([%w[grpc-status 1]])
      client << f.generate(headers_frame.merge(stream: stream.id, flags: END_HEADERS | END_STREAM, payload: trailers))

      assert_empty received
      assert_equal :connected, client.state
    end

    it "should count ignored DATA towards the connection flow-control window" do
      stream = client.new_stream
      stream.send_frame headers_frame
      stream.close(:cancel)

      payload = "x" * 1024
      local_window = client.local_window
      size = payload.bytesize # Framer#generate mutates the payload
      client << f.generate(data_frame.merge(stream: stream.id, flags: 0, payload: payload))
      assert_equal local_window - size, client.local_window
    end

    it "should ignore in-flight DATA exceeding the stream content-length" do
      stream = client.new_stream
      stream.send_frame headers_frame
      response_headers = Compressor.new.encode([[":status", "200"], %w[content-length 4]])
      client << f.generate(headers_frame.merge(stream: stream.id, payload: response_headers))
      client << f.generate(data_frame.merge(stream: stream.id, flags: 0, payload: "ab"))
      stream.close(:cancel)

      client << f.generate(data_frame.merge(stream: stream.id, flags: 0, payload: "cdefgh"))
      assert_equal :connected, client.state
    end

    it "should stop tracking the reset stream once it is no longer recently closed" do
      Timecop.freeze do
        reset = client.new_stream
        reset.send_frame headers_frame
        reset.close(:cancel)

        Timecop.freeze(10) # 10s from now
        recent_reset = client.new_stream
        recent_reset.send_frame headers_frame
        recent_reset.close(:cancel)

        # recently closed streams are purged when another stream closes, after 15 seconds
        Timecop.freeze(6) # 6s later, 16s in total
        other = client.new_stream
        other.send_frame headers_frame
        other.close(:cancel)

        # streams closed less than 15 seconds ago are still tracked
        client << f.generate(data_frame.merge(stream: recent_reset.id))

        assert_raises(ProtocolError) do
          client << f.generate(data_frame.merge(stream: reset.id))
        end
      end
    end
  end

  describe "alt-svc" do
    describe "received in the connection" do
      it "should emit :altsvc when receiving one" do
        client << f.generate(settings_frame)
        frame = nil
        client.on(:altsvc) do |f|
          frame = f
        end
        client << f.generate(altsvc_frame)
        assert_kind_of Hash, frame
      end
      it "should not emit :altsvc when the frame when contains no host" do
        client << f.generate(settings_frame)
        frame = nil
        client.on(:altsvc) do |f|
          frame = f
        end

        client << f.generate(altsvc_frame.merge(origin: nil))
        assert_nil frame
      end
    end
    describe "received in a stream" do
      it "should emit :altsvc" do
        s = client.new_stream
        s.send_frame headers_frame

        frame = nil
        s.on(:altsvc) { |f| frame = f }

        client << set_stream_id(f.generate(altsvc_frame.merge(origin: nil)), s.id)

        assert_kind_of Hash, frame
      end
      it "should not emit :alt_svc when the frame when contains a origin" do
        s = client.new_stream
        s.send_frame headers_frame

        frame = nil
        s.on(:altsvc) { |f| frame = f }

        client << set_stream_id(f.generate(altsvc_frame), s.id)

        assert_nil frame
      end
    end
  end

  describe "origin" do
    let(:orig_frame) { origin_frame.merge(payload: %w[https://www.google.com https://www.youtube.com]) }
    describe "received in the connection" do
      it "should emit :origin when receiving one" do
        client << f.generate(settings_frame)
        origins = []
        client.on(:origin) do |origin|
          origins << origin
        end
        client << f.generate(orig_frame)
        assert_includes origins, "https://www.google.com"
        assert_includes origins, "https://www.youtube.com"
      end
      describe "initialized as h2c" do
        it "should be ignored" do
          client.upgrade
          origins = []
          client.on(:origin) do |origin|
            origins << origin
          end
          client << f.generate(orig_frame)
          assert_empty origins
        end
      end
      describe "when receiving a reserved flag" do
        let(:orig_frame) { origin_frame.merge(flags: RESERVED) }
        it "should be ignored" do
          client << f.generate(settings_frame)
          origins = []
          client.on(:origin) do |origin|
            origins << origin
          end
          client << f.generate(orig_frame)
          assert_empty origins
        end
      end
    end
    describe "received in a stream" do
      unless defined?(RBS)
        it "should be ignored" do
          s = client.new_stream
          s.send_frame headers_frame

          client << set_stream_id(f.generate(orig_frame), s.id)
        end
      end
    end
  end

  describe "connection management" do
    let(:conn) { Client.new }
    it "should send GOAWAY frame on connection error" do
      stream = conn.new_stream

      frames = []
      conn.stub(:encode, lambda { |frame|
        frames << frame
        [frame]
      }) do
        assert_raises(ProtocolError) { conn << f.generate(data_frame) }
      end

      assert_equal(%i[settings goaway], frames.map { |frame| frame[:type] })
      assert_equal stream.id, frames.last[:last_stream]
      assert_equal :protocol_error, frames.last[:error]
    end
  end

  describe "stream management" do
    it "should process connection management frames after GOAWAY" do
      stream = client.new_stream
      stream.send_frame headers_frame
      client << f.generate(goaway_frame)
      client << f.generate(push_promise_frame)
      assert_equal 1, client.active_stream_count
    end

    it "should deliver response headers for a stream the GOAWAY promised to finish" do
      stream = client.new_stream # id 1
      stream.send_frame headers_frame

      received = nil
      stream.on(:headers) { |h| received = h }

      # GOAWAY (last_stream: 2) covers this stream (id 1), so the server
      # promised to finish it: its response, arriving after the GOAWAY, must
      # still be delivered rather than dropped once the connection is :closed.
      client << f.generate(goaway_frame)
      client << f.generate(headers_frame.merge(payload: Compressor.new.encode(RESPONSE_HEADERS)))

      assert_equal RESPONSE_HEADERS, received
    end

    it "should drop response headers for a stream the GOAWAY refused" do
      client << f.generate(goaway_frame) # last_stream: 2

      opened = false
      client.on(:stream) { opened = true }

      # A stream beyond last_stream_id (id 5) was refused and never processed;
      # its (unexpected) headers must not open a stream on the closed connection.
      client << f.generate(headers_frame.merge(stream: 5, payload: Compressor.new.encode(RESPONSE_HEADERS)))

      assert_same false, opened
      assert_equal 0, client.active_stream_count
    end

    it "should drop response headers for a stream it no longer tracks once closed" do
      stream = client.new_stream
      stream.send_frame headers_frame
      stream.close # locally reset: no longer tracked

      client << f.generate(goaway_frame) # nothing left to drain: :closed
      assert_predicate client, :closed?

      # Response HEADERS racing the local reset must not kill the closed
      # connection.
      client << f.generate(headers_frame.merge(payload: Compressor.new.encode(RESPONSE_HEADERS)))
      assert_predicate client, :closed?
    end
  end

  describe "graceful shutdown (GOAWAY)" do
    it "should keep the connection operating for in-flight streams after a graceful GOAWAY" do
      stream = client.new_stream
      stream.send_frame headers_frame

      client << f.generate(goaway_frame)
      assert_predicate client, :closing?
      # closed? reports "no new work" from GOAWAY receipt on, as it always did.
      assert_predicate client, :closed?

      # Connection-level flow control must keep working while closing.
      client << f.generate(window_update_frame.merge(stream: 0, increment: 1000))
      assert_equal DEFAULT_FLOW_WINDOW + 1000, client.remote_window
    end

    it "should ack SETTINGS and answer PING while closing" do
      stream = client.new_stream
      stream.send_frame headers_frame

      client << f.generate(goaway_frame)

      acks = []
      client.on(:frame_sent) { |frame| acks << frame[:type] if frame[:flags].anybits?(ACK) }

      client << f.generate(settings_frame)
      client << f.generate(ping_frame)

      assert_equal %i[settings ping], acks
    end

    it "should deliver in-flight streams' responses and discard untracked ones' while closing" do
      finished = client.new_stream
      finished.send_frame headers_frame
      finished.close # locally reset: no longer tracked

      survivor = client.new_stream
      survivor.send_frame headers_frame.merge(stream: survivor.id)

      received = nil
      survivor.on(:headers) { |headers| received = headers }

      client << f.generate(goaway_frame.merge(last_stream: survivor.id))
      assert_predicate client, :closing?

      # One read, two responses: HEADERS racing the local reset must not
      # kill the closing connection, and discarding them (decoded, so the
      # compression state stays intact) must not defer the survivor's.
      compressor = Compressor.new
      reset_response = f.generate(headers_frame.merge(payload: compressor.encode(RESPONSE_HEADERS)))
      survivor_response = f.generate(headers_frame.merge(stream: survivor.id,
                                                         payload: compressor.encode(RESPONSE_HEADERS)))
      client << (reset_response + survivor_response)

      assert_equal RESPONSE_HEADERS, received
      assert_predicate client, :closing?

      client << f.generate(rst_stream_frame.merge(stream: survivor.id))
      assert_predicate client, :closed?
    end

    it "should not resurrect a finished stream on a late PRIORITY while closing" do
      finished = client.new_stream
      finished.send_frame headers_frame
      finished.close # locally reset: no longer tracked

      survivor = client.new_stream
      survivor.send_frame headers_frame.merge(stream: survivor.id)

      client << f.generate(goaway_frame.merge(last_stream: survivor.id))
      assert_predicate client, :closing?

      opened = false
      client.on(:stream) { opened = true }
      client << f.generate(priority_frame.merge(stream: finished.id))
      assert_same false, opened

      # A resurrected phantom stream would also hold the drain open.
      client << f.generate(rst_stream_frame.merge(stream: survivor.id))
      refute_predicate client, :closing?
      assert_predicate client, :closed?
    end

    it "should not deliver HEADERS that would open a new stream while closing" do
      client.new_stream.send_frame headers_frame

      opened = false
      client.on(:stream) { opened = true }

      client << f.generate(goaway_frame)
      client << f.generate(headers_frame.merge(stream: 5, payload: Compressor.new.encode(RESPONSE_HEADERS)))

      assert_same false, opened
      assert_equal 1, client.active_stream_count
    end

    it "should not let HEADERS on an unpromised push stream open it while closing" do
      stream = client.new_stream
      stream.send_frame headers_frame
      second = client.new_stream
      second.send_frame headers_frame.merge(stream: second.id)

      client << f.generate(goaway_frame.merge(last_stream: second.id))

      opened = false
      client.on(:stream) { opened = true }
      client << f.generate(headers_frame.merge(stream: 2, payload: Compressor.new.encode(RESPONSE_HEADERS)))

      assert_same false, opened

      client << f.generate(rst_stream_frame.merge(stream: stream.id))
      client << f.generate(rst_stream_frame.merge(stream: second.id))
      assert_predicate client, :closed?
    end

    it "should not wait for streams the GOAWAY refused" do
      promised = client.new_stream
      promised.send_frame headers_frame
      refused = client.new_stream
      refused.send_frame headers_frame.merge(stream: refused.id)

      client << f.generate(goaway_frame.merge(last_stream: promised.id))
      assert_predicate client, :closing?

      # The refused stream (above last_stream_id) never completes; only the
      # promised one holds the drain open.
      client << f.generate(rst_stream_frame.merge(stream: promised.id))
      assert_predicate client, :closed?
    end

    it "should report closed when only idle or reserved streams remain" do
      client << f.generate(priority_frame.merge(stream: 2)) # idle, never completes

      client << f.generate(goaway_frame)

      assert_predicate client, :closed?
    end

    it "should not wait for an undelivered push promise" do
      stream = client.new_stream
      stream.send_frame headers_frame
      client << f.generate(push_promise_frame) # reserves stream 2, never delivered

      client << f.generate(goaway_frame)
      assert_predicate client, :closing?

      client << f.generate(rst_stream_frame.merge(stream: stream.id))
      assert_predicate client, :closed?
    end

    it "should close once the last in-flight stream finishes" do
      stream = client.new_stream
      stream.send_frame headers_frame

      client << f.generate(goaway_frame)
      client << f.generate(rst_stream_frame.merge(stream: stream.id))

      refute_predicate client, :closing?
      assert_predicate client, :closed?
    end

    it "should close when a subsequent GOAWAY reports an error while closing" do
      client.new_stream.send_frame headers_frame
      client << f.generate(goaway_frame)
      assert_predicate client, :closing?

      client << f.generate(goaway_frame.merge(error: :internal_error))
      assert_predicate client, :closed?
    end
  end

  describe "framing" do
    it "should buffer incomplete frames" do
      frame = f.generate(window_update_frame.merge(stream: 0, increment: 1000))
      client << frame
      assert_equal DEFAULT_FLOW_WINDOW + 1000, client.remote_window

      client << frame.slice!(0, 1)
      client << frame
      assert_equal DEFAULT_FLOW_WINDOW + 2000, client.remote_window
    end

    describe "HEADERS on streams which were not opened" do
      let(:response) { headers_frame.merge(payload: Compressor.new.encode(RESPONSE_HEADERS)) }

      it "should raise error on HEADERS for an odd stream the client did not open" do
        err = assert_raises(ProtocolError) { client << f.generate(response.merge(stream: 1)) }
        assert_match(/unopened stream/, err.message)
      end

      it "should raise error on HEADERS for an even stream which was not promised" do
        err = assert_raises(ProtocolError) { client << f.generate(response.merge(stream: 2)) }
        assert_match(/unopened stream/, err.message)
      end

      it "should raise error on HEADERS for a stream the client created, but did not send HEADERS for yet" do
        stream = client.new_stream
        err = assert_raises(ProtocolError) { client << f.generate(response.merge(stream: stream.id)) }
        assert_match(/unopened stream/, err.message)
      end

      it "should not let the server take over stream ids the client will use next" do
        assert_raises(ProtocolError) { client << f.generate(response.merge(stream: 1)) }
        assert_empty client.instance_variable_get(:@streams)
      end

      it "should accept HEADERS for a stream the client opened" do
        stream = client.new_stream
        stream.send_frame headers_frame
        headers = nil
        stream.on(:headers) { |h| headers = h }

        client << f.generate(response.merge(stream: stream.id))
        assert_equal RESPONSE_HEADERS, headers
      end

      it "should accept HEADERS for a promised stream" do
        stream = client.new_stream
        stream.send_frame headers_frame
        promise = nil
        client.on(:promise) { |s| promise = s }
        client << f.generate(push_promise_frame.merge(stream: stream.id, promise_stream: 2,
                                                      payload: Compressor.new.encode(REQUEST_HEADERS)))

        client << f.generate(response.merge(stream: 2))
        refute_nil promise
      end
    end

    describe "#verify_pseudo_headers" do
      def verify(headers)
        client.__send__(:verify_pseudo_headers, headers_frame.merge(payload: headers))
      end

      it "should accept a response with :status as its only pseudo-header" do
        verify(RESPONSE_HEADERS)
        verify([%w[:status 200], %w[x-foo bar]])
      end

      it "should accept header blocks which were not decoded yet" do
        verify(Compressor.new.encode(RESPONSE_HEADERS))
      end

      it "should raise error on a response without :status" do
        err = assert_raises(ProtocolError) { verify([%w[x-foo bar]]) }
        assert_match(/invalid pseudo-headers/, err.message)
        err = assert_raises(ProtocolError) { verify([]) }
        assert_match(/invalid pseudo-headers/, err.message)
      end

      it "should raise error on a response with request pseudo-headers" do
        err = assert_raises(ProtocolError) { verify(REQUEST_HEADERS) }
        assert_match(/invalid pseudo-headers/, err.message)
        err = assert_raises(ProtocolError) { verify([*RESPONSE_HEADERS, %w[:method GET]]) }
        assert_match(/invalid pseudo-headers/, err.message)
      end

      it "should raise error on a response with an empty :path" do
        err = assert_raises(ProtocolError) { verify([*RESPONSE_HEADERS, [":path", ""]]) }
        assert_match(/path is empty/, err.message)
      end
    end

    it "should decompress header blocks regardless of stream state" do
      req_headers = [
        %w[:status 200],
        %w[x-my-header first]
      ]

      cc = Compressor.new
      stream = client.new_stream
      stream.send_frame headers_frame
      headers = headers_frame.merge(stream: stream.id)
      headers[:payload] = cc.encode(req_headers)

      headers_received = nil
      client.on(:stream) { |stream| stream.on(:headers) { |h| headers_received = h } }

      client << f.generate(headers)
      assert_equal req_headers, headers_received
    end

    it "should decode non-contiguous header blocks" do
      req_headers = [
        %w[:status 200],
        %w[x-my-header first]
      ]

      cc = Compressor.new
      stream = client.new_stream
      stream.send_frame headers_frame
      h1 = headers_frame
      h2 = continuation_frame

      # Header block fragment might not complete for decompression
      payload = cc.encode(req_headers)
      h1[:payload] = payload.slice!(0, payload.size / 2) # first half
      h1[:stream] = stream.id
      h1[:flags] = 0

      h2[:payload] = payload # the remaining
      h2[:stream] = stream.id

      headers_received = nil
      client.on(:stream) { |stream| stream.on(:headers) { |h| headers_received = h } }

      client << f.generate(h1)
      client << f.generate(h2)
      assert_equal req_headers, headers_received
    end
  end

  describe "#send (deprecated)" do
    it "should emit a deprecation warning and send the frame" do
      frames = []
      client.on(:frame) { |bytes| frames << bytes }

      _, err = capture_io { client.send settings_frame }

      assert_match(/Client#send is deprecated/, err)
      refute_empty frames
    end
  end

  describe "API" do
    it ".goaway should generate GOAWAY frame with last processed stream ID" do
      stream = client.new_stream
      stream.send_frame headers_frame

      frames = []
      client.stub(:send_frame, ->(frame) { frames << frame }) do
        client.goaway(:internal_error, "payload")
      end

      assert_equal 1, frames.size
      assert_equal :goaway, frames.first[:type]
      assert_equal 1, frames.first[:last_stream]
      assert_equal :internal_error, frames.first[:error]
      assert_equal "payload", frames.first[:payload]
    end
  end

  describe ".settings_header" do
    it "encodes the settings frame in base64" do
      settings_header = Client.settings_header(settings_frame[:payload])
      assert f.generate(settings_frame).end_with?(Base64.urlsafe_decode64(settings_header))
    end
  end
end
