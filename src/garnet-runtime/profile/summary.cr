module Garnet::Profile
  # Order statistics of a set of millisecond (or other) values.
  record Stats, count : Int32, min : Float64, mean : Float64, p50 : Float64, p95 : Float64, p99 : Float64, max : Float64 do
    include JSON::Serializable

    EMPTY = new(0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)

    # Statistics of *values*, which this sorts in place.
    def self.of(values : Array(Float64)) : Stats
      return EMPTY if values.empty?
      values.sort!
      new(values.size, values.first.round(4), (values.sum / values.size).round(4), rank(values, 0.5).round(4),
        rank(values, 0.95).round(4), rank(values, 0.99).round(4), values.last.round(4))
    end

    # The nearest-rank percentile *fraction* of the sorted *values*.
    def self.rank(values : Array(Float64), fraction : Float64) : Float64
      values[((values.size * fraction).ceil.to_i - 1).clamp(0, values.size - 1)]
    end
  end

  # Per-name statistics of an ECS system or user span.
  record SystemSummary, name : String, phase : String, frames : Int32, runs_per_frame : Float64, milliseconds : Stats,
    allocated_kb : Stats = Stats::EMPTY do
    include JSON::Serializable
  end

  # Per-name statistics of a render pass. *gpu_milliseconds* is `nil` when
  # the backend couldn't time it.
  record PassSummary, name : String, frames : Int32, cpu_milliseconds : Stats, gpu_milliseconds : Stats?,
    draws : Float64, instances : Float64, triangles : Float64, allocated_kb : Stats = Stats::EMPTY do
    include JSON::Serializable
  end

  # A frame much slower than its neighbours.
  record Hitch, frame : UInt32, milliseconds : Float64, gc_pause_milliseconds : Float64, markers : Array(String) do
    include JSON::Serializable
  end

  # A `Profile.mark` occurrence.
  record Marker, frame : UInt32, name : String, seconds : Float64 do
    include JSON::Serializable
  end

  # A counter's range over the selection.
  record CounterSummary, name : String, samples : Int32, min : Float64, max : Float64, mean : Float64, last : Float64 do
    include JSON::Serializable
  end

  # Statistics over a session's frames, from `Session#summary`.
  class Summary
    # Upper bounds of the frame-time histogram, in milliseconds: 240, 120,
    # 90, 60, 50, 30 and 20 frames per second. The last bucket holds
    # everything slower.
    HISTOGRAM_BOUNDS = [4.17, 8.33, 11.11, 16.67, 20.0, 33.33, 50.0]
    # How many of the slowest hitches are listed.
    MAX_HITCHES = 20
    # How many markers are listed.
    MAX_MARKERS = 200

    getter meta : Hash(String, JSON::Any)
    getter first_frame : UInt32?
    getter last_frame : UInt32?
    getter frames : Int32
    getter seconds : Float64
    getter frame_milliseconds : Stats
    getter work_milliseconds : Stats
    # Frame counts per `HISTOGRAM_BOUNDS` bucket, plus one for slower frames.
    getter histogram : Array(Int32)
    getter hitch_threshold_ms : Float64
    getter hitches : Array(Hitch)
    getter systems : Array(SystemSummary)
    getter phases : Hash(String, Stats)
    getter passes : Array(PassSummary)
    getter draws : Stats
    getter triangles : Stats
    getter gpu_milliseconds : Stats?
    getter gc_collections : Int32
    getter gc_pause_milliseconds : Stats
    getter gc_stop_the_world_milliseconds : Stats
    getter heap_megabytes : Stats
    getter allocated_kilobytes_per_frame : Stats
    getter jobs_completed_per_frame : Stats
    getter jobs_busy_milliseconds : Stats
    getter markers : Array(Marker)
    getter counters : Array(CounterSummary)

    def initialize(session : Session, from : UInt32?, to : UInt32?, hitch_ms : Float64?)
      @meta = session.meta
      inside = ->(frame : UInt32) { (from.nil? || frame >= from) && (to.nil? || frame <= to) }
      frames = session.frames.select { |frame| inside.call(frame.index) }
      @frames = frames.size
      @first_frame = frames.first?.try(&.index)
      @last_frame = frames.last?.try(&.index)
      @seconds = frames.sum(&.interval_ns) / 1e9
      intervals = frames.map(&.interval_ns./(1e6))
      @frame_milliseconds = Stats.of(intervals.dup)
      @work_milliseconds = Stats.of(frames.map(&.work_ns./(1e6)))
      @histogram = Array.new(HISTOGRAM_BOUNDS.size + 1, 0)
      intervals.each { |millis| @histogram[HISTOGRAM_BOUNDS.index { |bound| millis <= bound } || HISTOGRAM_BOUNDS.size] += 1 }

      @systems = summarize_systems(session, inside)
      @phases = summarize_phases(session, inside)
      @passes = summarize_passes(session, inside)
      per_frame_draws = Hash(UInt32, Float64).new(0.0)
      per_frame_triangles = Hash(UInt32, Float64).new(0.0)
      per_frame_gpu = {} of UInt32 => Float64
      session.passes.each do |pass|
        next unless inside.call(pass.frame)
        per_frame_draws[pass.frame] += pass.draws
        per_frame_triangles[pass.frame] += pass.triangles
        per_frame_gpu[pass.frame] = (per_frame_gpu[pass.frame]? || 0.0) + pass.gpu_ns / 1e6 if pass.gpu_ns >= 0
      end
      @draws = Stats.of(per_frame_draws.values)
      @triangles = Stats.of(per_frame_triangles.values)
      @gpu_milliseconds = per_frame_gpu.empty? ? nil : Stats.of(per_frame_gpu.values)

      pauses = session.gc_pauses.select { |pause| inside.call(pause.frame) }
      @gc_collections = pauses.size
      @gc_pause_milliseconds = Stats.of(pauses.map(&.duration_ns./(1e6)))
      @gc_stop_the_world_milliseconds = Stats.of(pauses.map(&.stop_the_world_ns./(1e6)))
      @heap_megabytes = Stats.of(frames.map(&.heap_bytes./(1024.0 * 1024.0)))
      @allocated_kilobytes_per_frame = Stats.of(frames.map(&.allocated_bytes./(1024.0)))
      @jobs_completed_per_frame = Stats.of(frames.map(&.jobs_completed.to_f64))
      @jobs_busy_milliseconds = Stats.of(frames.map(&.jobs_busy_ns./(1e6)))

      markers = session.markers.select { |marker| inside.call(marker.frame) }
      @markers = markers.first(MAX_MARKERS).map { |marker| Marker.new(marker.frame, session.name(marker.name), marker.at_ns / 1e9) }
      @hitch_threshold_ms = hitch_ms || ::Math.max(@frame_milliseconds.p50 * 2, 1000.0 / 30)
      @hitches = find_hitches(session, frames, markers, @hitch_threshold_ms)
      @counters = session.counters.select { |counter| inside.call(counter.frame) }.group_by(&.name).map do |name, samples|
        values = samples.map(&.value)
        CounterSummary.new(session.name(name), values.size, values.min, values.max, values.sum / values.size, values.last)
      end
    end

    # The average frames per second over the selection.
    def fps : Float64
      @seconds > 0 ? @frames / @seconds : 0.0
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "meta", @meta
        json.field "first_frame", @first_frame
        json.field "last_frame", @last_frame
        json.field "frames", @frames
        json.field "seconds", @seconds.round(4)
        json.field "fps", fps.round(2)
        json.field "frame_ms", @frame_milliseconds
        json.field "work_ms", @work_milliseconds
        json.field "histogram" do
          json.array do
            @histogram.each_with_index do |count, index|
              json.object do
                json.field "max_ms", HISTOGRAM_BOUNDS[index]?
                json.field "frames", count
              end
            end
          end
        end
        json.field "hitch_threshold_ms", @hitch_threshold_ms.round(3)
        json.field "hitches", @hitches
        json.field "systems", @systems
        json.field "phases", @phases
        json.field "passes", @passes
        json.field "render" do
          json.object do
            json.field "draws", @draws
            json.field "triangles", @triangles
            json.field "gpu_ms", @gpu_milliseconds
          end
        end
        json.field "gc" do
          json.object do
            json.field "collections", @gc_collections
            json.field "pause_ms", @gc_pause_milliseconds
            json.field "stop_the_world_ms", @gc_stop_the_world_milliseconds
            json.field "heap_mb", @heap_megabytes
            json.field "allocated_kb_per_frame", @allocated_kilobytes_per_frame
          end
        end
        json.field "jobs" do
          json.object do
            json.field "completed_per_frame", @jobs_completed_per_frame
            json.field "busy_ms", @jobs_busy_milliseconds
          end
        end
        json.field "markers", @markers
        json.field "counters", @counters
      end
    end

    private def summarize_systems(session : Session, inside : UInt32 -> Bool) : Array(SystemSummary)
      groups = {} of {UInt16, UInt8} => Array(SystemSample)
      session.systems.each do |sample|
        (groups[{sample.name, sample.phase}] ||= [] of SystemSample) << sample if inside.call(sample.frame)
      end
      summaries = groups.map do |(name, phase), samples|
        runs = samples.sum(&.runs.to_i32)
        allocs = samples.any?(&.allocated_bytes.>(0)) ? Stats.of(samples.map(&.allocated_bytes./(1024.0))) : Stats::EMPTY
        SystemSummary.new(session.name(name), Profile.phase_name(phase), samples.size, runs / samples.size,
          Stats.of(samples.map(&.duration_ns./(1e6))), allocs)
      end
      summaries.sort_by! { |summary| -summary.milliseconds.p95 }
    end

    private def summarize_phases(session : Session, inside : UInt32 -> Bool) : Hash(String, Stats)
      totals = {} of UInt8 => Hash(UInt32, Float64)
      session.systems.each do |sample|
        next unless inside.call(sample.frame)
        per_frame = totals[sample.phase] ||= Hash(UInt32, Float64).new(0.0)
        per_frame[sample.frame] += sample.duration_ns / 1e6
      end
      totals.keys.sort!.to_h { |phase| {Profile.phase_name(phase), Stats.of(totals[phase].values)} }
    end

    private def summarize_passes(session : Session, inside : UInt32 -> Bool) : Array(PassSummary)
      groups = {} of UInt16 => Array(PassSample)
      session.passes.each { |pass| (groups[pass.name] ||= [] of PassSample) << pass if inside.call(pass.frame) }
      groups.map do |name, samples|
        timed = samples.select(&.gpu_ns.>=(0))
        gpu = timed.empty? ? nil : Stats.of(timed.map(&.gpu_ns./(1e6)))
        allocs = samples.any?(&.allocated_bytes.>(0)) ? Stats.of(samples.map(&.allocated_bytes./(1024.0))) : Stats::EMPTY
        PassSummary.new(session.name(name), samples.size, Stats.of(samples.map(&.cpu_ns./(1e6))), gpu,
          samples.sum(&.draws) / samples.size, samples.sum(&.instances) / samples.size, samples.sum(&.triangles) / samples.size,
          allocs)
      end
    end

    private def find_hitches(session : Session, frames : Array(FrameSample), markers : Array(MarkerSample), threshold : Float64) : Array(Hitch)
      slow = frames.select { |frame| frame.interval_ns / 1e6 > threshold }
      slow.sort_by!(&.interval_ns.-).truncate(0, MAX_HITCHES)
      slow.map do |frame|
        names = markers.select(&.frame.==(frame.index)).map { |marker| session.name(marker.name) }
        Hitch.new(frame.index, (frame.interval_ns / 1e6).round(3), (frame.gc_pause_ns / 1e6).round(3), names)
      end
    end
  end
end
