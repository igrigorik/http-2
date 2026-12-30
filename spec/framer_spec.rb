# frozen_string_literal: true

require "helper"

describe HTTP2::Framer do
  let(:f) { Framer.new }

  describe "common header" do
    let(:frame_headers) do
      {
        length: 4,
        type: :headers,
        flags: END_HEADERS | END_STREAM,
        stream: 15
      }
    end
    let(:frame) { frame_headers.merge(payload: "data") }

    let(:bytes) { [0, 0x04, 0x01, 0x5, 0x0000000F].pack("CnCCN") }

    it "should generate common 9 byte header" do
      assert_equal bytes, f.common_header(frame, buffer: "".b)
    end

    it "should parse common 9 byte header" do
      assert_equal frame_headers, f.read_common_header(bytes)
    end

    it "should generate a large frame" do
      f = Framer.new
      f.remote_max_frame_size = (2**24) - 1
      frame = {
        length: (2**18) + (2**16) + 17,
        type: :headers,
        flags: END_HEADERS | END_STREAM,
        stream: 15
      }
      bytes = [5, 17, 0x01, 0x5, 0x0000000F].pack("CnCCN")
      assert_equal bytes, f.common_header(frame.merge(payload: "data"), buffer: "".b)
      assert_equal frame, f.read_common_header(bytes)
    end

    unless defined?(RBS)
      it "should raise exception on invalid frame type when sending" do
        err = assert_raises(CompressionError) do
          frame[:type] = :bogus
          f.common_header(frame, buffer: "".b)
        end
        assert_match(/invalid.*type/i, err.message)
      end
    end

    it "should raise exception on invalid stream ID" do
      err = assert_raises(CompressionError) do
        frame[:stream] = Framer::MAX_STREAM_ID + 1
        f.common_header(frame, buffer: "".b)
      end
      assert_match(/stream/i, err.message)
    end

    it "should raise exception on invalid frame flag" do
      err = assert_raises(CompressionError) do
        frame[:flags] = 1024
        f.common_header(frame, buffer: "".b)
      end
      assert_match(/frame flag/, err.message)
    end

    it "should raise exception on invalid frame size" do
      err = assert_raises(CompressionError) do
        frame[:length] = 2**24
        f.common_header(frame, buffer: "".b)
      end
      assert_match(/too large/, err.message)
    end

    it "should raise exception on negative frame size" do
      err = assert_raises(CompressionError) do
        frame[:length] = -1
        f.common_header(frame, buffer: "".b)
      end
      assert_match(/invalid/, err.message)
    end

    it "should raise exception on receiving frame larger than the local max frame size" do
      f.remote_max_frame_size = 16_385
      bytes = f.generate(type: :data, stream: 1, flags: 0, payload: "a" * 16_385)

      err = assert_raises(ProtocolError) { f.parse(bytes) }
      assert_match(/payload too large/, err.message)
    end
  end

  describe "DATA" do
    it "should generate and parse bytes" do
      frame = {
        length: 4,
        type: :data,
        flags: END_STREAM,
        stream: 1,
        payload: "text"
      }

      bytes = f.generate(frame)
      assert_equal [0, 0x4, 0x0, 0x1, 0x1, *"text".bytes].pack("CnCCNC*"), bytes

      assert_equal frame, f.parse(bytes)
    end
  end

  describe "HEADERS" do
    it "should generate and parse bytes" do
      frame = {
        length: 12,
        type: :headers,
        flags: END_HEADERS | END_STREAM,
        stream: 1,
        payload: "header-block"
      }

      bytes = f.generate(frame)
      assert_equal [0, 0xc, 0x1, 0x5, 0x1, *"header-block".bytes].pack("CnCCNC*"), bytes
      assert_equal frame, f.parse(bytes)

      # with an optional stream priority
      [[false, 0xf], [true, 0x8000000f]].each do |exclusive, dependency_bits|
        priority_frame = frame.merge(length: 16, flags: END_HEADERS, dependency: 15, weight: 12, exclusive: exclusive)

        bytes = f.generate(priority_frame)
        assert_equal [0, 0x11, 0x1, 0x24, 0x1, dependency_bits, 0xb, *"header-block".bytes].pack("CnCCNNCC*"), bytes
        assert_equal priority_frame, f.parse(bytes)
      end
    end

    unless defined?(RBS)
      # RBS detects missing priority parameters at runtime
      it "should raise exception when not all priority parameters are given" do
        err = assert_raises(CompressionError) do
          f.generate(type: :headers, stream: 1, weight: 12, payload: "header-block")
        end
        assert_match(/priority parameters/, err.message)
      end
    end
  end

  describe "PRIORITY" do
    it "should generate and parse bytes" do
      frame = {
        length: 5,
        type: :priority,
        stream: 1,
        dependency: 15,
        weight: 12,
        exclusive: true
      }

      bytes = f.generate(frame)
      assert_equal [0, 0x5, 0x2, 0x0, 0x1, 0x8000000f, 0xb].pack("CnCCNNC"), bytes
      assert_equal frame, f.parse(bytes)
    end

    unless defined?(RBS)
      # RBS detects missing priority parameters at runtime
      it "should raise exception when not all priority parameters are given" do
        err = assert_raises(CompressionError) do
          f.generate(type: :priority, stream: 1, dependency: 15, weight: 12)
        end
        assert_match(/priority parameters/, err.message)
      end
    end

    it "should raise exception on receiving invalid payload length" do
      bytes = [0, 0x4, 0x2, 0x0, 0x1, 0x8000000f].pack("CnCCNN")

      err = assert_raises(FrameSizeError) { f.parse(bytes) }
      assert_match(/PRIORITY/, err.message)
    end
  end

  describe "RST_STREAM" do
    it "should generate and parse bytes" do
      frame = {
        length: 4,
        type: :rst_stream,
        stream: 1,
        error: :stream_closed
      }

      bytes = f.generate(frame)
      assert_equal [0, 0x4, 0x3, 0x0, 0x1, 0x5].pack("CnCCNN"), bytes
      assert_equal frame, f.parse(bytes)
    end

    it "should generate and parse unknown error codes" do
      frame = {
        length: 4,
        type: :rst_stream,
        stream: 1,
        error: 0xff
      }

      bytes = f.generate(frame)
      assert_equal [0, 0x4, 0x3, 0x0, 0x1, 0xff].pack("CnCCNN"), bytes
      assert_equal frame, f.parse(bytes)
    end

    unless defined?(RBS)
      it "should raise exception on sending unknown error" do
        err = assert_raises(CompressionError) do
          f.generate(type: :rst_stream, stream: 1, error: :bogus)
        end
        assert_match(/Unknown error ID/, err.message)
      end
    end

    it "should raise exception on receiving invalid payload length" do
      bytes = [0, 0x5, 0x3, 0x0, 0x1, 0x5, 0x0].pack("CnCCNNC")

      err = assert_raises(FrameSizeError) { f.parse(bytes) }
      assert_match(/RST_STREAM/, err.message)
    end
  end

  describe "SETTINGS" do
    let(:frame) do
      {
        type: :settings,
        flags: 0,
        stream: 0,
        payload: [
          [:settings_max_concurrent_streams, 10],
          [:settings_header_table_size,      2048]
        ]
      }
    end

    it "should generate and parse bytes" do
      bytes = f.generate(frame)
      assert_equal [0, 12, 0x4, 0x0, 0x0, 3, 10, 1, 2048].pack("CnCCNnNnN"), bytes
      parsed = f.parse(bytes)
      parsed.delete(:length)
      frame.delete(:length)
      assert_equal frame, parsed
    end

    it "should generate settings when id is given as an integer" do
      frame[:payload][1][0] = 1
      bytes = f.generate(frame)
      assert_equal [0, 12, 0x4, 0x0, 0x0, 3, 10, 1, 2048].pack("CnCCNnNnN"), bytes
    end

    it "should ignore custom settings when sending" do
      frame[:payload] = [
        [:settings_max_concurrent_streams, 10],
        [:settings_initial_window_size,    20],
        [55, 30]
      ]

      buf = f.generate(frame)
      frame[:payload].slice!(2) # cut off the extension
      frame[:length] = 12       # frame length should be computed WITHOUT extensions
      assert_equal frame, f.parse(buf)
    end

    it "should ignore custom settings when receiving" do
      frame[:payload] = [
        [:settings_max_concurrent_streams, 10],
        [:settings_initial_window_size,    20]
      ]

      buf = f.generate(frame)
      buf.setbyte(2, 18) # add 6 to the frame length
      buf << "\x00\x37\x00\x00\x00\x1e"
      parsed = f.parse(buf)
      parsed.delete(:length)
      frame.delete(:length)
      assert_equal frame, parsed
    end

    it "should raise exception on sending invalid stream ID" do
      err = assert_raises(CompressionError) do
        frame[:stream] = 1
        f.generate(frame)
      end
      assert_match(/Invalid stream ID/, err.message)
    end

    it "should raise exception on receiving invalid stream ID" do
      err = assert_raises(ProtocolError) do
        buf = f.generate(frame)
        buf.setbyte(8, 1)
        f.parse(buf)
      end
      assert_match(/Invalid stream ID/, err.message)
    end

    it "should raise exception on sending invalid setting" do
      err = assert_raises(CompressionError) do
        frame[:payload] = [[:random, 23]]
        f.generate(frame)
      end
      assert_match(/Unknown settings ID/, err.message)
    end

    it "should raise exception on receiving invalid payload length" do
      err = assert_raises(ProtocolError) do
        buf = f.generate(frame)
        buf.setbyte(2, 11) # change payload length
        f.parse(buf)
      end
      assert_match(/Invalid settings payload length/, err.message)
    end
  end

  describe "PUSH_PROMISE" do
    it "should generate and parse bytes" do
      frame = {
        length: 11,
        type: :push_promise,
        flags: END_HEADERS,
        stream: 1,
        promise_stream: 2,
        payload: "headers"
      }

      bytes = f.generate(frame)
      assert_equal [0, 0xb, 0x5, 0x4, 0x1, 0x2, *"headers".bytes].pack("CnCCNNC*"), bytes
      assert_equal frame, f.parse(bytes)
    end
  end

  describe "PING" do
    let(:frame) do
      {
        length: 8,
        stream: 1,
        type: :ping,
        flags: ACK,
        payload: "12345678"
      }
    end

    it "should generate and parse bytes" do
      bytes = f.generate(frame)
      assert_equal [0, 0x8, 0x6, 0x1, 0x1, *"12345678".bytes].pack("CnCCNC*"), bytes
      assert_equal frame, f.parse(bytes)
    end

    it "should raise exception on invalid payload" do
      err = assert_raises(CompressionError) do
        frame[:payload] = "1234"
        f.generate(frame)
      end
      assert_match(/Invalid payload size/, err.message)
    end
  end

  describe "GOAWAY" do
    let(:frame) do
      {
        length: 13,
        stream: 1,
        type: :goaway,
        last_stream: 2,
        error: :no_error,
        payload: "debug"
      }
    end

    it "should generate and parse bytes" do
      bytes = f.generate(frame)
      assert_equal [0, 0xd, 0x7, 0x0, 0x1, 0x2, 0x0, *"debug".bytes].pack("CnCCNNNC*"), bytes
      assert_equal frame, f.parse(bytes)
    end

    it "should treat debug payload as optional" do
      frame.delete :payload
      frame[:length] = 0x8

      bytes = f.generate(frame)
      assert_equal [0, 0x8, 0x7, 0x0, 0x1, 0x2, 0x0].pack("CnCCNNN"), bytes
      assert_equal frame, f.parse(bytes)
    end
  end

  describe "WINDOW_UPDATE" do
    it "should generate and parse bytes" do
      frame = {
        length: 4,
        type: :window_update,
        increment: 10,
        stream: 0
      }

      bytes = f.generate(frame)
      assert_equal [0, 0x4, 0x8, 0x0, 0x0, 0xa].pack("CnCCNN"), bytes
      parsed_frame = f.parse(bytes)
      frame.each do |k, v|
        assert_equal v, parsed_frame[k]
      end
    end

    it "should break when the increment is too large" do
      frame = {
        length: 4,
        type: :window_update,
        increment: 0x7fffffff + 1,
        stream: 0
      }

      assert_raises(CompressionError) { f.generate(frame) }
    end

    it "should raise exception on receiving invalid payload length" do
      bytes = [0, 0x5, 0x8, 0x0, 0x0, 0xa, 0x0].pack("CnCCNNC")

      err = assert_raises(FrameSizeError) { f.parse(bytes) }
      assert_match(/WINDOW_UPDATE/, err.message)
    end
  end

  describe "CONTINUATION" do
    it "should generate and parse bytes" do
      frame = {
        length: 12,
        type: :continuation,
        stream: 1,
        flags: END_HEADERS,
        payload: "header-block"
      }

      bytes = f.generate(frame)
      assert_equal [0, 0xc, 0x9, 0x4, 0x1, *"header-block".bytes].pack("CnCCNC*"), bytes
      assert_equal frame, f.parse(bytes)
    end
  end

  describe "ALTSVC" do
    it "should generate and parse bytes" do
      frame = {
        length: 44,
        type: :altsvc,
        stream: 1,
        max_age: 1_402_290_402,     # 4
        port: 8080,                 # 2
        proto: "h2-13",             # 1 + 5
        host: "www.example.com",    # 1 + 15
        origin: "www.example.com" # 15
      }
      bytes = f.generate(frame)
      expected = [0, 43, 0xa, 0, 1, 1_402_290_402, 8080].pack("CnCCNNn")
      expected << [5, *"h2-13".bytes].pack("CC*")
      expected << [15, *"www.example.com".bytes].pack("CC*")
      expected << [*"www.example.com".bytes].pack("C*")
      assert_equal expected, bytes
      assert_equal frame, f.parse(bytes)
    end

    unless defined?(RBS)
      # the altsvc_frame signature requires proto and host
      it "should generate and parse bytes without proto and host" do
        frame = {
          length: 23,
          type: :altsvc,
          stream: 1,
          max_age: 1_402_290_402,     # 4
          port: 8080,                 # 2
          origin: "www.example.com"   # 15
        }
        bytes = f.generate(frame)
        expected = [0, 23, 0xa, 0, 1, 1_402_290_402, 8080].pack("CnCCNNn")
        expected << [0, 0].pack("CC")
        expected << [*"www.example.com".bytes].pack("C*")
        assert_equal expected, bytes
        assert_equal frame, f.parse(bytes)
      end
    end

    it "should raise exception when proto or host are too long" do
      err = assert_raises(CompressionError) do
        f.generate(type: :altsvc, stream: 1, flags: 0, max_age: 0, port: 8080, proto: "a" * 256, host: "h2")
      end
      assert_match(/Proto too long/, err.message)
      err = assert_raises(CompressionError) do
        f.generate(type: :altsvc, stream: 1, flags: 0, max_age: 0, port: 8080, proto: "h2", host: "a" * 256)
      end
      assert_match(/Host too long/, err.message)
    end
  end

  describe "Padding" do
    let(:default_frame) do
      {
        length: 12,
        type: type,
        stream: 1,
        payload: "example data"
      }
    end
    let(:frame) { default_frame }
    let(:type) { :data }
    %i[data headers push_promise].each do |frame_type|
      describe "#{frame_type} frame" do
        let(:type) { frame_type }
        let(:frame) { default_frame.merge(promise_stream: 2) } if frame_type == :push_promise

        [1, 256].each do |padlen|
          describe "generating #{frame_type} frame padded #{padlen}" do
            let(:normal) { f.generate(frame) }
            let(:padded) { f.generate(frame.merge(padding: padlen)) }
            it "should generate a frame with padding" do
              assert_equal normal.bytesize + padlen, padded.bytesize
            end
            it "should fill padded octets with zero" do
              trailer_len = padlen - 1
              assert_match(/\A\0*\z/, padded[-trailer_len, trailer_len])
            end
            it "should parse a frame with padding" do
              assert_equal f.parse(normal).merge(padding: padlen), f.parse(padded)
            end
            it "should preserve payload" do
              assert_equal frame[:payload], f.parse(padded)[:payload]
            end
          end
        end
      end
    end
    describe "generating with invalid padding length" do
      [0, 257, 1334].each do |padlen|
        it "should raise error on trying to generate data frame padded with invalid #{padlen}" do
          err = assert_raises(CompressionError) do
            f.generate(frame.merge(padding: padlen))
          end
          assert_match(/padding/i, err.message)
        end
      end
      it "should raise error when adding a padding would make frame too large" do
        frame[:payload] = "q" * (f.remote_max_frame_size - 200)
        frame[:length]  = frame[:payload].size
        frame[:padding] = 210 # would exceed 4096
        err = assert_raises(CompressionError) do
          f.generate(frame)
        end
        assert_match(/padding/i, err.message)
      end
      it "should raise error on trying to generate a frame type which does not support padding" do
        err = assert_raises(CompressionError) do
          f.generate(type: :continuation, stream: 1, flags: 0, payload: "example data", padding: 10)
        end
        assert_match(/padding flag/i, err.message)
      end
    end
    describe "parsing frames with invalid paddings" do
      let(:padded) { f.generate(frame.merge(padding: 123)) }
      it "should raise exception when the given padding is longer than the payload" do
        padded.setbyte(9, 240)
        err = assert_raises(ProtocolError) { f.parse(padded) }
        assert_match(/padding/, err.message)
      end
    end
  end

  it "should determine frame length" do
    frames = [
      [{ type: :data, stream: 1, flags: END_STREAM, payload: "abc" }, 3],
      [{ type: :headers, stream: 1, payload: "abc" }, 3],
      [{ type: :priority, stream: 3, dependency: 30, exclusive: false, weight: 1 }, 5],
      [{ type: :rst_stream, stream: 3, error: 100 }, 4],
      [{ type: :settings, stream: 0,  payload: [[:settings_max_concurrent_streams, 10]] }, 6],
      [{ type: :push_promise, stream: 1, promise_stream: 5, payload: "abc" }, 7],
      [{ type: :ping, stream: 0, payload: "blob" * 2 }, 8],
      [{ type: :goaway, stream: 0, last_stream: 5, error: 20, payload: "blob" }, 12],
      [{ type: :window_update, stream: 1, increment: 1024 }, 4],
      [{ type: :continuation, stream: 1, payload: "abc" }, 3]
    ]

    frames.each do |(frame, size)|
      bytes = f.generate(frame)
      assert_equal size, bytes.slice(1, 2).unpack1("n")
      assert_equal 0, bytes.getbyte(0)
    end
  end

  it "should parse single frame at a time" do
    frames = [
      { type: :headers, stream: 1, payload: "headers" },
      { type: :data, stream: 1, flags: END_STREAM, payload: "abc" }
    ]

    buf = f.generate(frames[0]) << f.generate(frames[1])

    assert_equal frames[0], f.parse(buf)
    assert_equal frames[1], f.parse(buf)
  end

  it "should process full frames only" do
    frame = { type: :headers, stream: 1, payload: "headers" }
    bytes = f.generate(frame)

    assert_nil f.parse(bytes.slice(0...-1))
    assert_equal frame, f.parse(bytes)
    assert_empty bytes
  end

  it "should ignore unknown extension frames" do
    frame = { type: :headers, stream: 1, payload: "headers" }
    bytes = f.generate(frame)
    bytes = "#{bytes}#{bytes}".b # Two HEADERS frames in bytes
    bytes.setbyte(3, 42) # Make the first unknown type 42

    assert_nil f.parse(bytes)[:type]
    assert_equal frame, f.parse(bytes) # should generate only one HEADERS
    assert_empty bytes
  end
end
