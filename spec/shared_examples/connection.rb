# frozen_string_literal: true

# evaluated in a describe block, which defines :conn and :connected_conn
CONNECTION_EXAMPLES = proc do
  let(:f) { Framer.new }

  describe "settings synchronization" do
    it "should reflect incoming settings when SETTINGS is received" do
      assert_equal 4096, conn.remote_settings[:settings_header_table_size]
      settings = settings_frame
      settings[:payload] = [[:settings_header_table_size, 256]]

      conn << f.generate(settings)

      assert_equal 256, conn.remote_settings[:settings_header_table_size]
    end

    it "should send SETTINGS ACK when SETTINGS is received" do
      settings = settings_frame
      settings[:payload] = [[:settings_header_table_size, 256]]

      # We should expect two frames here (append .twice) - one for the connection setup, and one for the settings ack.
      frames = []
      conn.stub(:send_frame, ->(frame) { frames << frame }) do
        conn << f.generate(settings)
      end

      frame = frames.last
      assert_equal :settings, frame[:type]
      assert_equal ACK, frame[:flags]
      assert_equal [], frame[:payload]
    end

    it "should raise error on invalid SETTINGS_INITIAL_WINDOW_SIZE" do
      settings = settings_frame
      settings[:payload] = [[:settings_initial_window_size, 0x80000000]]

      assert_raises(FlowControlError) { connected_conn << f.generate(settings) }
    end

    it "should raise error on invalid SETTINGS_MAX_FRAME_SIZE" do
      settings = settings_frame
      settings[:payload] = [[:settings_max_frame_size, 16_383]]

      err = assert_raises(ProtocolError) { connected_conn << f.generate(settings) }
      assert_match(/settings_max_frame_size/, err.message)
    end
  end

  describe "flow control" do
    it "should initialize to default flow window" do
      assert_equal DEFAULT_FLOW_WINDOW, conn.remote_window
    end

    it "should update connection and stream windows on SETTINGS" do
      settings = settings_frame
      data = data_frame
      settings[:payload] = [[:settings_initial_window_size, 1024]]
      data[:payload] = "x" * 2048

      stream = conn.new_stream

      stream.send_frame headers_frame
      stream.send_frame data
      assert_equal DEFAULT_FLOW_WINDOW - 2048, stream.remote_window
      assert_equal DEFAULT_FLOW_WINDOW - 2048, conn.remote_window

      conn << f.generate(settings)

      # connection window size can only be updated through WINDOW_UPDATE
      assert_equal DEFAULT_FLOW_WINDOW - 2048, conn.remote_window
      assert_equal(-1024, stream.remote_window)
    end

    it "should initialize streams with window specified by peer" do
      settings = settings_frame
      settings[:payload] = [[:settings_initial_window_size, 1024]]

      conn << f.generate(settings)
      assert_equal 1024, conn.new_stream.remote_window
    end

    it "should observe connection flow control" do
      settings = settings_frame
      data = data_frame
      settings[:payload] = [[:settings_max_frame_size, 65_535]]

      conn << f.generate(settings)
      s1 = conn.new_stream
      s2 = conn.new_stream

      s1.send_frame headers_frame
      s1.send_frame data.merge(payload: "x" * 65_000)
      assert_equal 535, conn.remote_window

      s2.send_frame headers_frame
      s2.send_frame data.merge(payload: "x" * 635)
      assert_equal 0, conn.remote_window
      assert_equal 100, conn.buffered_amount

      conn << f.generate(window_update_frame.merge(stream: 0, increment: 1000))
      assert_equal 0, conn.buffered_amount
      assert_equal 900, conn.remote_window
    end

    it "should update window when data received is over half of the maximum local window size" do
      settings = settings_frame
      data = data_frame
      conn = Client.new(settings_initial_window_size: 500)

      conn.receive f.generate(settings)
      s1 = conn.new_stream
      s2 = conn.new_stream

      s1.send_frame headers_frame
      s2.send_frame headers_frame
      frames = []
      conn.stub(:send_frame, ->(frame) { frames << frame }) do
        conn.receive f.generate(data.merge(payload: "x" * 200, stream: s1.id))
        conn.receive f.generate(data.merge(payload: "x" * 200, stream: s2.id))
      end
      assert_equal 1, frames.size
      frame = frames.first
      assert_equal :window_update, frame[:type]
      assert_equal 0, frame[:stream]
      assert_equal 400, frame[:increment]
      assert_equal 300, s1.local_window
      assert_equal 300, s2.local_window
      assert_equal 500, conn.local_window
    end
  end

  describe "connection management" do
    it "should respond to PING frames" do
      conn << f.generate(settings_frame)
      frames = []
      conn.stub(:send_frame, ->(frame) { frames << frame }) do
        conn << f.generate(ping_frame)
      end
      assert_equal 1, frames.size
      frame = frames.first
      assert_equal :ping, frame[:type]
      assert_equal ACK, frame[:flags]
      assert_equal "12345678", frame[:payload]
    end

    it "should fire callback on PONG" do
      conn << f.generate(settings_frame)

      pong = nil
      conn.ping("12345678") { |d| pong = d }
      conn << f.generate(pong_frame)
      assert_equal "12345678", pong
    end

    it "should fire callback on receipt of GOAWAY" do
      last_stream, payload, error = nil
      conn << f.generate(settings_frame)
      conn.on(:goaway) do |s, e, p|
        last_stream = s
        error = e
        payload = p
      end
      conn << f.generate(goaway_frame.merge(last_stream: 17, payload: "test"))

      assert_equal 17, last_stream
      assert_equal :no_error, error
      assert_equal "test", payload

      assert_predicate conn, :closed?
    end

    it "should raise error when opening new stream after sending GOAWAY" do
      conn.goaway
      assert_predicate conn, :closed?

      assert_raises(ConnectionClosed) { conn.new_stream }
    end

    it "should raise error when opening new stream after receiving GOAWAY" do
      conn << f.generate(settings_frame)
      conn << f.generate(goaway_frame)
      assert_raises(ConnectionClosed) { conn.new_stream }
    end

    it "should drain in-flight streams after receiving a graceful GOAWAY" do
      stream = connected_conn.new_stream
      stream.send_frame headers_frame

      connected_conn << f.generate(goaway_frame)
      assert_predicate connected_conn, :closing?

      # Connection-level frames keep being processed while closing.
      connected_conn << f.generate(window_update_frame.merge(stream: 0, increment: 1000))
      assert_equal DEFAULT_FLOW_WINDOW + 1000, connected_conn.remote_window

      # ... and so do frames for the streams being drained.
      received = nil
      stream.on(:data) { |data| received = data }
      connected_conn << f.generate(data_frame.merge(stream: stream.id))
      assert_equal "text", received

      assert_raises(ConnectionClosed) { connected_conn.new_stream }

      stream.close
      refute_predicate connected_conn, :closing?
      assert_predicate connected_conn, :closed?
    end

    it "should close immediately on GOAWAY with an error code" do
      connected_conn.new_stream

      connected_conn << f.generate(goaway_frame.merge(error: :internal_error))

      assert_predicate connected_conn, :closed?
    end

    it "should not raise error when receiving connection management frames immediately after emitting goaway" do
      conn.goaway
      assert_predicate conn, :closed?

      conn << f.generate(settings_frame)
      conn << f.generate(ping_frame)
    end

    it "should ignore additional goaway" do
      conn << f.generate(settings_frame)

      conn.goaway
      assert_predicate conn, :closed?

      conn << f.generate(goaway_frame)
    end

    it "should raise error on frame for invalid stream ID" do
      conn << f.generate(settings_frame)

      assert_raises(ProtocolError) do
        conn << f.generate(data_frame.merge(stream: 31))
      end
    end

    it "should raise error on PING with non-zero stream ID" do
      assert_raises(ProtocolError) do
        connected_conn << set_stream_id(f.generate(ping_frame), 1)
      end
    end

    it "should send GOAWAY when a stream is reset with a protocol error" do
      sent = []
      connected_conn.on(:frame_sent) { |frame| sent << frame[:type] }

      stream = connected_conn.new_stream
      stream.send_frame headers_frame
      stream.send_frame rst_stream_frame.merge(error: :protocol_error)

      assert_includes sent, :rst_stream
      assert_includes sent, :goaway
      assert_predicate connected_conn, :closed?
    end

    it "should raise error on frames received long after the connection was closed" do
      Timecop.freeze do
        connected_conn.goaway

        Timecop.freeze(10) # 10s from now
        connected_conn << f.generate(settings_frame)

        Timecop.freeze(6) # 6s later, 16s in total
        assert_raises(ProtocolError) { connected_conn << f.generate(settings_frame) }
      end
    end

    it "should raise connection error on unexpected errors while processing frames" do
      connected_conn.on(:frame_received) { raise "unexpected" }

      err = assert_raises(ProtocolError) { connected_conn << f.generate(ping_frame) }
      assert_equal "unexpected", err.message
      assert_predicate connected_conn, :closed?
    end

    it "should allow to change the frame size" do
      buffer = []
      conn.on(:frame) do |bytes|
        buffer << bytes
      end
      stream1 = conn.new_stream
      stream1.send_frame headers_frame

      # splits big data
      size = buffer.size
      stream1.data("a" * 16_385)
      assert_equal size + 2, buffer.size

      conn << f.generate(settings_frame.merge(payload: [[:settings_max_frame_size, 65_536]]))

      stream2 = conn.new_stream
      stream2.send_frame headers_frame
      size = buffer.size
      stream2.data("a" * 16_385, end_stream: false)
      assert_equal size + 1, buffer.size
    end
  end

  describe "stream management" do
    it "should initialize to default stream limit (100)" do
      assert_equal 100, conn.local_settings[:settings_max_concurrent_streams]
    end

    it "should change stream limit to received SETTINGS value" do
      conn << f.generate(settings_frame)
      assert_equal 10, conn.remote_settings[:settings_max_concurrent_streams]
    end

    it "should count open streams against stream limit" do
      s = conn.new_stream
      assert_equal 0, conn.active_stream_count
      s.receive headers_frame
      assert_equal 1, conn.active_stream_count
    end

    it "should not count reserved streams against stream limit" do
      s1 = conn.new_stream
      s1.receive push_promise_frame
      assert_equal 0, conn.active_stream_count

      s2 = conn.new_stream
      s2.send_frame push_promise_frame
      assert_equal 0, conn.active_stream_count

      s3 = conn.new_stream
      s3.send_frame push_promise_frame
      assert_equal 0, conn.active_stream_count

      # transition to half closed
      s1.receive headers_frame
      s2.send_frame headers_frame
      s3.send_frame rst_stream_frame
      assert_equal 2, conn.active_stream_count

      # transition to closed
      s1.receive data_frame
      s2.send_frame data_frame
      assert_equal 0, conn.active_stream_count

      assert_predicate s1, :closed?
      assert_predicate s2, :closed?
      assert_predicate s3, :closed?
    end

    it "should not exceed stream limit set by peer" do
      conn << f.generate(settings_frame)

      10.times do
        s = conn.new_stream
        s.send_frame headers_frame
      end

      assert_raises(StreamLimitExceeded) { conn.new_stream }
    end

    it "should not limit locally-initiated streams to the local stream limit" do
      settings = settings_frame
      settings[:payload] = [[:settings_max_concurrent_streams, 200]]
      conn << f.generate(settings)

      limit = conn.local_settings[:settings_max_concurrent_streams]

      (limit + 50).times do
        s = conn.new_stream
        s.send_frame headers_frame
      end

      assert_equal limit + 50, conn.active_stream_count
    end

    it "should initialize idle stream on PRIORITY frame" do
      conn << f.generate(settings_frame)

      stream = nil
      conn.on(:stream) { |s| stream = s }
      conn << f.generate(priority_frame)

      assert_nil stream
      # expect(conn.instance_variable_get(:@streams)).to be_empty
      # expect(conn.instance_variable_get(:@idle_stream_priorities)[1]).to eq(
      #   weight: 20, dependency: 0, exclusive: false
      # )
    end

    it "should raise error on PRIORITY frame for idle stream depending on itself" do
      err = assert_raises(ProtocolError) do
        connected_conn << f.generate(priority_frame.merge(dependency: 1))
      end
      assert_match(/depend on itself/, err.message)
    end

    it "should raise error on WINDOW_UPDATE frame for idle stream" do
      err = assert_raises(ProtocolError) do
        connected_conn << f.generate(window_update_frame.merge(stream: 1))
      end
      assert_match(/WINDOW_UPDATE on idle stream/, err.message)
    end

    it "should raise error on RST_STREAM frame for idle stream" do
      err = assert_raises(ProtocolError) do
        connected_conn << f.generate(rst_stream_frame)
      end
      assert_match(/RST_STREAM on idle stream/, err.message)
    end

    it "should ignore RST_STREAM and WINDOW_UPDATE frames for recently closed streams" do
      stream = connected_conn.new_stream
      stream.send_frame headers_frame.merge(flags: END_HEADERS | END_STREAM)
      stream.receive headers_frame.merge(flags: END_HEADERS | END_STREAM)
      assert_predicate stream, :closed?

      connected_conn << f.generate(rst_stream_frame.merge(stream: stream.id))
      connected_conn << f.generate(window_update_frame.merge(stream: stream.id))
      refute_predicate connected_conn, :closed?
    end
  end

  describe "framing" do
    let(:conn) { connected_conn }

    it "should chain continuation frames" do
      headers = headers_frame
      headers[:flags] = 0
      continuation = continuation_frame
      continuation[:stream] = headers[:stream]
      continuation[:flags] = 0

      conn << f.generate(headers)
      conn << f.generate(continuation)
      assert_predicate conn.active_stream_count, :zero? # stream not open yet
    end

    it "should refuse continuation frames which overflow the max frame size" do
      max_frame_size = connected_conn.local_settings[:settings_max_frame_size]

      headers = headers_frame
      headers[:flags] = 0

      conn << f.generate(headers)
      assert_raises(ProtocolError) do
        max_frame_size.times do
          continuation = continuation_frame
          continuation[:stream] = headers[:stream]
          continuation[:flags] = 0
          conn << f.generate(continuation)
        end
      end
    end

    it "should require that split header blocks are a contiguous sequence" do
      headers = headers_frame
      headers[:flags] = 0

      conn << f.generate(headers)
      (frame_types - [continuation_frame]).each do |frame|
        assert_raises(ProtocolError) { conn << f.generate(frame) }
      end
    end

    it "should require that split promise blocks are a contiguous sequence" do
      headers = push_promise_frame
      headers[:flags] = 0

      conn << f.generate(headers)
      (frame_types - [continuation_frame]).each do |frame|
        assert_raises(ProtocolError) { conn << f.generate(frame) }
      end
    end

    it "should ignore frames of unknown type" do
      bytes = f.generate(ping_frame)
      bytes.setbyte(3, 42) # unknown frame type

      conn.stub(:send_frame, ->(frame) { flunk "unexpected #{frame[:type]} frame" }) do
        conn << bytes
      end
      refute_predicate conn, :closed?
    end

    it "should raise error on frames of unknown type in the middle of a header block" do
      headers = headers_frame
      headers[:flags] = 0
      bytes = f.generate(ping_frame)
      bytes.setbyte(3, 42) # unknown frame type

      conn << f.generate(headers)
      assert_raises(ProtocolError) { conn << bytes }
    end

    unless defined?(RBS)
      it "should raise compression error when headers can't be encoded" do
        stream = conn.new_stream

        assert_raises(CompressionError) { stream.headers([["x-custom", 1]]) }
      end
    end

    it "should raise connection error on decode of invalid frame" do
      frame = f.generate(data_frame) # Receiving DATA on unopened stream 1 is an error.
      # Connection errors emit protocol error frames
      assert_raises(ProtocolError) { conn << frame }
    end

    it "should emit encoded frames via on(:frame)" do
      bytes = nil
      conn.on(:frame) { |d| bytes = d }
      conn.settings(settings_max_concurrent_streams: 10,
                    settings_initial_window_size: 0x7fffffff)

      assert_equal f.generate(settings_frame), bytes
    end

    it "should compress stream headers" do
      conn.on(:frame) do |bytes|
        refute_includes bytes, "get"
        refute_includes bytes, "http"
        refute_includes bytes, "www.example.org" # should be huffman encoded
      end

      stream = conn.new_stream
      stream.headers({
                       ":method" => "get",
                       ":scheme" => "http",
                       ":authority" => "www.example.org",
                       ":path" => "/resource"
                     })
    end

    it "should generate CONTINUATION if HEADERS is too long" do
      headers = []
      conn.on(:frame) do |bytes|
        # bytes[3]: frame's type field
        headers << f.parse(bytes) if [1, 5, 9].include?(bytes[3].ord)
      end

      stream = conn.new_stream
      stream.headers({
                       ":method" => "get",
                       ":scheme" => "http",
                       ":authority" => "www.example.org",
                       ":path" => "/resource",
                       "custom" => "q" * 44_000
                     }, end_stream: true)
      assert_equal 3, headers.size
      assert_equal :headers, headers[0][:type]
      assert_equal :continuation, headers[1][:type]
      assert_equal :continuation, headers[2][:type]
      assert_equal END_STREAM, headers[0][:flags]
      assert_equal 0, headers[1][:flags]
      assert_equal END_HEADERS, headers[2][:flags]
    end

    it "should not generate CONTINUATION if HEADERS fits exactly in a frame" do
      headers = []
      conn.on(:frame) do |bytes|
        # bytes[3]: frame's type field
        headers << f.parse(bytes) if [1, 5, 9].include?(bytes[3].ord)
      end

      stream = conn.new_stream
      stream.headers({
                       ":method" => "get",
                       ":scheme" => "http",
                       ":authority" => "www.example.org",
                       ":path" => "/resource",
                       "custom" => "q" * 18_682 # this number should be updated when Huffman table is changed
                     }, end_stream: true)
      assert_equal conn.remote_settings[:settings_max_frame_size], headers[0][:length]
      assert_equal 1, headers.size
      assert_equal :headers, headers[0][:type]
      assert headers[0][:flags].anybits?(END_HEADERS)
      assert headers[0][:flags].anybits?(END_STREAM)
    end

    it "should not generate CONTINUATION if HEADERS fits exactly in a frame" do
      headers = []
      conn.on(:frame) do |bytes|
        # bytes[3]: frame's type field
        headers << f.parse(bytes) if [1, 5, 9].include?(bytes[3].ord)
      end

      stream = conn.new_stream
      stream.headers({
                       ":method" => "get",
                       ":scheme" => "http",
                       ":authority" => "www.example.org",
                       ":path" => "/resource",
                       "custom" => "q" * 18_682 # this number should be updated when Huffman table is changed
                     }, end_stream: true)
      assert_equal conn.remote_settings[:settings_max_frame_size], headers[0][:length]
      assert_equal 1, headers.size
      assert_equal :headers, headers[0][:type]
      assert headers[0][:flags].anybits?(END_HEADERS)
      assert headers[0][:flags].anybits?(END_STREAM)
    end

    it "should generate CONTINUATION if HEADERS exceed the max payload by one byte" do
      headers = []
      conn.on(:frame) do |bytes|
        headers << f.parse(bytes) if [1, 5, 9].include?(bytes[3].ord)
      end

      stream = conn.new_stream
      stream.headers({
                       ":method" => "get",
                       ":scheme" => "http",
                       ":authority" => "www.example.org",
                       ":path" => "/resource",
                       "custom" => "q" * 18_683 # this number should be updated when Huffman table is changed
                     }, end_stream: true)
      assert_equal conn.remote_settings[:settings_max_frame_size], headers[0][:length]
      assert_equal 1, headers[1][:length]
      assert_equal 2, headers.size
      assert_equal :headers, headers[0][:type]
      assert_equal :continuation, headers[1][:type]
      assert_equal END_STREAM, headers[0][:flags]
      assert_equal END_HEADERS, headers[1][:flags]
    end
  end
  describe "API" do
    it ".settings should emit SETTINGS frames" do
      frames = []
      conn.stub(:send_frame, ->(frame) { frames << frame }) do
        conn.settings(settings_max_concurrent_streams: 10,
                      settings_initial_window_size: 0x7fffffff)
      end
      assert_equal 1, frames.size
      frame = frames.first
      assert_equal :settings, frame[:type]
      assert_equal [
        [:settings_max_concurrent_streams, 10],
        [:settings_initial_window_size, 0x7fffffff]
      ], frame[:payload].to_a
      assert_equal 0, frame[:stream]
    end

    it ".ping should generate PING frames" do
      frames = []
      conn.stub(:send_frame, ->(frame) { frames << frame }) do
        conn.ping("somedata")
      end
      assert_equal 1, frames.size
      frame = frames.first
      assert_equal :ping, frame[:type]
      assert_equal "somedata", frame[:payload]
    end

    it ".window_update should emit WINDOW_UPDATE frames" do
      frames = []
      conn.stub(:send_frame, ->(frame) { frames << frame }) do
        conn.window_update(20)
      end
      assert_equal 1, frames.size
      frame = frames.first
      assert_equal :window_update, frame[:type]
      assert_equal 20, frame[:increment]
      assert_equal 0, frame[:stream]
    end
  end
end
