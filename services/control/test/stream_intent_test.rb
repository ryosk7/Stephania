# frozen_string_literal: true

require_relative "test_helper"

# Restart reconciliation (docs/IPC.md): a stream the operator started is
# put back on air when the engine restarts (OOM kill, crash), within the
# same boot and a bounded number of times.
class StreamIntentTest < Minitest::Test
  def test_resumes_only_for_a_new_idle_engine_in_the_same_boot
    intent = StreamIntent.new(nil, boot_id: "b1")
    assert_nil intent.resume_for({"instance_id" => "i2", "streaming_requested" => false}), "nothing wanted"
    intent.live!("i1")
    assert_nil intent.resume_for({"instance_id" => "i1", "streaming_requested" => false}), "same engine: not a restart"
    assert_nil intent.resume_for({"instance_id" => "i2", "streaming_requested" => true}), "already streaming"
    assert_equal :resume, intent.resume_for({"instance_id" => "i2", "streaming_requested" => false})
  end

  def test_another_boot_starts_idle
    dir = Dir.mktmpdir
    path = File.join(dir, "stream-intent.json")
    StreamIntent.new(path, boot_id: "b1").live!("i1")
    assert_equal 0o600, File.stat(path).mode & 0o777
    after_reboot = StreamIntent.new(path, boot_id: "b2")
    assert after_reboot.live?
    assert_equal :give_up, after_reboot.resume_for({"instance_id" => "i9", "streaming_requested" => false})
    refute after_reboot.live?
    refute File.exist?(path)
  ensure
    FileUtils.remove_entry(dir)
  end

  def test_survives_a_control_restart_and_bounds_resumes
    dir = Dir.mktmpdir
    path = File.join(dir, "stream-intent.json")
    StreamIntent.new(path, boot_id: "b1").live!("i1", now: 1000.0)
    intent = StreamIntent.new(path, boot_id: "b1") # a new control process
    StreamIntent::MAX_RESUMES.times do |n|
      assert_equal :resume, intent.resume_for({"instance_id" => "r#{n}", "streaming_requested" => false}, now: 1000 + n)
      intent.resumed!("r#{n}", now: 1000.0 + n)
    end
    assert_equal :give_up, intent.resume_for({"instance_id" => "x", "streaming_requested" => false}, now: 1010)
    refute intent.live?
    # Resumes older than the window no longer count.
    intent.live!("i1", now: 1000.0)
    StreamIntent::MAX_RESUMES.times { |n| intent.resumed!("r#{n}", now: 1000.0 + n) }
    assert_equal :resume, intent.resume_for({"instance_id" => "y", "streaming_requested" => false}, now: 1003 + StreamIntent::RESUME_WINDOW)
  ensure
    FileUtils.remove_entry(dir)
  end

  def test_ends_when_its_engine_stops_streaming_after_the_start
    intent = StreamIntent.new(nil, boot_id: "b1")
    intent.live!("i1", now: 100.0)
    refute intent.ended_by?({"instance_id" => "i1", "streaming_requested" => false}, 99.5), "status read before the start"
    refute intent.ended_by?({"instance_id" => "i2", "streaming_requested" => false}, 101.0), "another engine (restarted)"
    refute intent.ended_by?({"instance_id" => "i1", "streaming_requested" => true}, 101.0)
    assert intent.live?
    assert intent.ended_by?({"instance_id" => "i1", "streaming_requested" => false}, 101.0)
    refute intent.live?
  end

  def test_malformed_file_is_not_live
    dir = Dir.mktmpdir
    path = File.join(dir, "stream-intent.json")
    File.write(path, "{")
    refute StreamIntent.new(path, boot_id: "b1").live?
    File.write(path, JSON.generate(live: true, resumes: "x"))
    refute StreamIntent.new(path, boot_id: "b1").live?
  ensure
    FileUtils.remove_entry(dir)
  end
end

class StreamResumeTest < Minitest::Test
  include Rack::Test::Methods

  TOKEN = "r" * 32
  OUTPUT = "rtmps://a.rtmps.youtube.com/live2/abcd-efgh-ijkl-mnop-wxyz"

  # An engine process: restart gives it a new instance id and drops the
  # stream (what an OOM kill and systemd's restart do).
  class Engine
    attr_reader :calls
    attr_accessor :down, :refuse_start

    def initialize
      @calls = []
      @generation = 1
      @streaming = false
    end

    def instance = "i#{@generation}"

    def restart!
      @generation += 1
      @streaming = false
    end

    def give_up! = @streaming = false

    def call(method, params = nil, request_id: nil)
      raise EngineClient::Unavailable, "down" if down

      @calls << [method, params]
      case method
      when "engine.status" then {"instance_id" => instance, "state" => @streaming ? "native_worker_active" : "idle",
                                 "streaming_requested" => @streaming, "native_worker_running" => @streaming, "last_error" => ""}
      when "stream.start"
        raise EngineClient::RemoteError.new("engine_start_failed", "no output") if refuse_start

        @streaming = true
        {"accepted" => true, "streaming_requested" => true}
      when "stream.stop"
        @streaming = false
        {"accepted" => true, "streaming_requested" => false}
      else raise EngineClient::RemoteError.new("invalid_params", "unexpected #{method}")
      end
    end

    def starts = @calls.select { |m, _| m == "stream.start" }
  end

  def app = Control

  def setup
    Control.configure_storage(":memory:")
    Control.configure_events(interval: 60)
    Control.token = TOKEN
    @engine = Engine.new
    Control.engine = @engine
    Control.stream_output = OutputStore.new(nil)
    Control.stream_output.save("rtmps://a.rtmps.youtube.com/live2", "abcd-efgh-ijkl-mnop-wxyz")
    @published = []
    published = @published
    Control.events.define_singleton_method(:publish) { |event, data| published << event; super(event, data) }
    header "Host", "localhost"
    header "Authorization", "Bearer #{TOKEN}"
    Control.poller.tick # control sees the engine
  end

  def teardown
    Control.stream_output = OutputStore.new(nil)
    Control.configure_storage(":memory:")
  end

  def start_stream
    post "/api/v1/stream/start"
    assert_equal 202, last_response.status, last_response.body
  end

  def test_a_restarted_engine_is_put_back_on_air_with_the_stored_destination
    start_stream
    Control.poller.tick
    @engine.restart!
    Control.poller.tick
    assert_equal 2, @engine.starts.size, "stream.start re-issued after the restart"
    assert_equal({output: OUTPUT}, @engine.starts.last[1])
    assert_includes @published, "engine.restarted"
    assert_includes @published, "stream.resumed"
    Control.poller.tick
    assert_equal 2, @engine.starts.size, "once per restart"
    # An outage before the new instance appears is the same.
    @engine.down = true
    Control.poller.tick
    @engine.down = false
    @engine.restart!
    Control.poller.tick
    assert_equal 3, @engine.starts.size
  end

  def test_the_operators_stop_and_the_engines_own_stop_end_the_intent
    start_stream
    post "/api/v1/stream/stop"
    assert_equal 200, last_response.status
    @engine.restart!
    Control.poller.tick
    assert_equal 1, @engine.starts.size, "stopped by the operator: stays idle"

    start_stream
    Control.poller.tick
    @engine.give_up! # e.g. the stream key was rejected
    Control.poller.tick
    @engine.restart!
    Control.poller.tick
    assert_equal 2, @engine.starts.size, "the engine stopped on its own: not resumed"
  end

  def test_a_crash_loop_is_not_resumed_forever
    start_stream
    (StreamIntent::MAX_RESUMES + 2).times do
      @engine.restart!
      Control.poller.tick
    end
    assert_equal 1 + StreamIntent::MAX_RESUMES, @engine.starts.size
    assert_includes @published, "stream.resume_abandoned"
    refute Control.stream_intent.live?
  end

  def test_a_refused_resume_is_not_retried
    start_stream
    @engine.refuse_start = true
    @engine.restart!
    Control.poller.tick
    refute Control.stream_intent.live?
    assert_includes @published, "stream.resume_abandoned"
  end
end
