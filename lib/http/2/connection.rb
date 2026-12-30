# frozen_string_literal: true

module HTTP2
  # Default connection and stream flow control window (64KB).
  DEFAULT_FLOW_WINDOW = 65_535

  # Default header table size
  DEFAULT_HEADER_SIZE = 4096

  # Default stream_limit
  DEFAULT_MAX_CONCURRENT_STREAMS = 100

  # Maximum number of frames (HEADERS/PUSH_PROMISE plus CONTINUATIONs) accepted for a single header block.
  MAX_CONTINUATION_FRAMES = 128

  # Default connection "fast-fail" preamble string as defined by the spec.
  CONNECTION_PREFACE_MAGIC = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  REQUEST_MANDATORY_HEADERS = %w[:scheme :method :authority :path].freeze

  RESPONSE_MANDATORY_HEADERS = %w[:status].freeze

  CONNECTION_FRAME_TYPES = %i[settings ping goaway].freeze

  STREAM_OPEN_STATES = %i[open half_closed_local].freeze

  # Connection encapsulates all of the connection, stream, flow-control,
  # error management, and other processing logic required for a well-behaved
  # HTTP 2.0 endpoint.
  #
  # Note that this class should not be used directly. Instead, you want to
  # use either Client or Server class to drive the HTTP 2.0 exchange.
  #
  class Connection
    include FlowBuffer
    include Emitter
    include Error
    include BufferUtils

    # Connection state (:waiting_magic, :waiting_connection_preface,
    # :connected, :closing, :closed).
    attr_reader :state

    # Size of current connection flow control window (by default, set to
    # infinity, but is automatically updated on receipt of peer settings).
    attr_reader :local_window
    attr_reader :remote_window, :remote_settings
    alias window local_window

    # Current settings value for local and peer
    attr_reader :local_settings

    # Pending settings value
    #  Sent but not ack'ed settings
    attr_reader :pending_settings

    # Number of active streams between client and server (reserved streams
    # are not counted towards the stream limit).
    attr_accessor :active_stream_count

    # Initializes new connection object.
    def initialize(settings = {})
      @local_settings  = Settings.new(**settings)
      @remote_settings = Settings.new(settings_max_concurrent_streams: Framer::MAX_STREAM_ID)

      @compressor   = Header::Compressor.new(@local_settings)
      @decompressor = Header::Decompressor.new(@local_settings)

      @active_stream_count =
        @promised_stream_count =
          @last_promised_stream_id =
            @last_stream_id = 0
      @streams = {}
      @streams_recently_closed = {}
      @streams_locally_reset = {}
      @oldest_stream_recently_closed = nil
      @pending_settings = []

      @framer = Framer.new(@local_settings.settings_max_frame_size)

      @local_window = @local_window_limit = @local_settings.settings_initial_window_size
      @remote_window = @remote_window_limit = @remote_settings.settings_initial_window_size

      @recv_buffer = "".b
      @continuation = []
      @continuation_size = 0
      @error = nil

      @h2c_upgrade = nil
      @closed_since = nil
      @received_frame = false

      # from mixins
      @listeners = Hash.new { |hash, key| hash[key] = [] }
      @send_buffer = FrameBuffer.new
    end

    # No new streams may be opened (a GOAWAY was sent or received).
    def closed?
      @state == :closed || @state == :closing
    end

    # Graceful GOAWAY received: tracked streams may still complete,
    # but no new ones can be opened.
    def closing?
      @state == :closing
    end

    # Allocates new stream for current connection.
    #
    # @param priority [Integer]
    # @param window [Integer]
    # @param parent [Stream]
    def new_stream(**args)
      raise ConnectionClosed if closed?

      connection_error(:protocol_error, msg: "id is smaller than previous") if @stream_id < @last_stream_id

      stream = activate_stream(
        id: @stream_id,
        max_concurrent_streams: @remote_settings.settings_max_concurrent_streams,
        **args
      )
      @last_stream_id = stream.id

      @stream_id += 2

      stream
    end

    # Sends PING frame to the peer.
    #
    # @param payload [String] optional payload must be 8 bytes long
    # @param blk [Proc] callback to execute when PONG is received
    def ping(payload, &blk)
      send(type: :ping, stream: 0, payload: payload)
      once(:ack, &blk) if blk
    end

    # Sends a GOAWAY frame indicating that the peer should stop creating
    # new streams for current connection.
    #
    # Endpoints MAY append opaque data to the payload of any GOAWAY frame.
    # Additional debug data is intended for diagnostic purposes only and
    # carries no semantic value. Debug data MUST NOT be persistently stored,
    # since it could contain sensitive information.
    #
    # @param error [Symbol]
    # @param payload [String]
    def goaway(error = :no_error, payload = nil)
      send(type: :goaway, stream: 0, last_stream: @last_stream_id,
           error: error, payload: payload)
      close!
    end

    # Sends a WINDOW_UPDATE frame to the peer.
    #
    # @param increment [Integer]
    def window_update(increment)
      @local_window += increment
      send(type: :window_update, stream: 0, increment: increment)
    end

    # Sends a connection SETTINGS frame to the peer.
    # The values are reflected when the corresponding ACK is received.
    #
    # @param settings [Array or Hash]
    def settings(payload)
      validate_settings(@local_role, payload)
      @pending_settings << payload
      send(type: :settings, stream: 0, payload: payload)
    end

    # Decodes incoming bytes into HTTP 2.0 frames and routes them to
    # appropriate receivers: connection frames are handled directly, and
    # stream frames are passed to appropriate stream objects.
    #
    # @param data [String] Binary encoded string
    def receive(data)
      append_str(@recv_buffer, data)

      # Upon establishment of a TCP connection and determination that
      # HTTP/2.0 will be used by both peers, each endpoint MUST send a
      # connection header as a final confirmation and to establish the
      # initial settings for the HTTP/2.0 connection.
      #
      # Client connection header is 24 byte connection header followed by
      # SETTINGS frame. Server connection header is SETTINGS frame only.
      if @state == :waiting_magic
        if @recv_buffer.size < 24
          raise HandshakeError unless CONNECTION_PREFACE_MAGIC.start_with? @recv_buffer

          return # maybe next time
        elsif read_str(@recv_buffer, 24) == CONNECTION_PREFACE_MAGIC
          # MAGIC is OK.  Send our settings
          @state = :waiting_connection_preface
          payload = @local_settings.connection_settings.reject { |k, v| v == SPEC_DEFAULT_CONNECTION_SETTINGS[k] }
          settings(payload)
        else
          raise HandshakeError
        end
      end

      while (frame = @framer.parse(@recv_buffer))
        stream_id = frame[:stream] #: Integer
        frame_type = frame[:type] #: Symbol?

        if is_a?(Client) && !@received_frame
          connection_error(:protocol_error, msg: "didn't receive settings") if frame_type != :settings
          @received_frame = true
        end

        # Implementations MUST discard frames
        # that have unknown or unsupported types.
        if frame_type.nil?
          # However, extension frames that appear in
          # the middle of a header block (Section 4.3) are not permitted; these
          # MUST be treated as a connection error (Section 5.4.1) of type
          # PROTOCOL_ERROR.
          connection_error(:protocol_error) unless @continuation.empty?
          next
        end

        emit(:frame_received, frame)

        # Header blocks MUST be transmitted as a contiguous sequence of frames
        # with no interleaved frames of any other type, or from any other stream.
        unless @continuation.empty?
          # @type var frame: continuation_frame
          connection_error unless frame_type == :continuation && stream_id == @continuation.first[:stream]

          @continuation << frame
          @continuation_size += frame[:payload].bytesize
          unless frame[:flags].anybits?(END_HEADERS)
            # prevent HTTP/2 CONTINUATION FLOOD
            # same heuristic as the one from HAProxy: https://www.haproxy.com/blog/haproxy-is-resilient-to-the-http-2-continuation-flood
            # different mitigation (connection closed, instead of 400 response)
            # the frame count is bounded as well, as empty CONTINUATION frames add nothing to the size
            if @continuation_size >= @local_settings.settings_max_frame_size ||
               @continuation.size > MAX_CONTINUATION_FRAMES
              connection_error(:protocol_error,
                               msg: "too many continuations received")
            end

            next
          end

          payload = @continuation.map { |f| f[:payload] }.join

          frame = @continuation.shift
          frame_type = frame[:type]

          @continuation.clear
          @continuation_size = 0

          frame.delete(:length)
          frame[:payload] = payload
          frame[:flags] |= END_HEADERS
        end

        # SETTINGS frames always apply to a connection, never a single stream.
        # The stream identifier for a settings frame MUST be zero.  If an
        # endpoint receives a SETTINGS frame whose stream identifier field is
        # anything other than 0x0, the endpoint MUST respond with a connection
        # error (Section 5.4.1) of type PROTOCOL_ERROR.
        if connection_frame?(frame)
          # @type var frame: connection_frame
          connection_error(:protocol_error) unless stream_id.zero?
          connection_management(frame)
        else
          case frame_type
          when :headers
            # @type var frame: headers_frame
            # When server receives even-numbered stream identifier,
            # the endpoint MUST respond with a connection error of type PROTOCOL_ERROR.
            connection_error if stream_id.even? && is_a?(Server)

            # The last frame in a sequence of HEADERS/CONTINUATION
            # frames MUST have the END_HEADERS flag set.
            unless frame[:flags].anybits?(END_HEADERS)
              @continuation << frame
              next
            end

            # After sending a GOAWAY frame, the sender can discard frames
            # for new streams.  However, any frames that alter connection
            # state cannot be completely ignored.  For instance, HEADERS,
            # PUSH_PROMISE and CONTINUATION frames MUST be minimally
            # processed to ensure a consistent compression state
            decode_headers(frame)
            # After a GOAWAY, HEADERS may only complete a tracked stream at
            # or below the highest id seen (Section 6.8); anything else is
            # discarded - decoded above, so the compression state is intact.
            # Skip only this frame: later ones may serve completing streams.
            next if closed? && (stream_id > @last_stream_id || !@streams.key?(stream_id))
            # frames the peer may have sent before receiving the RST_STREAM MUST be ignored (Section 5.1).
            next if @streams_locally_reset.key?(stream_id)

            stream = @streams[stream_id]
            if stream.nil? || # new stream
               # an idle stream was created by an earlier PRIORITY frame, and should therefore be validated.
               stream.state == :idle
              # A server never opens streams with HEADERS+.
              verify_peer_stream(stream_id)

              verify_pseudo_headers(frame)

              verify_stream_order(stream_id)

              # TODO: remove EMPTY_HASH after dropping support for ruby < 3.4 (recent rubies can
              # receive nil as kwarg splat)
              priority = EMPTY_HASH
              if frame[:flags].anybits?(PRIORITY)
                connection_error(:protocol_error, msg: "stream can't depend on itself") if stream_id == frame[:dependency]

                priority = frame.slice(:weight, :dependency, :exclusive)
              end

              stream ||= activate_stream(id: stream_id, **priority)
            end

            # streams are only emitted in a non-idle state.
            emit(:stream, stream)
            stream << frame

          when :push_promise
            # @type var frame: push_promise_frame
            # The last frame in a sequence of PUSH_PROMISE/CONTINUATION
            # frames MUST have the END_HEADERS flag set
            unless frame[:flags].anybits?(END_HEADERS)
              @continuation << frame
              return
            end

            decode_headers(frame)
            next if closed?

            # PUSH_PROMISE frames MUST be associated with an existing, peer-
            # initiated stream... A receiver MUST treat the receipt of a
            # PUSH_PROMISE on a stream that is neither "open" nor
            # "half-closed (local)" as a connection error (Section 5.4.1) of
            # type PROTOCOL_ERROR. Similarly, a receiver MUST treat the
            # receipt of a PUSH_PROMISE that promises an illegal stream
            # identifier (Section 5.1.1) (that is, an identifier for a stream
            # that is not currently in the "idle" state) as a connection error
            # (Section 5.4.1) of type PROTOCOL_ERROR, unless the receiver
            # recently sent a RST_STREAM frame to cancel the associated stream.
            parent = @streams[stream_id]
            pid = frame[:promise_stream]

            validate_push_promise(pid)

            # if PUSH parent is recently closed, RST_STREAM the push
            if @streams_recently_closed[stream_id]
              # An endpoint might receive a PUSH_PROMISE frame after it sends
              # RST_STREAM.  PUSH_PROMISE causes a stream to become "reserved".
              # The RST_STREAM does not cancel any promised stream.  Therefore, if
              # promised streams are not desired, a RST_STREAM can be used to
              # close any of those streams.
              # We can either (a) 'resurrect' the parent, or (b) RST_STREAM
              # ... sticking with (b), might need to revisit later.
              send(type: :rst_stream, stream: pid, error: :refused_stream)
              return
            end

            connection_error(msg: "missing parent ID") if parent.nil?

            connection_error unless STREAM_OPEN_STATES.include?(parent.state)

            _verify_pseudo_headers(frame, REQUEST_MANDATORY_HEADERS)
            verify_stream_order(pid)

            if @promised_stream_count >= @local_settings.settings_max_concurrent_streams
              send(type: :rst_stream, stream: pid, error: :refused_stream)
              next
            end

            stream = activate_stream(id: pid, parent: parent)
            emit(:promise, stream)
            stream << frame
          else
            if @streams_locally_reset.key?(stream_id)
              # ignored, although DATA still counts towards the connection flow-control window (Section 6.9).
              if frame_type == :data
                update_local_window(frame)
                calculate_window_update(@local_window_limit)
              end
            elsif (stream = @streams[stream_id])
              stream << frame
              if frame_type == :data
                update_local_window(frame)
                calculate_window_update(@local_window_limit)
              end
            else
              case frame_type
              # Priority signaling is deprecated (RFC 9113 Section 5.3.2), but
              # a PRIORITY frame may still name a stream id not opened yet:
              # retain its priority without creating a stream until it opens.
              when :priority
                # After a GOAWAY, a PRIORITY for a stream already used and
                # closed must not resurrect it: reprioritizing a closed
                # parent is a no-op here, and a phantom stream would hold
                # the draining connection open.
                next if closed? && stream_id <= @last_stream_id

                connection_error(:protocol_error, msg: "stream can't depend on itself") if frame[:stream] == frame[:dependency]

                priority = frame.slice(:weight, :dependency, :exclusive)

                stream = activate_stream(id: stream_id, **priority)
                stream << frame
              # WINDOW_UPDATE can be sent by a peer that has sent a frame
              # bearing the END_STREAM flag. This means that a receiver could
              # receive a WINDOW_UPDATE frame on a "half-closed (remote)" or
              # "closed" stream. A receiver MUST NOT treat this as an error
              # (see Section 5.1).
              when :window_update
                unless @streams_recently_closed.key?(stream_id)
                  connection_error(:protocol_error, msg: "received WINDOW_UPDATE on idle stream")
                end
                process_window_update(frame: frame, encode: true)
              # Endpoints MUST ignore
              # WINDOW_UPDATE or RST_STREAM frames received in this state (closed), though
              # endpoints MAY choose to treat frames that arrive a significant
              # time after sending END_STREAM as a connection error.
              when :rst_stream
                unless @streams_recently_closed.key?(stream_id)
                  connection_error(:protocol_error, msg: "received RST_STREAM on idle stream")
                end
              else
                # An endpoint that receives an unexpected stream identifier
                # MUST respond with a connection error of type PROTOCOL_ERROR.
                connection_error(msg: "stream does not exist")
              end
            end
          end
        end
      end
    rescue StandardError => e
      raise if e.is_a?(Error::Error)

      connection_error(e: e)
    end

    def <<(data)
      receive(data)
    end

    private

    # Send an outgoing frame. DATA frames are subject to connection flow
    # control and may be split and / or buffered based on current window size.
    # All other frames are sent immediately.
    #
    # @note all frames are currently delivered in FIFO order.
    # @param frame [Hash]
    def send(frame)
      emit(:frame_sent, frame)

      frame_type = frame[:type] #: Symbol

      case frame_type
      when :data
        #: @type var frame: data_frame
        send_data(frame, true)
      when :headers, :push_promise
        # HEADERS and PUSH_PROMISE may generate CONTINUATION. Also send
        # RST_STREAM that are not protocol errors
        #: @type var frame: headers_frame | push_promise_frame
        encode_headers(frame) # HEADERS and PUSH_PROMISE may create more than one frame
      else
        if frame_type == :rst_stream && frame[:error] == :protocol_error
          # An endpoint can end a connection at any time. In particular, an
          # endpoint MAY choose to treat a stream error as a connection error.

          goaway(:protocol_error)
        end
        #: @type var frame: connection_frame
        encode(frame)
      end
    end

    # Applies HTTP 2.0 binary encoding to the frame.
    #
    # @param frame [Hash]
    def encode(frame)
      emit(:frame, @framer.generate(frame))
    end

    # Check if frame is a connection frame: SETTINGS, PING, GOAWAY, and any
    # frame addressed to stream ID = 0.
    #
    # @param frame [Hash]
    # @return [Boolean]
    def connection_frame?(frame)
      frame[:stream].zero? || CONNECTION_FRAME_TYPES.include?(frame[:type])
    end

    # Process received connection frame (stream ID = 0).
    # - Handle SETTINGS updates
    # - Connection flow control (WINDOW_UPDATE)
    # - Emit PONG auto-reply to PING frames
    # - Mark connection as closed on GOAWAY
    #
    # @param frame [Hash]
    def connection_management(frame)
      frame_type = frame[:type]

      case @state
      when :waiting_connection_preface
        # The first frame MUST be a SETTINGS frame at the start of a connection.
        connection_error unless frame[:type] == :settings

        @state = :connected
        connection_settings(frame)

      when :connected, :closing
        case frame_type
        when :settings
          # @type var frame: settings_frame
          connection_settings(frame)
        when :window_update
          # @type var frame: window_update_frame
          process_window_update(frame: frame, encode: true)
        when :ping
          ping_management(frame)
        when :goaway
          # @type var frame: goaway_frame
          # Receivers of a GOAWAY frame MUST NOT open additional streams on
          # the connection, although a new connection can be established
          # for new streams.
          if frame[:error] == :no_error && !@streams.empty?
            # A graceful GOAWAY lets tracked streams complete before the
            # connection closes (Section 6.8).
            @state = :closing
          else
            close!
          end
          emit(:goaway, frame[:last_stream], frame[:error], frame[:payload])
        when :altsvc
          # @type var frame: altsvc_frame
          origin = frame[:origin]
          # 4.  The ALTSVC HTTP/2 Frame
          # An ALTSVC frame on stream 0 with empty (length 0) "Origin"
          # information is invalid and MUST be ignored.
          emit(:altsvc, frame) if origin && !origin.empty?
        when :origin
          # @type var frame: origin_frame
          return if @h2c_upgrade || !frame[:flags].zero?

          frame[:payload].each do |orig|
            emit(:origin, orig)
          end
        else
          connection_error
        end
      when :closed
        case frame_type
        when :goaway
          #  6.8. GOAWAY
          # An endpoint MAY send multiple GOAWAY frames if circumstances change.
        when :ping
          ping_management(frame)
        else
          connection_error if (Process.clock_gettime(Process::CLOCK_MONOTONIC) - @closed_since) > 15
        end
      else
        connection_error
      end
    end

    def ping_management(frame)
      if frame[:flags].anybits?(ACK)
        emit(:ack, frame[:payload])
      else
        send(type: :ping, stream: 0, flags: ACK, payload: frame[:payload])
      end
    end

    def validate_push_promise(stream_id)
      connection_error(:protocol_error, msg: "clients cannot send PUSH_PROMISE") if @remote_role == :client
      connection_error(:protocol_error, msg: "push promises are disabled") if @local_settings.settings_enable_push.zero?
      unless stream_id.positive? && stream_id.even? && stream_id > @last_promised_stream_id
        connection_error(:protocol_error, msg: "invalid promised stream ID")
      end

      @last_promised_stream_id = stream_id
    end

    # Validate settings parameters.  See sepc Section 6.5.2.
    #
    # @param role [Symbol] The sender's role: :client or :server
    # @return nil if no error.  Exception object in case of any error.
    def validate_settings(role, settings)
      settings.each do |key, v|
        case key
        when :settings_enable_push
          case role
          when :server
            # Section 8.2
            # Clients MUST reject any attempt to change the
            # SETTINGS_ENABLE_PUSH setting to a value other than 0 by treating the
            # message as a connection error (Section 5.4.1) of type PROTOCOL_ERROR.
            next if v.zero?

            connection_error(:protocol_error, msg: "invalid #{key} value")
          when :client
            # Any value other than 0 or 1 MUST be treated as a
            # connection error (Section 5.4.1) of type PROTOCOL_ERROR.
            next if v.zero? || v == 1

            connection_error(:protocol_error, msg: "invalid #{key} value")
          end
        when :settings_initial_window_size
          # Values above the maximum flow control window size of 2^31-1 MUST
          # be treated as a connection error (Section 5.4.1) of type
          # FLOW_CONTROL_ERROR.
          next if v <= 0x7fffffff

          connection_error(:flow_control_error, msg: "invalid #{key} value")
        when :settings_max_frame_size
          # The initial value is 2^14 (16,384) octets.  The value advertised
          # by an endpoint MUST be between this initial value and the maximum
          # allowed frame size (2^24-1 or 16,777,215 octets), inclusive.
          # Values outside this range MUST be treated as a connection error
          # (Section 5.4.1) of type PROTOCOL_ERROR.
          next if v.between?(16_384, 16_777_215)

          connection_error(:protocol_error, msg: "invalid #{key} value")
          # when :settings_max_concurrent_streams
          # Any value is valid
          # when :settings_header_table_size
          # Any value is valid
          # when :settings_max_header_list_size
          # Any value is valid
          # else # ignore unknown settings
        end
      end
    end

    # Update connection settings based on parameters set by the peer.
    #
    # @param frame [Hash]
    def connection_settings(frame)
      # Apply settings.
      #  side =
      #   local: previously sent and pended our settings should be effective
      #   remote: just received peer settings should immediately be effective
      if frame[:flags].anybits?(ACK)
        # Process pending settings we have sent.
        settings = @pending_settings.shift
        side = :local
      else
        settings = frame[:payload]
        validate_settings(@remote_role, settings)
        side = :remote
      end

      settings.each do |key, v|
        case side
        when :local
          @local_settings[key] = v
        when :remote
          @remote_settings[key] = v
        end

        case key
        when :settings_max_concurrent_streams
          # Do nothing.
          # The value controls at the next attempt of stream creation.

        when :settings_initial_window_size
          # A change to SETTINGS_INITIAL_WINDOW_SIZE could cause the available
          # space in a flow control window to become negative. A sender MUST
          # track the negative flow control window, and MUST NOT send new flow
          # controlled frames until it receives WINDOW_UPDATE frames that cause
          # the flow control window to become positive.
          case side
          when :local
            @local_window = @local_window - @local_window_limit + v
            @streams.each_value do |stream|
              stream.emit(:local_window, stream.local_window - @local_window_limit + v)
            end

            @local_window_limit = v
          when :remote
            # can adjust the initial window size for new streams by including a
            # value for SETTINGS_INITIAL_WINDOW_SIZE in the SETTINGS frame.
            # The connection flow-control window can only be changed using
            # WINDOW_UPDATE frames.
            @streams.each_value do |stream|
              # Event name is :window, not :remote_window
              stream.emit(:window, stream.remote_window - @remote_window_limit + v)
            end

            @remote_window_limit = v
          end

        when :settings_header_table_size
          # The value is the maximum table size for the encoder of the other
          # side: our setting limits the peer's encoder (our decompressor),
          # and the peer's setting limits our encoder (our compressor).
          # The table itself changes with the next dynamic table size update.
          case side
          when :local
            @decompressor.max_table_size = v
          when :remote
            @compressor.max_table_size = v
          end

        when :settings_enable_push
          # nothing to do

        when :settings_max_frame_size
          @framer.remote_max_frame_size = v

        when :settings_max_header_list_size
          # limit for the header lists we accept.
          @decompressor.max_header_list_size = v if side == :local
        end
      end

      case side
      when :local
        # Received a settings_ack.  Notify application layer.
        emit(:settings_ack, frame, @pending_settings.size)
      when :remote
        unless @state == :closed || @h2c_upgrade == :start
          # Send ack to peer
          send(type: :settings, stream: 0, payload: EMPTY, flags: ACK)
          # when initial window size changes, we try to flush any buffered
          # data.
          @streams.each_value(&:flush)
        end
      end
    end

    # Decode headers payload and update connection decompressor state.
    #
    # The receiver endpoint reassembles the header block by concatenating
    # the individual fragments, then decompresses the block to reconstruct
    # the header set - aka, header payloads are buffered until END_HEADERS,
    # or an END_PROMISE flag is seen.
    #
    # @param frame [Hash]
    def decode_headers(frame)
      frame[:payload] = @decompressor.decode(frame[:payload], frame) if frame[:payload].is_a?(String)
    rescue CompressionError => e
      connection_error(:compression_error, e: e)
    rescue ProtocolError => e
      connection_error(:protocol_error, e: e)
    rescue StandardError => e
      connection_error(:internal_error, e: e)
    end

    # Encode headers payload and update connection compressor state.
    #
    # @param headers_frame [Hash]
    def encode_headers(headers_frame)
      headers_payload = headers_frame[:payload]
      begin
        payload = headers_payload.is_a?(String) ? headers_payload : @compressor.encode(headers_payload)
      rescue StandardError => e
        connection_error(:compression_error, e: e)
      end

      #: @type var payload: String
      headers_frame[:payload] = payload

      max_frame_size = @remote_settings.settings_max_frame_size

      # if single frame, return immediately
      if payload.bytesize <= max_frame_size
        encode(headers_frame)
        return
      end

      # split into multiple CONTINUATION frames
      total = payload.bytesize
      headers_frame[:flags] ^= END_HEADERS
      headers_frame[:payload] = payload.byteslice(0, max_frame_size)
      # payload = payload.byteslice(max_frame_size..-1)
      offset = max_frame_size

      # emit first HEADERS frame
      encode(headers_frame)

      stream_id = headers_frame[:stream]

      while offset < total
        chunk_end = offset + max_frame_size
        is_last = chunk_end >= total

        continuation_frame = {
          type: :continuation,
          flags: is_last ? END_HEADERS : 0,
          stream: stream_id,
          payload: payload.byteslice(offset, max_frame_size)
        } #: continuation_frame

        encode(continuation_frame)
        offset = chunk_end
      end
    end

    # Activates new incoming or outgoing stream and registers appropriate
    # connection managemet callbacks.
    #
    # @param id [Integer]
    # @param max_concurrent_streams [Symbol] threshold to cap the number of active streams with.
    # @param priority [Integer]
    # @param window [Integer]
    # @param parent [Stream]
    def activate_stream(id:, max_concurrent_streams: @local_settings.settings_max_concurrent_streams, **args)
      connection_error(msg: "Stream ID already exists") if @streams.key?(id)

      # SETTINGS_MAX_CONCURRENT_STREAMS limits the number of concurrent streams that the sender
      # of the setting permits the receiver to create (RFC 9113, section 5.1.2), so the bounding
      # limit is the one advertised by the endpoint that did *not* open the stream.
      raise StreamLimitExceeded if @active_stream_count >= max_concurrent_streams

      stream = Stream.new(connection: self, id: id, **args)
      @promised_stream_count += 1 if stream.parent

      stream.once(:close) do
        @streams.delete(id)
        @promised_stream_count -= 1 if stream.parent

        # A graceful GOAWAY leaves the connection :closing until the
        # tracked streams complete (Section 6.8); the last one to close
        # moves it to its terminal state.
        close! if @state == :closing && @streams.empty?

        # Store a reference to the closed stream, such that we can respond
        # to any in-flight frames while close is registered on both sides.
        # References to such streams will be purged whenever another stream
        # is closed, with a minimum of 15s RTT time window.
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        # forego recently closed recycling if empty or the first element
        # hasn't expired yet (it's ordered).
        if @oldest_stream_recently_closed && (now - @oldest_stream_recently_closed) > 15
          new_oldest = nil
          # discards all streams which have closed for a while.
          # TODO: use a drop_while! variant whenever there is one.
          @streams_recently_closed.delete_if do |closed_id, since|
            unless (now - since) > 15
              new_oldest ||= since
              break
            end

            @streams_locally_reset.delete(closed_id)

            true
          end
          @oldest_stream_recently_closed = new_oldest
        else
          @oldest_stream_recently_closed ||= now
        end

        @streams_recently_closed[id] = now
        @streams_locally_reset[id] = true if stream.closed == :local_rst
      end

      stream.on(:frame, &method(:send))
      @streams[id] = stream
    end

    def close!
      @state = :closed
      @closed_since = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def verify_peer_stream(_id); end

    def verify_stream_order(id)
      return unless id.odd?

      connection_error(msg: "Stream ID smaller than previous") if @last_stream_id >= id
      @last_stream_id = id
    end

    def _verify_pseudo_headers(frame, mandatory_headers)
      headers = frame[:payload]
      return if headers.is_a?(String)

      pseudo_headers = headers.take_while do |field, value|
        # use this loop to validate pseudo-headers
        connection_error(:protocol_error, msg: "path is empty") if field == ":path" && value.empty?
        field.start_with?(":")
      end.map(&:first)
      return if mandatory_headers.size == pseudo_headers.size &&
                (mandatory_headers - pseudo_headers).empty?

      connection_error(:protocol_error, msg: "invalid pseudo-headers")
    end

    # Emit GOAWAY error indicating to peer that the connection is being
    # aborted, and once sent, raise a local exception.
    #
    # @param error [Symbol]
    # @option error [Symbol] :no_error
    # @option error [Symbol] :internal_error
    # @option error [Symbol] :flow_control_error
    # @option error [Symbol] :stream_closed
    # @option error [Symbol] :frame_too_large
    # @option error [Symbol] :compression_error
    # @param msg [String]
    def connection_error(error = :protocol_error, msg: nil, e: nil)
      goaway(error) unless @state == :closed || @state == :new

      @state = :closed
      @error = error
      msg ||= e ? e.message : "protocol error"
      backtrace = e ? e.backtrace : nil
      raise Error.types[error], msg, backtrace
    end
    alias error connection_error

    def manage_state(_)
      yield
    end
  end
end
