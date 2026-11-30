require "json"
require "garnet-jobs"

module Garnet
  record TimingSample, name : Symbol, start : Time::Span, duration : Time::Span

  # Owner-driven, opt-in timing snapshots with bounded history.
  class Diagnostics
    @origin = Time.instant
    @samples = Deque(TimingSample).new
    @counters = {} of Symbol => Int64

    def initialize(@capacity = 1024)
      raise ArgumentError.new("Diagnostic capacity must be positive") unless capacity > 0
    end

    def measure(name : Symbol, &)
      start = Time.instant
      begin
        yield
      ensure
        @samples.shift if @samples.size >= @capacity
        @samples << TimingSample.new(name, start - @origin, Time.instant - start)
      end
    end

    # Records a sample that was timed elsewhere: *start* is a monotonic
    # instant and *duration* its length.
    def record(name : Symbol, start : Time::Instant, duration : Time::Span) : Nil
      @samples.shift if @samples.size >= @capacity
      @samples << TimingSample.new(name, start - @origin, duration)
    end

    # Records GC collections finished since *seen* (a previous return value)
    # as `:gc_collection` samples, and adds their stop-the-world time to the
    # `:gc_pause_us` counter and their number to `:gc_collections`. Needs the
    # pause probe (`GCRuntime::Pauses.install`, done by `GCPolicy`); returns
    # *seen* unchanged without it. Host drivers call this at the frame boundary.
    def record_gc_pauses(seen : UInt64) : UInt64
      return seen unless GCRuntime::Pauses.installed?
      now = Time.instant
      ticks = Crystal::System::Time.ticks.to_i64!
      GCRuntime::Pauses.each_since(seen) do |pause|
        ago = (ticks - pause.start.total_nanoseconds.to_i64).nanoseconds
        record(:gc_collection, now - ago, pause.duration)
        count(:gc_collections)
        count(:gc_pause_us, pause.stop_the_world.total_microseconds.to_i64)
      end
    end

    def count(name : Symbol, by : Int = 1) : Nil
      @counters[name] = (@counters[name]? || 0_i64) + by.to_i64
    end

    def samples : Array(TimingSample)
      @samples.to_a
    end

    def counters : Hash(Symbol, Int64)
      @counters.dup
    end

    # Compatible with Chrome tracing and Perfetto. Call on the simulation owner.
    def write_trace(io : IO) : Nil
      now = (Time.instant - @origin).total_microseconds
      JSON.build(io) do |json|
        json.object do
          json.field "traceEvents" do
            json.array do
              @samples.each do |sample|
                {name: sample.name, ph: "X", pid: Process.pid, tid: 0,
                 ts: sample.start.total_microseconds, dur: sample.duration.total_microseconds}.to_json(json)
              end
              @counters.each do |name, value|
                {name: name, ph: "C", pid: Process.pid, tid: 0, ts: now, args: {value: value}}.to_json(json)
              end
            end
          end
        end
      end
    end
  end
end
