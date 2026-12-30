# frozen_string_literal: true

require "helper"

describe HTTP2::Header do
  let(:c) { Compressor.new }
  let(:d) { Decompressor.new }

  describe "literal representation" do
    describe "integer" do
      it "should encode 10 using a 5-bit prefix" do
        buf = c.integer(10, 5, buffer: "".b)
        assert_equal [10].pack("C"), buf
        assert_equal 10, d.integer(buf, 5)
      end

      it "should encode 10 using a 0-bit prefix" do
        buf = c.integer(10, 0, buffer: "".b)
        assert_equal [10].pack("C"), buf
        assert_equal 10, d.integer(buf, 0)
      end

      it "should encode 1337 using a 5-bit prefix" do
        buf = c.integer(1337, 5, buffer: "".b)
        assert_equal [31, 128 + 26, 10].pack("C*"), buf
        assert_equal 1337, d.integer(buf, 5)
      end

      it "should encode 1337 using a 0-bit prefix" do
        buf = c.integer(1337, 0, buffer: "".b)
        assert_equal [128 + 57, 10].pack("C*"), buf
        assert_equal 1337, d.integer(buf, 0)
      end

      it "should fail to decode integers over 32 bit" do
        over32bit_int = 4_294_967_296 # next after max 32bit int
        buf = c.integer(over32bit_int, 0, buffer: "".b)
        assert_raises(CompressionError) { d.integer(buf, 0) }
      end
    end

    describe "string" do
      [
        ["with huffman",    :always, 0x80],
        ["without huffman", :never,  0]
      ].each do |desc, option, msb|
        let(:trailer) { "trailer" }

        [
          ["ascii codepoints", "abcdefghij"],
          ["utf-8 codepoints", "éáűőúöüó€"],
          ["long utf-8 strings", "éáűőúöüó€" * 100]
        ].each do |datatype, plain|
          it "should handle #{datatype} #{desc}" do
            # NOTE: don't put this new in before{} because of test case shuffling
            c = Compressor.new(Settings.new(huffman: option))
            str = c.string(plain)
            assert_equal msb, str.getbyte(0) & 0x80

            buf = str + trailer
            assert_equal plain, d.string(buf)
            assert_equal trailer, buf
          end
        end
      end
      describe "choosing shorter representation" do
        [["日本語", :plain],
         ["200", :huffman],
         ["xq", :plain]].each do |string, choice|
          it "should return #{choice} representation" do
            c = Compressor.new(Settings.new(huffman: :shorter))
            wire = c.string(string)
            assert_equal choice == :plain ? 0 : 0x80, wire.getbyte(0) & 0x80
          end
        end
      end
    end
  end

  describe "header representation" do
    it "should handle indexed representation" do
      h = { name: 10, type: :indexed }
      wire = c.header(h)
      assert_equal 0x80, wire.getbyte(0) & 0x80
      assert_equal h[:name] + 1, wire.getbyte(0) & 0x7f
      assert_equal h, d.header(wire)
    end
    it "should raise when decoding indexed representation with index zero" do
      h = { name: 10, type: :indexed }
      wire = c.header(h)
      wire[0] = 0x80.chr(Encoding::BINARY)
      assert_raises(CompressionError) { d.header(wire) }
    end

    describe "literal w/o indexing representation" do
      it "should handle indexed header" do
        h = { name: 10, value: "my-value", type: :noindex }
        wire = c.header(h)
        assert_equal 0x0, wire.getbyte(0) & 0xf0
        assert_equal h[:name] + 1, wire.getbyte(0) & 0x0f
        assert_equal h, d.header(wire)
      end

      it "should handle literal header" do
        h = { name: "x-custom", value: "my-value", type: :noindex }
        wire = c.header(h)
        assert_equal 0x0, wire.getbyte(0) & 0xf0
        assert_equal 0, wire.getbyte(0) & 0x0f
        assert_equal h, d.header(wire)
      end
    end

    describe "literal w/ incremental indexing" do
      it "should handle indexed header" do
        h = { name: 10, value: "my-value", type: :incremental }
        wire = c.header(h)
        assert_equal 0x40, wire.getbyte(0) & 0xc0
        assert_equal h[:name] + 1, wire.getbyte(0) & 0x3f
        assert_equal h, d.header(wire)
      end

      it "should handle literal header" do
        h = { name: "x-custom", value: "my-value", type: :incremental }
        wire = c.header(h)
        assert_equal 0x40, wire.getbyte(0) & 0xc0
        assert_equal 0, wire.getbyte(0) & 0x3f
        assert_equal h, d.header(wire)
      end
    end

    describe "literal never indexed" do
      it "should handle indexed header" do
        h = { name: 10, value: "my-value", type: :neverindexed }
        wire = c.header(h)
        assert_equal 0x10, wire.getbyte(0) & 0xf0
        assert_equal h[:name] + 1, wire.getbyte(0) & 0x0f
        assert_equal h, d.header(wire)
      end

      it "should handle literal header" do
        h = { name: "x-custom", value: "my-value", type: :neverindexed }
        wire = c.header(h)
        assert_equal 0x10, wire.getbyte(0) & 0xf0
        assert_equal 0, wire.getbyte(0) & 0x0f
        assert_equal h, d.header(wire)
      end
    end
  end

  describe "shared compression context" do
    let(:cc) { EncodingContext.new }

    it "should be initialized with empty headers" do
      assert_empty cc.table
    end

    describe "processing" do
      [
        ["no indexing", :noindex],
        ["never indexed", :neverindexed]
      ].each do |desc, type|
        describe desc.to_s do
          it "should process indexed header with literal value" do
            original_table = cc.table

            emit = cc.process(name: 4, value: "/path", type: type)
            assert_equal [":path", "/path"], emit
            assert_equal original_table, cc.table
          end

          it "should process literal header with literal value" do
            original_table = cc.table

            emit = cc.process(name: "x-custom", value: "random", type: type)
            assert_equal %w[x-custom random], emit
            assert_equal original_table, cc.table
          end
        end
      end

      describe "incremental indexing" do
        it "should process indexed header with literal value" do
          original_table = cc.table.dup

          emit = cc.process(name: 4, value: "/path", type: :incremental)
          assert_equal [":path", "/path"], emit
          assert_equal [[":path", "/path"]], cc.table - original_table
        end

        it "should process literal header with literal value" do
          original_table = cc.table.dup

          cc.process(name: "x-custom", value: "random", type: :incremental)
          assert_equal [%w[x-custom random]], cc.table - original_table
        end
      end

      describe "size bounds" do
        it "should drop headers from end of table" do
          cc = EncodingContext.new(Settings.new(table_size: 2048))
          cc.process(name: "test1", value: "1" * 1024, type: :incremental)
          cc.process(name: "test2", value: "2" * 500, type: :incremental)

          original_table = cc.table.dup
          original_size = original_table.join.bytesize + (original_table.size * 32)

          cc.process(name: "x-custom",
                     value: "a" * (2048 - original_size),
                     type: :incremental)

          assert_equal "x-custom", cc.table.first[0]
          assert_equal original_table.size, cc.table.size # number of entries
        end
      end

      it "should clear table if entry exceeds table size" do
        cc = EncodingContext.new(Settings.new(table_size: 2048))
        cc.process(name: "test1", value: "1" * 1024, type: :incremental)
        cc.process(name: "test2", value: "2" * 500, type: :incremental)

        h = { name: "x-custom", value: "a", index: 0, type: :incremental }
        e = { name: "large", value: "a" * 2048, index: 0 }

        cc.process(h)
        cc.process(e.merge(type: :incremental))
        assert_empty cc.table
      end

      it "should shrink table if set smaller size" do
        cc = EncodingContext.new(Settings.new(table_size: 2048))
        cc.listen_on_table do
          cc.process(name: "test1", value: "1" * 1024, type: :incremental)
          cc.process(name: "test2", value: "2" * 500, type: :incremental)
        end

        cc.process(type: :changetablesize, value: 1500)
        assert_same 1, cc.table.size
        assert_equal "test2", cc.table.first[0]
      end

      it "should reject table size update if exceed limit" do
        cc = EncodingContext.new(Settings.new(table_size: 4096))

        assert_raises(CompressionError) { cc.process(type: :changetablesize, value: 150_000_000) }
      end

      it "should accept table size update up to increased maximum" do
        cc = EncodingContext.new(Settings.new(table_size: 4096))
        cc.max_table_size = 8192

        cc.process(type: :changetablesize, value: 8192)
        assert_raises(CompressionError) { cc.process(type: :changetablesize, value: 8193) }
      end

      it "should not change table size when maximum is reduced" do
        cc = EncodingContext.new(Settings.new(table_size: 2048))
        cc.process(name: "test1", value: "1" * 1024, type: :incremental)
        cc.max_table_size = 0

        assert_equal 1, cc.table.size
      end

      it "should require table size update when maximum is reduced below table size" do
        cc = EncodingContext.new
        cc.max_table_size = 256

        assert_raises(CompressionError) { cc.process(name: 1, type: :indexed) }
      end

      it "should require smallest maximum when maximum is reduced and increased" do
        cc = EncodingContext.new
        cc.max_table_size = 256
        cc.max_table_size = 4096

        cc.process(type: :changetablesize, value: 1024)
        assert_raises(CompressionError) { cc.process(name: 1, type: :indexed) }

        cc = EncodingContext.new
        cc.max_table_size = 256
        cc.max_table_size = 4096

        cc.process(type: :changetablesize, value: 256)
        cc.process(type: :changetablesize, value: 4096)
        cc.process(name: 1, type: :indexed)
      end

      it "should reject table size update after adding entries to the table" do
        cc.process(name: "x-custom", value: "random", type: :incremental)

        err = assert_raises(CompressionError) { cc.process(type: :changetablesize, value: 1024) }
        assert_match(/after adding elements/, err.message)
      end

      it "should raise when indexed representation is past the dynamic table" do
        err = assert_raises(CompressionError) do
          cc.process(name: EncodingContext::STATIC_TABLE_SIZE, type: :indexed)
        end
        assert_match(/Index too large/, err.message)
      end

      it "should raise on uppercase literal header names" do
        err = assert_raises(ProtocolError) do
          cc.process(name: "X-Custom", value: "random", type: :noindex)
        end
        assert_match(/uppercase/, err.message)
      end

      unless defined?(RBS)
        it "should raise on unknown representation type" do
          err = assert_raises(CompressionError) do
            cc.process(name: "x-custom", value: "random", type: :bogus)
          end
          assert_match(/Invalid type/, err.message)
        end
      end
    end

    describe "dup" do
      it "should copy the dynamic table" do
        cc.process(name: "x-custom", value: "random", type: :incremental)

        other = cc.dup
        assert_equal cc.table, other.table
        assert_equal cc.current_table_size, other.current_table_size
        assert_equal %w[x-custom random], other.dereference(EncodingContext::STATIC_TABLE_SIZE)

        # does not share the dynamic table with the original
        other.process(name: "x-custom", value: "other", type: :incremental)
        other.process(name: "x-other", value: "value", type: :incremental)

        assert_equal [%w[x-custom random]], cc.table
        assert_equal [%w[x-other value], %w[x-custom other], %w[x-custom random]], other.table
        assert_equal other.table.sum { |k, v| k.bytesize + v.bytesize + 32 }, other.current_table_size

        # indexes the copied entries
        cmds = []
        other.encode([%w[x-other value], %w[x-custom random]]) { |cmd| cmds << cmd }
        assert_equal [
          { name: EncodingContext::STATIC_TABLE_SIZE, type: :indexed },
          { name: EncodingContext::STATIC_TABLE_SIZE + 2, type: :indexed }
        ], cmds
      end
    end

    describe "table size updates" do
      def updates(buffer)
        cmds = []
        dc = Decompressor.new
        until buffer.empty?
          cmd = dc.header(buffer)
          break unless cmd[:type] == :changetablesize

          cmds << cmd[:value]
        end
        cmds
      end

      it "should not emit table size update without changes" do
        assert_empty updates(c.encode(REQUEST_HEADERS))
      end

      it "should emit table size update in the next header block after maximum is reduced" do
        c.max_table_size = 256

        assert_equal [256], updates(c.encode(REQUEST_HEADERS))
        assert_empty updates(c.encode(REQUEST_HEADERS))
      end

      it "should emit smallest and final table size when maximum is reduced and increased" do
        c.max_table_size = 256
        c.max_table_size = 1024

        assert_equal [256, 1024], updates(c.encode(REQUEST_HEADERS))
      end

      it "should emit smallest table size when maximum is reduced and restored" do
        c.max_table_size = 256
        c.max_table_size = 4096

        assert_equal [256, 4096], updates(c.encode(REQUEST_HEADERS))
      end

      it "should not grow table above own table size" do
        c.max_table_size = 65_536

        assert_empty updates(c.encode(REQUEST_HEADERS))
      end

      it "should keep decoder in sync" do
        d.max_table_size = 0
        c.max_table_size = 0

        3.times do
          assert_equal REQUEST_HEADERS, d.decode(c.encode(REQUEST_HEADERS))
        end
        assert_empty(d.instance_eval { @cc.table })
      end
    end

    describe "encode" do
      it "downcases the field" do
        uppercase_cmd = nil
        EncodingContext.new.encode([%w[Content-Length 5]]) { |cmd| uppercase_cmd = cmd }
        lowercase_cmd = nil
        EncodingContext.new.encode([%w[content-Length 5]]) { |cmd| lowercase_cmd = cmd }

        assert_equal lowercase_cmd, uppercase_cmd
      end

      it "fills :path if empty" do
        no_path = nil
        EncodingContext.new.encode([[":path", ""]]) { |cmd| no_path = cmd }
        yes_path = nil
        EncodingContext.new.encode([[":path", "/"]]) { |cmd| yes_path = cmd }
        assert_equal yes_path, no_path
      end

      it "uses literals without indexing when indexing is disabled" do
        cc = EncodingContext.new(Settings.new(index: :never))
        cmds = []
        cc.encode([%w[x-custom random]]) { |cmd| cmds << cmd }

        assert_equal [{ name: "x-custom", value: "random", type: :noindex }], cmds
        assert_empty cc.table
      end

      it "only references the static table when indexing is static" do
        cc = EncodingContext.new(Settings.new(index: :static))
        cmds = []
        cc.encode([[":method", "GET"], %w[x-custom random], %w[x-custom random]]) { |cmd| cmds << cmd }

        assert_equal [
          { name: 1, type: :indexed },
          { name: "x-custom", value: "random", type: :noindex },
          { name: "x-custom", value: "random", type: :noindex }
        ], cmds
      end
    end
  end

  spec_examples = [
    { title: "D.3. Request Examples without Huffman",
      type: :request,
      table_size: 4096,
      huffman: :never,
      streams: [
        { wire: "8286 8441 0f77 7777 2e65 7861 6d70 6c65
                 2e63 6f6d",
          emitted: [
            [":method", "GET"],
            [":scheme", "http"],
            [":path", "/"],
            [":authority", "www.example.com"]
          ],
          table: [
            [":authority", "www.example.com"]
          ],
          table_size: 57 },
        { wire: "8286 84be 5808 6e6f 2d63 6163 6865",
          emitted: [
            [":method", "GET"],
            [":scheme", "http"],
            [":path", "/"],
            [":authority", "www.example.com"],
            %w[cache-control no-cache]
          ],
          table: [
            %w[cache-control no-cache],
            [":authority", "www.example.com"]
          ],
          table_size: 110 },
        { wire: "8287 85bf 400a 6375 7374 6f6d 2d6b 6579
                 0c63 7573 746f 6d2d 7661 6c75 65",
          emitted: [
            [":method", "GET"],
            [":scheme", "https"],
            [":path", "/index.html"],
            [":authority", "www.example.com"],
            %w[custom-key custom-value]
          ],
          table: [
            %w[custom-key custom-value],
            %w[cache-control no-cache],
            [":authority", "www.example.com"]
          ],
          table_size: 164 }
      ] },
    { title: "D.4.  Request Examples with Huffman",
      type: :request,
      table_size: 4096,
      huffman: :always,
      streams: [
        { wire: "8286 8441 8cf1 e3c2 e5f2 3a6b a0ab 90f4 ff",
          emitted: [
            [":method", "GET"],
            [":scheme", "http"],
            [":path", "/"],
            [":authority", "www.example.com"]
          ],
          table: [
            [":authority", "www.example.com"]
          ],
          table_size: 57 },
        { wire: "8286 84be 5886 a8eb 1064 9cbf",
          emitted: [
            [":method", "GET"],
            [":scheme", "http"],
            [":path", "/"],
            [":authority", "www.example.com"],
            %w[cache-control no-cache]
          ],
          table: [
            %w[cache-control no-cache],
            [":authority", "www.example.com"]
          ],
          table_size: 110 },
        { wire: "8287 85bf 4088 25a8 49e9 5ba9 7d7f 8925
                 a849 e95b b8e8 b4bf",
          emitted: [
            [":method", "GET"],
            [":scheme", "https"],
            [":path", "/index.html"],
            [":authority", "www.example.com"],
            %w[custom-key custom-value]
          ],
          table: [
            %w[custom-key custom-value],
            %w[cache-control no-cache],
            [":authority", "www.example.com"]
          ],
          table_size: 164 }
      ] },
    { title: "D.4.a.  Request Examples with Huffman - Client Handling of Improperly Ordered Headers",
      type: :request,
      table_size: 4096,
      huffman: :always,
      streams: [
        { wire: "8286 8441 8cf1 e3c2 e5f2 3a6b a0ab 90f4 ff",
          emitted: [
            [":method", "GET"],
            [":scheme", "http"],
            [":path", "/"],
            [":authority", "www.example.com"]
          ],
          table: [
            [":authority", "www.example.com"]
          ],
          table_size: 57 },
        { wire: "8286 84be 5886 a8eb 1064 9cbf",
          emitted: [
            [":method", "GET"],
            [":scheme", "http"],
            %w[cache-control no-cache],
            [":path", "/"],
            [":authority", "www.example.com"]
          ],
          table: [
            %w[cache-control no-cache],
            [":authority", "www.example.com"]
          ],
          table_size: 110 },
        { wire: "8287 85bf 4088 25a8 49e9 5ba9 7d7f 8925
                 a849 e95b b8e8 b4bf",
          emitted: [
            [":method", "GET"],
            [":scheme", "https"],
            %w[custom-key custom-value],
            [":path", "/index.html"],
            [":authority", "www.example.com"]
          ],
          table: [
            %w[custom-key custom-value],
            %w[cache-control no-cache],
            [":authority", "www.example.com"]
          ],
          table_size: 164 }
      ] },
    { title: "D.4.b.  Request Examples with Huffman - Server Handling of Improperly Ordered Headers",
      type: :request,
      bypass_encoder: true,
      table_size: 4096,
      huffman: :always,
      streams: [
        { wire: "8286408825a849e95ba97d7f8925a849e95bb8e8b4bf84418cf1e3c2e5f23a6ba0ab90f4ff",
          emitted: [
            [":method", "GET"],
            [":scheme", "http"],
            %w[custom-key custom-value],
            [":path", "/"],
            [":authority", "www.example.com"]
          ],
          table: [
            %w[custom-key custom-value],
            [":authority", "www.example.com"]
          ],
          table_size: 111,
          has_bad_headers: true }
      ] },
    { title: "D.5.  Response Examples without Huffman",
      type: :response,
      table_size: 256,
      huffman: :never,
      streams: [
        { wire: "4803 3330 3258 0770 7269 7661 7465 611d
                 4d6f 6e2c 2032 3120 4f63 7420 3230 3133
                 2032 303a 3133 3a32 3120 474d 546e 1768
                 7474 7073 3a2f 2f77 7777 2e65 7861 6d70
                 6c65 2e63 6f6d",
          emitted: [
            [":status", "302"],
            %w[cache-control private],
            ["date", "Mon, 21 Oct 2013 20:13:21 GMT"],
            ["location", "https://www.example.com"]
          ],
          table: [
            ["location", "https://www.example.com"],
            ["date", "Mon, 21 Oct 2013 20:13:21 GMT"],
            %w[cache-control private],
            [":status", "302"]
          ],
          table_size: 222 },
        { wire: "4803 3330 37c1 c0bf",
          emitted: [
            [":status", "307"],
            %w[cache-control private],
            ["date", "Mon, 21 Oct 2013 20:13:21 GMT"],
            ["location", "https://www.example.com"]
          ],
          table: [
            [":status", "307"],
            ["location", "https://www.example.com"],
            ["date", "Mon, 21 Oct 2013 20:13:21 GMT"],
            %w[cache-control private]
          ],
          table_size: 222 },
        { wire: "88c1 611d 4d6f 6e2c 2032 3120 4f63 7420
                 3230 3133 2032 303a 3133 3a32 3220 474d
                 54c0 5a04 677a 6970 7738 666f 6f3d 4153
                 444a 4b48 514b 425a 584f 5157 454f 5049
                 5541 5851 5745 4f49 553b 206d 6178 2d61
                 6765 3d33 3630 303b 2076 6572 7369 6f6e
                 3d31",
          emitted: [
            [":status", "200"],
            %w[cache-control private],
            ["date", "Mon, 21 Oct 2013 20:13:22 GMT"],
            ["location", "https://www.example.com"],
            %w[content-encoding gzip],
            ["set-cookie", "foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1"]
          ],
          table: [
            ["set-cookie", "foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1"],
            %w[content-encoding gzip],
            ["date", "Mon, 21 Oct 2013 20:13:22 GMT"]
          ],
          table_size: 215 }
      ] },
    { title: "D.6.  Response Examples with Huffman",
      type: :response,
      table_size: 256,
      huffman: :always,
      streams: [
        { wire: "4882 6402 5885 aec3 771a 4b61 96d0 7abe
                 9410 54d4 44a8 2005 9504 0b81 66e0 82a6
                 2d1b ff6e 919d 29ad 1718 63c7 8f0b 97c8
                 e9ae 82ae 43d3",
          emitted: [
            [":status", "302"],
            %w[cache-control private],
            ["date", "Mon, 21 Oct 2013 20:13:21 GMT"],
            ["location", "https://www.example.com"]
          ],
          table: [
            ["location", "https://www.example.com"],
            ["date", "Mon, 21 Oct 2013 20:13:21 GMT"],
            %w[cache-control private],
            [":status", "302"]
          ],
          table_size: 222 },
        { wire: "4883 640e ffc1 c0bf",
          emitted: [
            [":status", "307"],
            %w[cache-control private],
            ["date", "Mon, 21 Oct 2013 20:13:21 GMT"],
            ["location", "https://www.example.com"]
          ],
          table: [
            [":status", "307"],
            ["location", "https://www.example.com"],
            ["date", "Mon, 21 Oct 2013 20:13:21 GMT"],
            %w[cache-control private]
          ],
          table_size: 222 },
        { wire: "88c1 6196 d07a be94 1054 d444 a820 0595
                 040b 8166 e084 a62d 1bff c05a 839b d9ab
                 77ad 94e7 821d d7f2 e6c7 b335 dfdf cd5b
                 3960 d5af 2708 7f36 72c1 ab27 0fb5 291f
                 9587 3160 65c0 03ed 4ee5 b106 3d50 07",
          emitted: [
            [":status", "200"],
            %w[cache-control private],
            ["date", "Mon, 21 Oct 2013 20:13:22 GMT"],
            ["location", "https://www.example.com"],
            %w[content-encoding gzip],
            ["set-cookie", "foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1"]
          ],
          table: [
            ["set-cookie", "foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1"],
            %w[content-encoding gzip],
            ["date", "Mon, 21 Oct 2013 20:13:22 GMT"]
          ],
          table_size: 215 }
      ] },
    { title: "D.6.a.  Response Examples with Huffman - dynamic table size updates should not trigger exceptions",
      type: :response,
      table_size: 4096,
      huffman: :always,
      bypass_encoder: true,
      streams: [
        { wire: "2088 7689 aa63 55e5 80ae 16d7 17",
          emitted: [
            [":status", "200"],
            ["server", "nginx/1.15.2"]
          ],
          table: [],
          table_size: 0 }
      ] }
  ]

  describe "decode" do
    spec_examples.each do |ex|
      describe "spec example #{ex[:title]}" do
        ex[:streams].size.times do |nth|
          describe "request #{nth + 1}" do
            let(:dc) { Decompressor.new(Settings.new(table_size: ex[:table_size])) }
            before do
              (0...nth).each do |i|
                bytes = [ex[:streams][i][:wire].delete(" \n")].pack("H*")
                if ex[:streams][i][:has_bad_headers]
                  assert_raises(ProtocolError) { dc.decode(bytes) }
                else
                  dc.decode(bytes)
                end
              end
              unless ex[:streams][nth][:has_bad_headers]
                bytes = [ex[:streams][nth][:wire].delete(" \n")].pack("H*")
                @emitted = dc.decode(bytes)
              end
            end
            if ex[:streams][nth][:has_bad_headers]
              it "should raise CompressionError" do
                bytes = [ex[:streams][nth][:wire].delete(" \n")].pack("H*")
                assert_raises(ProtocolError) { dc.decode(bytes) }
              end
            else
              it "should emit expected headers" do
                # partitioned compare
                pseudo_headers, headers = ex[:streams][nth][:emitted].partition { |f, _| f.start_with? ":" }
                partitioned_headers = pseudo_headers + headers
                assert_equal partitioned_headers, @emitted
              end
              it "should update header table" do
                assert_equal(ex[:streams][nth][:table], dc.instance_eval { @cc.table })
              end
              it "should compute header table size" do
                assert_equal(ex[:streams][nth][:table_size], dc.instance_eval { @cc.current_table_size })
              end
            end
          end
        end
      end
    end
  end

  describe "encode" do
    spec_examples.each do |ex|
      next if ex[:bypass_encoder]

      describe "spec example #{ex[:title]}" do
        ex[:streams].size.times do |nth|
          describe "request #{nth + 1}" do
            let(:cc) do
              Compressor.new(Settings.new(table_size: ex[:table_size], huffman: ex[:huffman]))
            end
            before do
              (0...nth).each do |i|
                if ex[:streams][i][:has_bad_headers]
                  cc.encode(ex[:streams][i][:emitted], ensure_proper_ordering: false)
                else
                  cc.encode(ex[:streams][i][:emitted])
                end
              end
            end
            subject do
              if ex[:streams][nth][:has_bad_headers]
                cc.encode(ex[:streams][nth][:emitted], ensure_proper_ordering: false)
              else
                cc.encode(ex[:streams][nth][:emitted])
              end
            end
            it "should emit expected bytes on wire" do
              assert_equal ex[:streams][nth][:wire].delete(" \n"), subject.unpack1("H*")
            end
            unless ex[:streams][nth][:has_bad_headers]
              it "should update header table" do
                subject
                assert_equal(ex[:streams][nth][:table], cc.instance_eval { @cc.table })
              end
              it "should compute header table size" do
                subject
                assert_equal(ex[:streams][nth][:table_size], cc.instance_eval { @cc.current_table_size })
              end
            end
          end
        end
      end
    end
  end
end
