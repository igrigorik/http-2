# frozen_string_literal: true

require "helper"

describe HTTP2::Emitter do
  class Worker
    include Emitter

    def initialize
      @listeners = Hash.new { |hash, key| hash[key] = [] }
    end
  end

  let(:w) { Worker.new }
  before(:each) do
    @cnt = 0
  end

  it "should raise error on missing callback" do
    w.on(:a) {}
    assert_raises(ArgumentError) { w.on(:a) }
  end

  it "should allow multiple callbacks on single event" do
    cnt = 0
    w.on(:a) { cnt += 1 }
    w.on(:a) { cnt += 1 }
    w.emit(:a)

    assert_equal 2, cnt
  end

  it "should execute callback with optional args" do
    args = nil
    w.on(:a) { |a| args = a }
    w.emit(:a, 123)

    assert_equal 123, args
  end

  it "should pass emitted callbacks to listeners" do
    cnt = 0
    w.on(:a)   { |&block| block.call }
    w.once(:a) { |&block| block.call }
    w.emit(:a) { cnt += 1 }

    assert_equal 2, cnt
  end

  it "should allow events with no callbacks" do
    w.emit(:missing)
  end

  it "should execute callback exactly once" do
    cnt = 0
    w.on(:a)   { cnt += 1 }
    w.once(:a) { cnt += 1 }
    w.emit(:a)
    w.emit(:a)

    assert_equal 3, cnt
  end
end
