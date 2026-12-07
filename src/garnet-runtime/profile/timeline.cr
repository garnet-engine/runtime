module Garnet::Profile
  # A span on a `Timeline` lane. *start_ms* counts from the start of the
  # frame's work; *runs* is how often a system ran (several fixed updates
  # are one span of their summed time, starting at the first run).
  record TimelineSpan, name : String, phase : String, start_ms : Float64, milliseconds : Float64, runs : Int32 = 1,
    stack : Array(String) = [] of String, allocated_kb : Float64 = 0.0 do
    include JSON::Serializable

    # Where the span ends, from the start of the frame's work.
    def end_ms : Float64
      start_ms + milliseconds
    end
  end

  # One thread's spans in a frame. *lane* is 0 for the World thread, `n` for
  # `Jobs` worker `n - 1`, and `Timeline::GC_LANE` for garbage collections.
  record TimelineLane, lane : Int32, name : String, spans : Array(TimelineSpan) do
    include JSON::Serializable
  end

  # One frame laid out in time: a lane per thread that ran systems or
  # `Profile.measure` spans, and a GC lane when collections ran in it.
  #
  # Sessions recorded before start times existed (format version 1) have no
  # positions; their World-thread spans are laid end to end in dispatch
  # order and `#estimated?` is true.
  class Timeline
    include JSON::Serializable

    # `TimelineLane#lane` of the GC lane.
    GC_LANE = -1

    getter frame : UInt32
    # When the frame's work began, in seconds from the start of the session.
    getter start_seconds : Float64
    # Time from polling input to the frame boundary.
    getter work_ms : Float64
    # Time since the previous frame ended.
    getter interval_ms : Float64
    getter? estimated : Bool
    getter lanes : Array(TimelineLane)
    # `Profile.mark` instants in the frame, as zero-length spans.
    getter markers : Array(TimelineSpan)
    # The frame's render passes in submission order. Passes carry no start
    # time (a pipelined renderer submits them a frame later on its own
    # thread), so they are listed rather than placed.
    getter passes : Array(TimelinePass)

    def initialize(session : Session, sample : FrameSample)
      @frame = sample.index
      origin = sample.start_ns
      @start_seconds = origin / 1e9
      @work_ms = (sample.work_ns / 1e6).round(4)
      @interval_ms = (sample.interval_ns / 1e6).round(4)
      @estimated = false
      by_lane = {} of Int32 => Array(TimelineSpan)
      cursor = 0.0
      session.systems.each do |system|
        next unless system.frame == @frame
        millis = system.duration_ns / 1e6
        if system.start_ns == NO_START
          @estimated = true
          start = cursor
          cursor += millis
          lane = 0
        else
          start = (system.start_ns - origin) / 1e6
          lane = system.lane.to_i32
        end
        (by_lane[lane] ||= [] of TimelineSpan) << TimelineSpan.new(session.name(system.name), Profile.phase_name(system.phase),
          start.round(4), millis.round(4), system.runs.to_i32, session.stack_frames(system.stack_id),
          (system.allocated_bytes / 1024.0).round(2))
      end
      @lanes = by_lane.keys.sort!.map do |lane|
        TimelineLane.new(lane, Profile.lane_name(lane), by_lane[lane].sort_by!(&.start_ms))
      end
      collections = session.gc_pauses.select(&.frame.==(@frame)).map do |pause|
        TimelineSpan.new("gc", "gc", ((pause.start_ns - origin) / 1e6).round(4), (pause.duration_ns / 1e6).round(4))
      end
      @lanes << TimelineLane.new(GC_LANE, "GC", collections) unless collections.empty?
      @markers = session.markers.select(&.frame.==(@frame)).map do |marker|
        TimelineSpan.new(session.name(marker.name), "marker", ((marker.at_ns - origin) / 1e6).round(4), 0.0,
          1, session.stack_frames(marker.stack_id))
      end
      @passes = session.passes.select(&.frame.==(@frame)).map do |pass|
        gpu_start_ms = pass.gpu_start_ns != NO_START ? ((pass.gpu_start_ns - origin) / 1e6).round(4) : nil
        TimelinePass.new(session.name(pass.name), (pass.cpu_ns / 1e6).round(4), pass.gpu_ns >= 0 ? (pass.gpu_ns / 1e6).round(4) : nil,
          pass.draws, pass.triangles, pass.instances, (pass.allocated_bytes / 1024.0).round(2), gpu_start_ms)
      end
    end

    # The latest end of any span or timestamped GPU pass, at least the frame's
    # work time: the width a view needs to show the whole frame.
    def span_ms : Float64
      ends = @lanes.flat_map(&.spans.map(&.end_ms))
      @passes.each do |pass|
        if (gs = pass.gpu_start_ms) && (gd = pass.gpu_ms) && gs >= 0.0
          ends << (gs + gd)
        end
      end
      ([@work_ms] + ends).max
    end
  end

  # A render pass listed on a `Timeline`. *gpu_ms* is `nil` when the
  # backend couldn't time it; *gpu_start_ms* is when GPU execution began
  # relative to the frame's work start (`nil` when unavailable).
  record TimelinePass, name : String, cpu_ms : Float64, gpu_ms : Float64?, draws : Int32, triangles : Int64,
    instances : Int32 = 0, allocated_kb : Float64 = 0.0, gpu_start_ms : Float64? = nil do
    include JSON::Serializable
  end
end
