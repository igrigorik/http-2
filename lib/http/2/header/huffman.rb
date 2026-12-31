# frozen_string_literal: true

require_relative "../error"
require_relative "../extensions"

module HTTP2
  # Implementation of huffman encoding for HPACK
  #
  # - http://tools.ietf.org/html/draft-ietf-httpbis-header-compression-10
  module Header
    # Huffman encoder/decoder
    module Huffman
      module_function

      include Error
      extend PackingExtensions # rubocop:disable Spinel/Unsupported -- this is supported, spinel can compile and run
      extend BufferUtils # rubocop:disable Spinel/Unsupported -- this is supported, spinel can compile and run

      BITS_AT_ONCE = 4
      EOS = 256
      private_constant :EOS

      EOS_PADDING = (0..7).map { |n| ("1" * n).b.freeze }.freeze

      # Encodes provided +str+ via huffman encoding into +buffer+ .
      def encode(str, buffer = "".b)
        bitstring = String.new("", encoding: Encoding::BINARY, capacity: (str.bytesize * 30) + ((8 - str.size) % 8))
        str.each_byte { |chr| append_str(bitstring, ENCODE_TABLE[chr]) }
        append_str(bitstring, EOS_PADDING[(8 - bitstring.size) % 8])
        pack([bitstring], "B*", buffer: buffer)
      end

      # Decodes provided Huffman coded string in +buf+.
      #
      # raises CompressionError when Huffman coded string is malformed
      def decode(buf)
        emit = "".b
        state = 0 # start state

        mask = (1 << BITS_AT_ONCE) - 1
        buf.each_byte do |chr|
          ((8 / BITS_AT_ONCE) - 1).downto(0) do |shift|
            branch = (chr >> (shift * BITS_AT_ONCE)) & mask
            # MACHINE[state] = [final, [transitions]]
            #  [final] unfinished bits so far are prefix of the EOS code.
            # Each transition is [emit, next]
            #  [emit] character to be emitted on this transition, empty string, or EOS.
            #  [next] next state number.
            first, state = MACHINE.dig(state, branch)
            raise CompressionError, "Huffman decode error (EOS found)" if first == EOS

            emit << first if first
          end
        end
        # Check whether partial input is correctly filled
        raise CompressionError, "Huffman decode error (EOS invalid)" unless state <= MAX_FINAL_STATE

        emit
      end

      # Huffman table as specified in
      # - http://tools.ietf.org/html/draft-ietf-httpbis-header-compression-10#appendix-B
      CODES = [
        [0x1ff8, 13].freeze,
        [0x7fffd8, 23].freeze,
        [0xfffffe2, 28].freeze,
        [0xfffffe3, 28].freeze,
        [0xfffffe4, 28].freeze,
        [0xfffffe5, 28].freeze,
        [0xfffffe6, 28].freeze,
        [0xfffffe7, 28].freeze,
        [0xfffffe8, 28].freeze,
        [0xffffea, 24].freeze,
        [0x3ffffffc, 30].freeze,
        [0xfffffe9, 28].freeze,
        [0xfffffea, 28].freeze,
        [0x3ffffffd, 30].freeze,
        [0xfffffeb, 28].freeze,
        [0xfffffec, 28].freeze,
        [0xfffffed, 28].freeze,
        [0xfffffee, 28].freeze,
        [0xfffffef, 28].freeze,
        [0xffffff0, 28].freeze,
        [0xffffff1, 28].freeze,
        [0xffffff2, 28].freeze,
        [0x3ffffffe, 30].freeze,
        [0xffffff3, 28].freeze,
        [0xffffff4, 28].freeze,
        [0xffffff5, 28].freeze,
        [0xffffff6, 28].freeze,
        [0xffffff7, 28].freeze,
        [0xffffff8, 28].freeze,
        [0xffffff9, 28].freeze,
        [0xffffffa, 28].freeze,
        [0xffffffb, 28].freeze,
        [0x14,  6].freeze,
        [0x3f8, 10].freeze,
        [0x3f9, 10].freeze,
        [0xffa, 12].freeze,
        [0x1ff9, 13].freeze,
        [0x15,  6].freeze,
        [0xf8,  8].freeze,
        [0x7fa, 11].freeze,
        [0x3fa, 10].freeze,
        [0x3fb, 10].freeze,
        [0xf9,  8].freeze,
        [0x7fb, 11].freeze,
        [0xfa,  8].freeze,
        [0x16,  6].freeze,
        [0x17,  6].freeze,
        [0x18,  6].freeze,
        [0x0,  5].freeze,
        [0x1,  5].freeze,
        [0x2,  5].freeze,
        [0x19,  6].freeze,
        [0x1a,  6].freeze,
        [0x1b,  6].freeze,
        [0x1c,  6].freeze,
        [0x1d,  6].freeze,
        [0x1e,  6].freeze,
        [0x1f,  6].freeze,
        [0x5c,  7].freeze,
        [0xfb,  8].freeze,
        [0x7ffc, 15].freeze,
        [0x20,  6].freeze,
        [0xffb, 12].freeze,
        [0x3fc, 10].freeze,
        [0x1ffa, 13].freeze,
        [0x21,  6].freeze,
        [0x5d,  7].freeze,
        [0x5e,  7].freeze,
        [0x5f,  7].freeze,
        [0x60,  7].freeze,
        [0x61,  7].freeze,
        [0x62,  7].freeze,
        [0x63,  7].freeze,
        [0x64,  7].freeze,
        [0x65,  7].freeze,
        [0x66,  7].freeze,
        [0x67,  7].freeze,
        [0x68,  7].freeze,
        [0x69,  7].freeze,
        [0x6a,  7].freeze,
        [0x6b,  7].freeze,
        [0x6c,  7].freeze,
        [0x6d,  7].freeze,
        [0x6e,  7].freeze,
        [0x6f,  7].freeze,
        [0x70,  7].freeze,
        [0x71,  7].freeze,
        [0x72,  7].freeze,
        [0xfc,  8].freeze,
        [0x73,  7].freeze,
        [0xfd,  8].freeze,
        [0x1ffb, 13].freeze,
        [0x7fff0, 19].freeze,
        [0x1ffc, 13].freeze,
        [0x3ffc, 14].freeze,
        [0x22, 6].freeze,
        [0x7ffd, 15].freeze,
        [0x3, 5].freeze,
        [0x23, 6].freeze,
        [0x4, 5].freeze,
        [0x24, 6].freeze,
        [0x5, 5].freeze,
        [0x25,  6].freeze,
        [0x26,  6].freeze,
        [0x27,  6].freeze,
        [0x6, 5].freeze,
        [0x74,  7].freeze,
        [0x75,  7].freeze,
        [0x28,  6].freeze,
        [0x29,  6].freeze,
        [0x2a,  6].freeze,
        [0x7, 5].freeze,
        [0x2b,  6].freeze,
        [0x76,  7].freeze,
        [0x2c,  6].freeze,
        [0x8,  5].freeze,
        [0x9,  5].freeze,
        [0x2d,  6].freeze,
        [0x77,  7].freeze,
        [0x78,  7].freeze,
        [0x79,  7].freeze,
        [0x7a,  7].freeze,
        [0x7b,  7].freeze,
        [0x7ffe, 15].freeze,
        [0x7fc, 11].freeze,
        [0x3ffd, 14].freeze,
        [0x1ffd, 13].freeze,
        [0xffffffc, 28].freeze,
        [0xfffe6, 20].freeze,
        [0x3fffd2, 22].freeze,
        [0xfffe7, 20].freeze,
        [0xfffe8, 20].freeze,
        [0x3fffd3, 22].freeze,
        [0x3fffd4, 22].freeze,
        [0x3fffd5, 22].freeze,
        [0x7fffd9, 23].freeze,
        [0x3fffd6, 22].freeze,
        [0x7fffda, 23].freeze,
        [0x7fffdb, 23].freeze,
        [0x7fffdc, 23].freeze,
        [0x7fffdd, 23].freeze,
        [0x7fffde, 23].freeze,
        [0xffffeb, 24].freeze,
        [0x7fffdf, 23].freeze,
        [0xffffec, 24].freeze,
        [0xffffed, 24].freeze,
        [0x3fffd7, 22].freeze,
        [0x7fffe0, 23].freeze,
        [0xffffee, 24].freeze,
        [0x7fffe1, 23].freeze,
        [0x7fffe2, 23].freeze,
        [0x7fffe3, 23].freeze,
        [0x7fffe4, 23].freeze,
        [0x1fffdc, 21].freeze,
        [0x3fffd8, 22].freeze,
        [0x7fffe5, 23].freeze,
        [0x3fffd9, 22].freeze,
        [0x7fffe6, 23].freeze,
        [0x7fffe7, 23].freeze,
        [0xffffef, 24].freeze,
        [0x3fffda, 22].freeze,
        [0x1fffdd, 21].freeze,
        [0xfffe9, 20].freeze,
        [0x3fffdb, 22].freeze,
        [0x3fffdc, 22].freeze,
        [0x7fffe8, 23].freeze,
        [0x7fffe9, 23].freeze,
        [0x1fffde, 21].freeze,
        [0x7fffea, 23].freeze,
        [0x3fffdd, 22].freeze,
        [0x3fffde, 22].freeze,
        [0xfffff0, 24].freeze,
        [0x1fffdf, 21].freeze,
        [0x3fffdf, 22].freeze,
        [0x7fffeb, 23].freeze,
        [0x7fffec, 23].freeze,
        [0x1fffe0, 21].freeze,
        [0x1fffe1, 21].freeze,
        [0x3fffe0, 22].freeze,
        [0x1fffe2, 21].freeze,
        [0x7fffed, 23].freeze,
        [0x3fffe1, 22].freeze,
        [0x7fffee, 23].freeze,
        [0x7fffef, 23].freeze,
        [0xfffea, 20].freeze,
        [0x3fffe2, 22].freeze,
        [0x3fffe3, 22].freeze,
        [0x3fffe4, 22].freeze,
        [0x7ffff0, 23].freeze,
        [0x3fffe5, 22].freeze,
        [0x3fffe6, 22].freeze,
        [0x7ffff1, 23].freeze,
        [0x3ffffe0, 26].freeze,
        [0x3ffffe1, 26].freeze,
        [0xfffeb, 20].freeze,
        [0x7fff1, 19].freeze,
        [0x3fffe7, 22].freeze,
        [0x7ffff2, 23].freeze,
        [0x3fffe8, 22].freeze,
        [0x1ffffec, 25].freeze,
        [0x3ffffe2, 26].freeze,
        [0x3ffffe3, 26].freeze,
        [0x3ffffe4, 26].freeze,
        [0x7ffffde, 27].freeze,
        [0x7ffffdf, 27].freeze,
        [0x3ffffe5, 26].freeze,
        [0xfffff1, 24].freeze,
        [0x1ffffed, 25].freeze,
        [0x7fff2, 19].freeze,
        [0x1fffe3, 21].freeze,
        [0x3ffffe6, 26].freeze,
        [0x7ffffe0, 27].freeze,
        [0x7ffffe1, 27].freeze,
        [0x3ffffe7, 26].freeze,
        [0x7ffffe2, 27].freeze,
        [0xfffff2, 24].freeze,
        [0x1fffe4, 21].freeze,
        [0x1fffe5, 21].freeze,
        [0x3ffffe8, 26].freeze,
        [0x3ffffe9, 26].freeze,
        [0xffffffd, 28].freeze,
        [0x7ffffe3, 27].freeze,
        [0x7ffffe4, 27].freeze,
        [0x7ffffe5, 27].freeze,
        [0xfffec, 20].freeze,
        [0xfffff3, 24].freeze,
        [0xfffed, 20].freeze,
        [0x1fffe6, 21].freeze,
        [0x3fffe9, 22].freeze,
        [0x1fffe7, 21].freeze,
        [0x1fffe8, 21].freeze,
        [0x7ffff3, 23].freeze,
        [0x3fffea, 22].freeze,
        [0x3fffeb, 22].freeze,
        [0x1ffffee, 25].freeze,
        [0x1ffffef, 25].freeze,
        [0xfffff4, 24].freeze,
        [0xfffff5, 24].freeze,
        [0x3ffffea, 26].freeze,
        [0x7ffff4, 23].freeze,
        [0x3ffffeb, 26].freeze,
        [0x7ffffe6, 27].freeze,
        [0x3ffffec, 26].freeze,
        [0x3ffffed, 26].freeze,
        [0x7ffffe7, 27].freeze,
        [0x7ffffe8, 27].freeze,
        [0x7ffffe9, 27].freeze,
        [0x7ffffea, 27].freeze,
        [0x7ffffeb, 27].freeze,
        [0xffffffe, 28].freeze,
        [0x7ffffec, 27].freeze,
        [0x7ffffed, 27].freeze,
        [0x7ffffee, 27].freeze,
        [0x7ffffef, 27].freeze,
        [0x7fffff0, 27].freeze,
        [0x3ffffee, 26].freeze,
        [0x3fffffff, 30].freeze
      ].freeze

      ENCODE_TABLE = CODES.map { |c, l| c.to_s(2).rjust(l, "0").freeze }.freeze
    end
  end
end
