# frozen_string_literal: true

require "helper"

RSpec.describe HTTP2::Connection do
  include FrameHelpers

  let(:conn) { Client.new }
  let(:f) { Framer.new }

  it "tracks promised streams until their close callback without scanning streams" do
    parent = conn.new_stream
    promised = conn.__send__(:activate_stream, id: 2, parent: parent)
    expect(conn.instance_variable_get(:@promised_stream_count)).to eq 1

    promised.emit(:close)
    expect(conn.instance_variable_get(:@promised_stream_count)).to eq 0
    promised.emit(:close)
    expect(conn.instance_variable_get(:@promised_stream_count)).to eq 0
  end

  it "should raise error on connection frames received in an unexpected state" do
    conn.instance_variable_set(:@state, :unknown)

    expect { conn.__send__(:connection_management, ping_frame.merge(flags: 0)) }.to raise_error(ProtocolError)
  end

  context "Headers pre/post processing" do
    let(:conn) do
      client = Client.new
      client << f.generate(settings_frame)
      client
    end

    it "should not concatenate multiple occurences of a header field with the same name" do
      input = [
        ["Content-Type", "text/html"],
        ["Cache-Control", "max-age=60, private"],
        %w[Cache-Control must-revalidate]
      ]
      expected = [
        ["content-type", "text/html"],
        ["cache-control", "max-age=60, private"],
        %w[cache-control must-revalidate]
      ]
      headers = []
      conn.on(:frame) do |bytes|
        headers << f.parse(bytes) if [1, 5, 9].include?(bytes[3].ord)
      end

      stream = conn.new_stream
      stream.headers(input)

      expect(headers.size).to eq 1
      emitted = Decompressor.new.decode(headers.first[:payload])
      expect(emitted).to match_array(expected)
    end

    it "should not split zero-concatenated header field values" do
      input = [*RESPONSE_HEADERS,
               ["cache-control", "max-age=60, private\0must-revalidate"],
               ["content-type", "text/html"],
               ["cookie", "a=b\0c=d; e=f"]]
      expected = [*RESPONSE_HEADERS,
                  ["cache-control", "max-age=60, private\0must-revalidate"],
                  ["content-type", "text/html"],
                  ["cookie", "a=b\0c=d; e=f"]]

      result = nil
      conn.on(:stream) do |stream|
        stream.on(:headers) { |h| result = h }
      end

      stream = conn.new_stream
      stream.send headers_frame
      conn << f.generate(headers_frame.merge(stream: stream.id, payload: Compressor.new.encode(input)))

      expect(result).to eq expected
    end
  end
end
