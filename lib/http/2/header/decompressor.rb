# frozen_string_literal: true

module HTTP2
  module Header
    # Responsible for decoding received headers and maintaining compression
    # context of the opposing peer. Decompressor must be initialized with
    # appropriate starting context based on local role: client or server.
    class Decompressor
      include Error
      include BufferUtils

      FORBIDDEN_HEADERS = %w[connection te].freeze

      attr_writer :max_header_list_size

      def initialize(settings = Settings.new)
        @cc = EncodingContext.new(settings)
        @max_header_list_size = settings.settings_max_header_list_size
        @accept_invalid_headers = false
      end

      def accept_invalid_headers!
        @accept_invalid_headers = true
      end

      # Set the maximum dynamic table +size+ allowed by our acknowledged
      # SETTINGS_HEADER_TABLE_SIZE. When the current table is larger, the
      # next header block has to start with a dynamic table size update.
      def max_table_size=(size)
        @cc.max_table_size = size
      end

      # Decodes integer value from provided +buffer+. The decoded integer must not be over 32 bits.
      def integer(buf, n)
        limit = (1 << n) - 1
        if n.zero?
          i = 0
          consumed = 0
        else
          i = buf.getbyte(0) & limit
          consumed = 1
        end

        if i == limit
          m = 0
          while (byte = buf.getbyte(consumed))
            i += ((byte & 127) << m)

            raise CompressionError, "integer overflow on addition" if i.bit_length > 32

            m += 7
            consumed += 1
            break if byte.nobits?(128)
          end
        end

        read_str(buf, consumed)
        i
      end

      # Decodes string value from provided +buf+.
      #
      # raises CompressionError when input is malformed
      def string(buf)
        raise CompressionError, "invalid header block fragment" if buf.empty?

        huffman = buf.getbyte(0).allbits?(0x80)
        len = integer(buf, 7)
        str = read_str(buf, len)
        raise CompressionError, "string too short" unless str.bytesize == len

        str = Huffman.decode(str) if huffman
        str.force_encoding(Encoding::UTF_8)
      end

      # Decodes header command from provided +buf+.
      def header(buf)
        peek = buf.getbyte(0)

        header_type, type = HEADREP.find do |_, desc|
          mask = (peek >> desc[:prefix]) << desc[:prefix]
          mask == desc[:pattern]
        end

        raise CompressionError unless header_type && type

        header_name = integer(buf, type[:prefix])

        case header_type
        when :indexed
          raise CompressionError if header_name.zero?

          header_name -= 1

          { type: header_type, name: header_name }
        when :changetablesize
          { type: header_type, name: header_name, value: header_name }
        else
          if header_name.zero?
            header_name = string(buf)
          else
            header_name -= 1
          end
          header_value = string(buf)

          { type: header_type, name: header_name, value: header_value }
        end
      end

      # Decodes and processes header commands within provided +buf+.
      def decode(buf, frame = nil)
        list = [] #: Array[header_pair]
        header_list_size = 0
        decoding_pseudo_headers = true
        @cc.listen_on_table do
          until buf.empty?
            field, value = @cc.process(header(buf))
            next if field.nil?

            is_pseudo_header = field.start_with?(":")
            if !decoding_pseudo_headers && is_pseudo_header && !@accept_invalid_headers
              raise ProtocolError, "one or more pseudo headers encountered after regular headers"
            end

            decoding_pseudo_headers = is_pseudo_header
            if !@accept_invalid_headers && FORBIDDEN_HEADERS.include?(field)
              raise ProtocolError, "invalid header received: #{field}"
            end

            header_list_size += field.bytesize + value.bytesize + 32
            raise ProtocolError, "header list exceeds configured maximum" if header_list_size > @max_header_list_size

            if frame
              case field
              when ":status"
                frame[:status] = Integer(value)
              when ":method"
                frame[:method] = value
              when "content-length"
                frame[:content_length] = Integer(value)
              when "trailer"
                (frame[:trailer] ||= []) << value
              end
            end
            list << [field, value]
          end
        end
        list
      end
    end
  end
end
