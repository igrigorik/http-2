# frozen_string_literal: true

require "helper"

describe HTTP2::Stream do
  include FrameHelpers

  let(:f) { Framer.new }
  let(:client) { Client.new }
  let(:stream) { client.new_stream }

  describe "stream states" do
    it "should initiliaze all streams to IDLE" do
      assert_equal :idle, stream.state
    end

    it "should set custom stream priority" do
      stream = client.new_stream(weight: 3, dependency: 2, exclusive: true)
      assert_equal 3, stream.weight
    end

    it "should only consider DATA, HEADERS and CONTINUATION frames as ending the stream" do
      [data_frame, headers_frame, continuation_frame].each do |frame|
        assert_same true, stream.__send__(:end_stream?, frame.merge(flags: END_STREAM))
      end
      (stream_frame_types - [data_frame, headers_frame, continuation_frame]).each do |frame|
        assert_same false, stream.__send__(:end_stream?, frame.merge(flags: END_STREAM))
      end
    end

    describe "idle" do
      it "should transition to open on sent HEADERS" do
        stream.send_frame headers_frame
        assert_equal :open, stream.state
      end
      it "should transition to open on received HEADERS" do
        stream.receive headers_frame
        assert_equal :open, stream.state
      end
      it "should transition to reserved (local) on sent PUSH_PROMISE" do
        stream.send_frame push_promise_frame
        assert_equal :reserved_local, stream.state
      end
      it "should transition to reserved (remote) on received PUSH_PROMISE" do
        stream.receive push_promise_frame
        assert_equal :reserved_remote, stream.state
      end
      it "should reprioritize stream on sent PRIORITY" do
        stream.send_frame priority_frame
        assert_equal 20, stream.weight
      end
      it "should reprioritize stream on received PRIORITY" do
        stream.send_frame priority_frame
        assert_equal 20, stream.weight
      end
      it "should transition to closed on sent RST_STREAM" do
        stream.send_frame rst_stream_frame
        assert_equal :closed, stream.state
        assert_equal :local_rst, stream.closed
      end
      it "should raise error if sending invalid frames" do
        assert_raises(InternalError) { stream.send_frame window_update_frame }
      end
      it "should raise error on receipt of invalid frames" do
        assert_raises(ProtocolError) { stream.receive data_frame }
      end
    end

    describe "reserved (local)" do
      before { stream.send_frame push_promise_frame }

      it "should transition on sent PUSH_PROMISE" do
        assert_equal :reserved_local, stream.state
      end

      it "should allow HEADERS to be sent" do
        stream.send_frame headers_frame
      end

      it "should raise error if sending invalid frames" do
        stream_frame_types.reject { |frame| %i[headers rst_stream priority].include?(frame[:type]) }.each do |type|
          assert_raises(InternalError) { stream.dup.send_frame type }
        end
      end

      it "should raise error on receipt of invalid frames" do
        what_types = stream_frame_types.reject { |frame| %i[priority window_update rst_stream].include?(frame[:type]) }
        what_types.each do |type|
          assert_raises(InternalError) { stream.dup.receive type }
        end
      end

      it "should transition to half closed (remote) on sent HEADERS" do
        stream.send_frame headers_frame
        assert_equal :half_closed_remote, stream.state
      end

      it "should transition to closed on sent RST_STREAM" do
        stream.close
        assert_equal :closed, stream.state
      end

      it "should transition to closed on received RST_STREAM" do
        stream.receive rst_stream_frame
        assert_equal :closed, stream.state
      end

      it "should reprioritize stream on PRIORITY" do
        stream.receive priority_frame
        assert_equal 20, stream.weight
      end

      it "should reprioritize stream on sent PRIORITY" do
        stream.send_frame priority_frame
        assert_equal 20, stream.weight
      end

      it "should increment remote_window on received WINDOW_UPDATE" do
        stream.receive window_update_frame
        assert_equal DEFAULT_FLOW_WINDOW + window_update_frame[:increment], stream.remote_window
      end

      it "should not increment connection remote_window on received WINDOW_UPDATE" do
        stream.receive window_update_frame
        assert_equal DEFAULT_FLOW_WINDOW, client.remote_window
      end
    end

    describe "reserved (remote)" do
      before { stream.receive push_promise_frame }

      it "should transition on received PUSH_PROMISE" do
        assert_equal :reserved_remote, stream.state
      end

      it "should raise error if sending invalid frames" do
        stream_frame_types.reject { |frame| %i[priority rst_stream window_update].include?(frame[:type]) }.each do |type|
          assert_raises(InternalError) { stream.dup.send_frame type }
        end
      end

      it "should raise error on receipt of invalid frames" do
        stream_frame_types.reject { |frame| %i[headers rst_stream priority].include?(frame[:type]) }.each do |type|
          assert_raises(InternalError) { stream.dup.receive type }
        end
      end

      it "should transition to half closed (local) on received HEADERS" do
        stream.receive headers_frame
        assert_equal :half_closed_local, stream.state
      end

      it "should transition to closed on sent RST_STREAM" do
        stream.close
        assert_equal :closed, stream.state
      end

      it "should transition to closed on received RST_STREAM" do
        stream.receive rst_stream_frame
        assert_equal :closed, stream.state
      end

      it "should reprioritize stream on PRIORITY" do
        stream.send_frame priority_frame
        assert_equal 20, stream.weight
      end

      it "should reprioritize stream on received PRIORITY" do
        stream.receive priority_frame
        assert_equal 20, stream.weight
      end

      it "should increment local_window on sent WINDOW_UPDATE" do
        stream.send_frame window_update_frame
        assert_equal DEFAULT_FLOW_WINDOW + window_update_frame[:increment], stream.local_window
      end
    end

    describe "open" do
      before { stream.receive headers_frame }

      it "should allow any valid frames types to be sent" do
        stream_frame_types.each do |type|
          stream.dup.send_frame type
        end
      end

      it "should allow frames of any type to be received" do
        stream_frame_types.each do |type|
          stream.dup.receive type
        end
      end

      it "should transition to half closed (local) if sending END_STREAM" do
        [data_frame, headers_frame].each do |frame|
          s = stream.dup

          s.send_frame frame.merge(flags: END_STREAM)
          assert_equal :half_closed_local, s.state
        end
      end

      it "should transition to half closed (remote) if receiving END_STREAM" do
        [data_frame, headers_frame].each do |frame|
          s = stream.dup
          f = frame.dup
          f[:flags] = END_STREAM

          s.receive f
          assert_equal :half_closed_remote, s.state
        end
      end

      it "should transition to half closed if remote opened with END_STREAM" do
        s = client.new_stream
        hclose = headers_frame
        hclose[:flags] = END_STREAM

        s.receive hclose
        assert_equal :half_closed_remote, s.state
      end

      it "should transition to half closed if local opened with END_STREAM" do
        s = client.new_stream
        hclose = headers_frame
        hclose[:flags] = END_STREAM

        s.send_frame hclose
        assert_equal :half_closed_local, s.state
      end

      it "should transition to closed if sending RST_STREAM" do
        stream.close
        assert_equal :closed, stream.state
        assert_predicate stream, :closed?
      end

      it "should transition to closed if receiving RST_STREAM" do
        stream.receive rst_stream_frame
        assert_equal :closed, stream.state
      end

      it "should emit :active on open transition" do
        openp = false
        openr = false
        sp = client.new_stream
        sr = client.new_stream
        sp.on(:active) { openp = true }
        sr.on(:active) { openr = true }

        sp.receive headers_frame
        sr.send_frame headers_frame

        assert openp
        assert openr
      end

      it "should not emit :active on transition from open" do
        order = []
        stream = client.new_stream

        stream.on(:active) { order << :active }
        stream.on(:half_close) { order << :half_close }
        stream.on(:close) { order << :close }

        req = headers_frame
        req[:flags] = END_HEADERS

        stream.send_frame req
        stream.send_frame data_frame
        assert_equal %i[active half_close], order
      end

      it "should emit :close on close transition" do
        closep = false
        closer = false
        sp = stream.dup
        sr = stream.dup

        sp.on(:close) { closep = true }
        sr.on(:close) { closer = true }

        sp.receive rst_stream_frame
        sr.close

        assert closep
        assert closer
      end

      it "should emit :close after frame is processed" do
        order = []
        stream = client.new_stream

        stream.on(:active) { order << :active }
        stream.on(:data)   { order << :data }
        stream.on(:half_close) { order << :half_close }
        stream.on(:close) { order << :close }

        req = headers_frame
        req[:flags] = END_HEADERS | END_STREAM

        stream.send_frame req
        stream.receive headers_frame
        stream.receive data_frame

        assert_equal %i[active half_close data close], order
      end

      it "should emit :close with reason" do
        reason = nil
        stream.on(:close) { |r| reason = r }
        stream.receive rst_stream_frame
        refute_nil reason
      end

      it "should reprioritize stream on sent PRIORITY" do
        stream.send_frame priority_frame
        assert_equal 20, stream.weight
      end
      it "should reprioritize stream on received PRIORITY" do
        stream.receive priority_frame
        assert_equal 20, stream.weight
      end

      it "should raise error on receipt of CONTINUATION after DATA" do
        stream.receive data_frame.merge(flags: 0)
        assert_raises(ProtocolError) { stream.receive continuation_frame }
      end
    end

    describe "half closed (local)" do
      before { stream.send_frame headers_frame.merge(flags: END_HEADERS | END_STREAM) }

      it "should raise error on attempt to send invalid frames" do
        stream_frame_types.reject { |frame| %i[priority rst_stream window_update].include?(frame[:type]) }.each do |frame|
          assert_raises(InternalError) { stream.dup.send_frame frame }
        end
      end

      it "should transition to closed on receipt of END_STREAM flag" do
        [data_frame, headers_frame, continuation_frame].each do |frame|
          s = stream.dup
          f = frame.dup
          f[:flags] = END_STREAM

          s.receive f
          assert_equal :closed, s.state
        end
      end

      it "should transition to closed on receipt of RST_STREAM frame" do
        stream.receive rst_stream_frame
        assert_equal :closed, stream.state
      end

      it "should transition to closed if RST_STREAM frame is sent" do
        stream.send_frame rst_stream_frame
        assert_equal :closed, stream.state
      end

      it "should ignore received WINDOW_UPDATE frames" do
        stream.receive window_update_frame
        assert_equal :half_closed_local, stream.state
      end

      it "should ignore received PRIORITY frames" do
        stream.receive priority_frame
        assert_equal :half_closed_local, stream.state
      end

      it "should allow PUSH_PROMISE to be received" do
        promise_headers = nil
        stream.on(:promise_headers) { |h| promise_headers = h }

        stream.receive push_promise_frame
        assert_equal push_promise_frame[:payload], promise_headers
        assert_equal :half_closed_local, stream.state
      end

      it "should reprioritize stream on sent PRIORITY" do
        stream.send_frame priority_frame
        assert_equal 20, stream.weight
      end

      it "should reprioritize stream (and decendants) on received PRIORITY" do
        stream.receive priority_frame
        assert_equal 20, stream.weight
      end

      it "should increment local_window on sent WINDOW_UPDATE" do
        stream.send_frame window_update_frame
        assert_equal DEFAULT_FLOW_WINDOW + window_update_frame[:increment], stream.local_window
      end

      it "should emit :half_close event on transition" do
        order = []
        stream = client.new_stream
        stream.on(:active) { order << :active }
        stream.on(:half_close) { order << :half_close }

        req = headers_frame
        req[:flags] = END_HEADERS | END_STREAM

        stream.send_frame req
        assert_equal %i[active half_close], order
      end

      it "should emit :close event on transition to closed" do
        closed = false
        stream.on(:close) { closed = true }
        stream.receive rst_stream_frame

        assert_equal :closed, stream.state
        assert closed
      end
    end

    describe "half closed (remote)" do
      before { stream.receive headers_frame.merge(flags: END_HEADERS | END_STREAM) }

      it "should raise STREAM_CLOSED error on reciept of frames" do
        (stream_frame_types - [priority_frame, rst_stream_frame, window_update_frame]).each do |frame|
          assert_raises(StreamClosed) do
            stream.dup.receive frame
          end
        end
      end

      it "should transition to closed if END_STREAM flag is sent" do
        [data_frame, headers_frame].each do |frame|
          s = stream.dup

          s.on(:close) { assert_equal :closed, s.state }
          s.send_frame frame.merge(flags: END_STREAM)
          assert_equal :closed, s.state
        end
      end

      it "should not transition to closed if END_STREAM flag is sent when overflowing window" do
        stream.on(:close) { raise "should not have closed" }
        data = { type: :data, flags: 0, stream: stream.id }
        4.times do
          data = data.merge(flags: END_STREAM) if stream.remote_window < 16_384
          stream.send_frame data.merge(payload: "x" * 16_384)
        end
      end

      it "should transition to closed when send buffer is emptied" do
        closed = 0
        stream.on(:close) do
          assert_equal 0, stream.buffered_amount
          closed += 1
        end
        data = { type: :data, flags: 0, stream: stream.id }
        4.times do
          data = data.merge(flags: END_STREAM) if stream.remote_window < 16_384
          stream.send_frame data.merge(payload: "x" * 16_384)
        end
        client << f.generate(settings_frame)
        client << Framer.new.generate(type: :window_update, stream: stream.id, increment: 16_384, flags: 0)
        assert_equal 1, closed
      end

      it "should transition to closed if RST_STREAM is sent" do
        stream.close
        assert_equal :closed, stream.state
      end

      it "should transition to closed on reciept of RST_STREAM frame" do
        stream.receive rst_stream_frame
        assert_equal :closed, stream.state
      end

      it "should ignore sent WINDOW_UPDATE frames" do
        stream.send_frame window_update_frame
        assert_equal :half_closed_remote, stream.state
      end

      it "should increment remote_window on received WINDOW_UPDATE" do
        stream.receive window_update_frame
        assert_equal DEFAULT_FLOW_WINDOW + window_update_frame[:increment], stream.remote_window
      end

      it "should reprioritize stream on sent PRIORITY" do
        stream.send_frame priority_frame
        assert_equal 20, stream.weight
      end
      it "should reprioritize stream on received PRIORITY" do
        stream.receive priority_frame
        assert_equal 20, stream.weight
      end

      it "should emit :half_close event on transition" do
        order = []
        stream = client.new_stream
        stream.on(:active) { order << :active }
        stream.on(:half_close) { order << :half_close }

        req = headers_frame
        req[:flags] = END_HEADERS | END_STREAM

        stream.receive req
        assert_equal %i[active half_close], order
      end

      it "should emit :close event on close transition" do
        closed = false
        stream.on(:close) { closed = true }
        stream.close

        assert_equal :closed, stream.state
        assert closed
      end
    end

    describe "closed" do
      describe "remote closed stream" do
        before do
          stream.send_frame headers_frame.merge(flags: END_HEADERS | END_STREAM) # half closed local
          stream.receive headers_frame.merge(flags: END_HEADERS | END_STREAM) # closed by remote
        end

        it "should raise STREAM_CLOSED on attempt to send frames" do
          (stream_frame_types - [priority_frame, rst_stream_frame]).each do |frame|
            assert_raises(StreamClosed) do
              stream.dup.send_frame frame
            end
          end
        end

        it "should raise STREAM_CLOSED on receipt of frame" do
          (stream_frame_types - [priority_frame, rst_stream_frame, window_update_frame]).each do |frame|
            assert_raises(StreamClosed) do
              stream.dup.receive frame
            end
          end
        end

        it "should allow PRIORITY, RST_STREAM to be sent" do
          stream.send_frame priority_frame
          stream.send_frame rst_stream_frame
        end

        it "should allow PRIORITY, RST_STREAM to be received" do
          stream.receive priority_frame
          stream.receive rst_stream_frame
        end

        it "should reprioritize stream on sent PRIORITY" do
          stream.send_frame priority_frame
          assert_equal 20, stream.weight
        end
        it "should reprioritize stream on received PRIORITY" do
          stream.receive priority_frame
          assert_equal 20, stream.weight
        end

        it "should ignore received WINDOW_UPDATE frames" do
          stream.receive window_update_frame
          assert_equal :closed, stream.state
        end
      end

      describe "local closed via RST_STREAM frame" do
        before do
          stream.send_frame headers_frame     # open
          stream.send_frame rst_stream_frame  # closed by local
        end

        unless defined?(RBS)
          it "should ignore received frames" do
            control_frames.each do |frame|
              cb = []
              stream.on(:data) { cb << :data }
              stream.on(:headers) { cb << :headers }
              stream.dup.receive frame
              assert_empty cb
            end
          end
        end

        it "should ignore received DATA, HEADERS and PUSH_PROMISE frames" do
          cb = []
          stream.on(:data) { cb << :data }
          stream.on(:headers) { cb << :headers }
          stream.on(:promise_headers) { cb << :promise_headers }

          stream.receive data_frame.merge(flags: 0)
          stream.receive headers_frame.merge(flags: END_HEADERS | END_STREAM)
          stream.receive push_promise_frame
          assert_empty cb
          assert_equal :closed, stream.state
        end

        it "should count ignored DATA towards the stream flow control window" do
          local_window = stream.local_window
          stream.receive data_frame.merge(flags: 0)
          assert_equal local_window - data_frame[:payload].bytesize, stream.local_window
        end

        it "should not emit WINDOW_UPDATE frames" do
          stream.stub(:send_frame, ->(frame) { flunk "unexpected #{frame[:type]} frame" }) do
            stream.window_update(10)
          end
        end

        # it "should transition to reserved remote on PUSH_PROMISE" do
        # An endpoint might receive a PUSH_PROMISE frame after it sends
        # RST_STREAM.  PUSH_PROMISE causes a stream to become "reserved".
        # ...
        # We're auto RST'ing PUSH streams in connection class, hence
        # skipping this transition for now.
        # end
      end

      # FIXME: Isn't this test same as "half closed (local)"?
      # context "local closed via END_STREAM flag" do
      #   before(:each) do
      #     stream.send_frame headers_frame  # open
      #     stream.send_frame data_frame     # contains end_stream flag
      #   end

      #   it "should ignore received frames" do
      #     frame_types.each do |frame|
      #       expect { stream.dup.receive frame }.to_not raise_error
      #     end
      #   end
      # end
    end
  end

  # TODO: add test cases to ensure on(:priority) emitted after close

  describe "flow control" do
    it "should initialize to default flow control window" do
      assert_equal DEFAULT_FLOW_WINDOW, stream.remote_window
    end

    it "should update window size on DATA frames only" do
      stream.send_frame headers_frame # go to open
      assert_equal DEFAULT_FLOW_WINDOW, stream.remote_window

      (frame_types - [data_frame, ping_frame, pong_frame, goaway_frame, settings_frame]).each do |frame|
        s = stream.dup
        s.send_frame frame
        assert_equal DEFAULT_FLOW_WINDOW, s.remote_window
      end

      stream.send_frame data_frame
      assert_equal DEFAULT_FLOW_WINDOW - data_frame[:payload].bytesize, stream.remote_window
    end

    it "should update window size on receipt of WINDOW_UPDATE" do
      stream.send_frame headers_frame
      stream.send_frame data_frame
      stream.receive window_update_frame

      assert_equal DEFAULT_FLOW_WINDOW - data_frame[:payload].bytesize + window_update_frame[:increment], stream.remote_window
    end

    it "should observe session flow control" do
      settings = settings_frame
      data = data_frame
      settings[:payload] = [[:settings_initial_window_size, 1000]]
      settings[:stream] = 0

      framer = Framer.new
      client << framer.generate(settings)

      s1 = client.new_stream
      s1.send_frame headers_frame
      s1.send_frame data.merge(payload: "x" * 900, flags: 0)
      assert_equal 100, s1.remote_window

      s1.send_frame data.merge(payload: "x" * 200)
      assert_equal 0, s1.remote_window
      assert_equal 100, s1.buffered_amount

      client << framer.generate(window_update_frame.merge(stream: s1.id, increment: 1000))
      assert_equal 0, s1.buffered_amount
      assert_equal 900, s1.remote_window
    end

    it "should not update window when data received is less than half of maximum local window size" do
      data = data_frame
      stream.stub(:send_frame, ->(frame) { flunk "unexpected #{frame[:type]} frame" }) do
        stream.receive headers_frame
        stream.receive data
      end
    end

    it "should update window when data received is over half of the maximum local window size" do
      data1 = data_frame.merge(payload: "a" * 16_384, flags: 0)
      data2 = data_frame.merge(payload: "a" * 16_384)
      datalen = 16_384 * 2
      frames = []
      stream.stub(:send_frame, ->(frame) { frames << frame }) do
        stream.receive headers_frame
        stream.receive data1
        stream.receive data2
      end
      assert_equal 1, frames.size
      frame = frames.first
      assert_equal :window_update, frame[:type]
      assert_equal datalen, frame[:increment]
    end

    it "should send a DATA frame with size 0 when there is no window, as long as end_stream flag is set" do
      settings = settings_frame
      data = data_frame
      settings[:payload] = [[:settings_initial_window_size, 1000]]
      settings[:stream] = 0

      framer = Framer.new
      client << framer.generate(settings)

      s1 = client.new_stream
      s1.send_frame headers_frame
      s1.send_frame data.merge(payload: "x" * 1000, flags: 0)

      # check if window is exhausted
      assert_same 0, s1.remote_window
      assert_empty s1.send_buffer

      s1.send_frame data.merge(payload: "", flags: END_STREAM)

      assert_same 0, s1.remote_window
      assert_empty s1.send_buffer
    end

    it "should buffer DATA frames behind already buffered DATA frames" do
      settings = settings_frame
      data = data_frame
      settings[:payload] = [[:settings_initial_window_size, 1000]]
      settings[:stream] = 0

      framer = Framer.new
      client << framer.generate(settings)

      sent = []
      s1 = client.new_stream
      s1.send_frame headers_frame
      client.on(:frame_sent) { |frame| sent << [frame[:payload].bytesize, frame[:flags]] if frame[:type] == :data }

      s1.send_frame data.merge(payload: "x" * 1100, flags: 0)
      assert_equal 0, s1.remote_window
      assert_equal 100, s1.buffered_amount

      s1.send_frame data.merge(payload: "y" * 50)
      assert_equal 150, s1.buffered_amount

      client << framer.generate(window_update_frame.merge(stream: s1.id, increment: 1000))
      assert_equal 0, s1.buffered_amount
      assert_equal 850, s1.remote_window
      assert_equal [[1000, 0], [100, 0], [50, END_STREAM]], sent
    end

    it "should drop buffered DATA frames when the send buffer is cleared" do
      settings = settings_frame
      settings[:payload] = [[:settings_initial_window_size, 0]]
      settings[:stream] = 0

      client << Framer.new.generate(settings)

      s1 = client.new_stream
      s1.send_frame headers_frame
      s1.send_frame data_frame
      assert_equal data_frame[:payload].bytesize, s1.buffered_amount

      s1.send_buffer.clear
      assert_equal 0, s1.buffered_amount
      assert_empty s1.send_buffer
    end

    it "should raise error when receiving DATA exceeding the local window" do
      stream.receive headers_frame

      assert_raises(FlowControlError) do
        stream.receive data_frame.merge(payload: "x" * (DEFAULT_FLOW_WINDOW + 1))
      end
    end

    it "should raise error on receipt of WINDOW_UPDATE with zero increment" do
      stream.send_frame headers_frame

      err = assert_raises(ProtocolError) do
        stream.receive window_update_frame.merge(increment: 0)
      end
      assert_match(/increment/, err.message)
    end

    it "should raise error when WINDOW_UPDATE makes the window too large" do
      stream.send_frame headers_frame

      err = assert_raises(FlowControlError) do
        stream.receive window_update_frame.merge(increment: FlowBuffer::MAX_WINDOW_SIZE)
      end
      assert_match(/window size too large/, err.message)
    end
  end

  describe "content-length" do
    before do
      stream.send_frame headers_frame
      stream.receive headers_frame.merge(payload: RESPONSE_HEADERS + [%w[content-length 4]], status: 200, content_length: 4)
    end

    it "should accept DATA frames up to the content-length" do
      stream.receive data_frame.merge(flags: 0, payload: "te", length: 2)
      stream.receive data_frame.merge(payload: "xt", length: 2)
      assert_equal :half_closed_remote, stream.state
    end

    it "should raise error on receipt of more DATA than the content-length" do
      err = assert_raises(ProtocolError) do
        stream.receive data_frame.merge(payload: "too long", length: 8)
      end
      assert_match(/content-length/, err.message)
    end
  end

  describe "client receiving a response to HEAD" do
    it "should accept a response announcing content-length without DATA" do
      stream.send_frame headers_frame.merge(flags: END_HEADERS | END_STREAM)

      stream.receive headers_frame.merge(flags: END_HEADERS | END_STREAM, payload: RESPONSE_HEADERS + [%w[content-length 4]],
                                         status: 200, content_length: 4)
    end
  end

  describe "#send (deprecated)" do
    it "should emit a deprecation warning and send the frame" do
      frames = []
      stream.on(:frame) { |frame| frames << frame }

      _, err = capture_io { stream.send headers_frame }

      assert_match(/Stream#send is deprecated/, err)
      assert_equal([:headers], frames.map { |frame| frame[:type] })
    end
  end

  describe "trailers" do
    let(:announce_trailers) do
      headers_frame.merge(payload: RESPONSE_HEADERS + [%w[trailer grpc-status]], status: 200, trailer: ["grpc-status"])
    end

    before do
      stream.send_frame headers_frame
    end

    it "should accept trailers after DATA" do
      trailers = nil
      stream.on(:headers) { |h| trailers = h }
      stream.receive headers_frame.merge(payload: RESPONSE_HEADERS, status: 200)
      stream.receive data_frame.merge(flags: 0)

      stream.receive headers_frame.merge(flags: END_HEADERS | END_STREAM, payload: [%w[grpc-status 0]])
      assert_equal [%w[grpc-status 0]], trailers
      assert_equal :half_closed_remote, stream.state
    end

    it "should raise error on pseudo-headers in trailers after DATA" do
      stream.receive headers_frame.merge(payload: RESPONSE_HEADERS, status: 200)
      stream.receive data_frame.merge(flags: 0)

      err = assert_raises(ProtocolError) do
        stream.receive headers_frame.merge(flags: END_HEADERS | END_STREAM, payload: [%w[:status 500]])
      end
      assert_match(/pseudo-header received in trailers/, err.message)
    end

    it "should raise error on pseudo-headers in trailers received before any DATA" do
      stream.receive headers_frame.merge(payload: RESPONSE_HEADERS, status: 200)

      err = assert_raises(ProtocolError) do
        stream.receive headers_frame.merge(flags: END_HEADERS | END_STREAM, payload: [%w[:status 500]])
      end
      assert_match(/pseudo-header received in trailers/, err.message)
    end

    it "should accept pseudo-headers in the final response following an informational one" do
      headers = []
      stream.on(:headers) { |h| headers << h }
      stream.receive headers_frame.merge(payload: [%w[:status 103]], status: 103)
      stream.receive headers_frame.merge(payload: RESPONSE_HEADERS, status: 200)
      assert_equal 2, headers.size

      err = assert_raises(ProtocolError) do
        stream.receive headers_frame.merge(flags: END_HEADERS | END_STREAM, payload: [%w[:status 500]])
      end
      assert_match(/pseudo-header received in trailers/, err.message)
    end

    it "should raise error on trailers which do not end the stream" do
      stream.receive headers_frame.merge(payload: RESPONSE_HEADERS, status: 200)
      stream.receive data_frame.merge(flags: 0)

      err = assert_raises(ProtocolError) do
        stream.receive headers_frame.merge(payload: [%w[grpc-status 0]])
      end
      assert_match(/must close the stream/, err.message)
    end

    it "should accept all trailers announced in the trailer header" do
      stream.receive announce_trailers

      stream.receive headers_frame.merge(flags: END_HEADERS | END_STREAM, payload: [%w[grpc-status 0], %w[grpc-message ok]])
      assert_equal :half_closed_remote, stream.state
    end

    it "should accept encoded trailers announced in the trailer header" do
      stream.receive announce_trailers

      stream.receive headers_frame.merge(flags: END_HEADERS | END_STREAM)
      assert_equal :half_closed_remote, stream.state
    end

    it "should raise error when trailers announced in the trailer header are missing" do
      stream.receive announce_trailers

      err = assert_raises(ProtocolError) do
        stream.receive headers_frame.merge(flags: END_HEADERS | END_STREAM, payload: [%w[grpc-message ok]])
      end
      assert_match(/expected trailer headers/, err.message)
    end
  end

  describe "client API" do
    it ".reprioritize should emit PRIORITY frame" do
      frames = []
      stream.stub(:send_frame, ->(frame) { frames << frame }) do
        stream.reprioritize weight: 30
      end
      assert_equal 1, frames.size
      frame = frames.first
      assert_equal :priority, frame[:type]
      assert_equal 30, frame[:weight]
    end

    it ".reprioritize should raise error if invoked by server" do
      srv = Server.new
      stream = srv.new_stream

      assert_raises(InternalError) { stream.reprioritize(weight: 10) }
    end

    it ".headers should emit HEADERS frames" do
      payload = {
        ":method" => "GET",
        ":scheme" => "http",
        ":host" => "www.example.org",
        ":path" => "/resource",
        "custom" => "value"
      }

      frames = []
      stream.stub(:send_frame, ->(frame) { frames << frame }) do
        stream.headers(payload, end_stream: false, end_headers: true)
      end
      assert_equal 1, frames.size
      frame = frames.first
      assert_equal :headers, frame[:type]
      assert_equal payload, frame[:payload]
      assert_equal END_HEADERS, frame[:flags]
    end

    it ".headers should not set END_HEADERS when more headers will be sent" do
      frames = []
      stream.stub(:send_frame, ->(frame) { frames << frame }) do
        stream.headers(REQUEST_HEADERS, end_stream: true, end_headers: false)
      end
      assert_equal 1, frames.size
      frame = frames.first
      assert_equal :headers, frame[:type]
      assert_equal END_STREAM, frame[:flags]
    end

    it ".data should emit DATA frames" do
      frames = []
      stream.stub(:send_frame, ->(frame) { frames << frame }) do
        stream.data("text", end_stream: false)
      end
      assert_equal 1, frames.size
      frame = frames.first
      assert_equal :data, frame[:type]
      assert_equal "text", frame[:payload]
      assert_same 0, frame[:flags]

      frames = []
      stream.stub(:send_frame, ->(frame) { frames << frame }) do
        stream.data("text")
      end
      assert_equal 1, frames.size
      frame = frames.first
      assert_equal END_STREAM, frame[:flags]
    end

    it ".data should split large DATA frames" do
      data = "x" * 16_384 * 2

      want = [
        { type: :data, flags: 0, length: 16_384 },
        { type: :data, flags: 0, length: 16_384 },
        { type: :data, flags: END_STREAM, length: 1 }
      ]
      frames = []
      stream.stub(:send_frame, ->(frame) { frames << frame }) do
        stream.data("#{data}x")
      end

      assert_equal want.size, frames.size
      want.zip(frames) do |w, frame|
        assert_equal w[:type], frame[:type]
        assert_equal w[:flags], frame[:flags]
        assert_equal w[:length], frame[:payload].bytesize
      end
    end

    it ".data should split large multibyte DATA frames" do
      data = "🐼" * 16_384

      want = [
        { type: :data, flags: 0, length: 16_384 },
        { type: :data, flags: 0, length: 16_384 },
        { type: :data, flags: 0, length: 16_384 },
        { type: :data, flags: 0, length: 16_384 },
        { type: :data, flags: END_STREAM, length: 1 }
      ]
      frames = []
      stream.stub(:send_frame, ->(frame) { frames << frame }) do
        stream.data("#{data}x")
      end

      assert_equal want.size, frames.size
      want.zip(frames) do |w, frame|
        assert_equal w[:type], frame[:type]
        assert_equal w[:flags], frame[:flags]
        assert_equal w[:length], frame[:payload].bytesize
      end
    end

    it ".cancel should reset stream with cancel error code" do
      frames = []
      stream.stub(:send_frame, ->(frame) { frames << frame }) do
        stream.cancel
      end
      assert_equal 1, frames.size
      frame = frames.first
      assert_equal :rst_stream, frame[:type]
      assert_equal :cancel, frame[:error]
    end

    it ".refuse should reset stream with refused stream error code" do
      frames = []
      stream.stub(:send_frame, ->(frame) { frames << frame }) do
        stream.refuse
      end
      assert_equal 1, frames.size
      frame = frames.first
      assert_equal :rst_stream, frame[:type]
      assert_equal :refused_stream, frame[:error]
    end

    it ".window_update should emit WINDOW_UPDATE frames" do
      frames = []
      stream.stub(:send_frame, ->(frame) { frames << frame }) do
        stream.window_update(20)
      end
      assert_equal 1, frames.size
      frame = frames.first
      assert_equal :window_update, frame[:type]
      assert_equal 20, frame[:increment]
    end
  end

  describe "server API" do
    let(:srv) { Server.new }
    let(:frm) { Framer.new }
    let(:client_stream) { client.new_stream }
    before do
      client.on(:frame) { |bytes| srv << bytes }
    end

    it "should emit received headers via on(:headers)" do
      headers = REQUEST_HEADERS
      recv = nil
      srv.on(:stream) do |stream|
        stream.on(:headers) { |h| recv = h }
      end

      client_stream.headers(headers)
      assert_equal headers, recv
    end

    it "should emit received payload via on(:data)" do
      payload = "some-payload"
      srv.on(:stream) do |stream|
        stream.on(:data) do |recv|
          assert_equal payload, recv
        end
      end

      client_stream.headers(REQUEST_HEADERS)
      client_stream.data(payload)
    end

    it "should emit received priority parameters via on(:priority)" do
      new_weight = 15
      new_dependency = client_stream.id + 2
      callback_called = false
      srv.on(:stream) do |stream|
        stream.on(:priority) do |pri|
          callback_called = true
          assert pri.is_a?(Hash)
          assert_equal new_weight, pri[:weight]
          assert_equal new_dependency, pri[:dependency]
        end
      end

      client_stream.headers(REQUEST_HEADERS)
      client_stream.reprioritize(weight: new_weight, dependency: new_dependency)
      assert callback_called
    end

    describe "push" do
      before(:each) do
        srv.on(:frame)  { |bytes| client << bytes }
        srv.on(:stream) do |stream|
          @server_stream = stream
        end

        client_stream.headers(REQUEST_HEADERS)
      end

      it ".promise should emit server initiated stream" do
        push = nil
        @server_stream.promise(REQUEST_HEADERS) { |pstream| push = pstream }
        assert_equal 2, push.id
      end

      it ".promise push stream should have parent stream" do
        push = nil
        @server_stream.promise(REQUEST_HEADERS) { |pstream| push = pstream }

        assert_equal :reserved_local, push.state
        assert_equal @server_stream.id, push.parent.id
      end

      unless defined?(RBS)
        # RBS detects the missing block at runtime
        it ".promise should raise error without a callback" do
          assert_raises(ArgumentError) { @server_stream.promise(REQUEST_HEADERS) }
        end
      end

      it ".promise should emit PUSH_PROMISE without END_HEADERS when more headers will be sent" do
        flags = nil
        @server_stream.on(:promise) { |_, _, f| flags = f }
        @server_stream.promise(REQUEST_HEADERS, end_headers: false) {}

        assert_equal 0, flags
      end

      describe "stream states" do
        it "server: active > half close > close" do
          order = []
          @server_stream.promise(REQUEST_HEADERS) do |push|
            stream = push

            assert_equal :reserved_local, push.state
            order << :reserved

            push.on(:active) { order << :active }
            push.on(:half_close) { order << :half_close }
            push.on(:close) { order << :close }

            push.headers(RESPONSE_HEADERS)
            push.send_frame data_frame.merge(stream: stream.id)
          end

          assert_equal %i[reserved active half_close close], order
        end

        it "client: promise_headers > active > headers > .. > data > close" do
          order = []
          headers = []
          promise_headers = []
          client.on(:promise) do |push|
            order << :reserved

            push.on(:active)    { order << :active }
            push.on(:data)      { order << :data }
            push.on(:half_close) { order << :half_close }
            push.on(:close) { order << :close }

            push.on(:promise_headers) do |h|
              order << :promise_headers
              promise_headers += h
            end
            push.on(:headers) do |h|
              order << :headers
              headers += h
            end

            assert_predicate push.id, :even?
          end

          @server_stream.promise(REQUEST_HEADERS) do |push|
            push.headers(RESPONSE_HEADERS)
            push.data("somedata")
          end

          assert_equal REQUEST_HEADERS, promise_headers
          assert_equal RESPONSE_HEADERS, headers
          assert_equal %i[
            reserved
            promise_headers
            active
            headers
            half_close
            data
            close
          ], order
        end
      end
    end
  end
end
