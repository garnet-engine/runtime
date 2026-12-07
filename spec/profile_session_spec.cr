require "spec"
require "garnet-runtime"

private alias P = Garnet::Profile

private def frame(index, interval_ms, *, heap = 1_000_000_i64, allocated = 2048_i64, collections = 0_u32, pause_ms = 0.0)
  ns = (interval_ms * 1e6).to_i64
  P::FrameSample.new(index.to_u32, index.to_i64 * 16_000_000, ns, ns // 2, heap, 10_i64, allocated, collections,
    (pause_ms * 1e6).to_i64, 3, 500_000_i64)
end

private def sample_session : P::Session
  frames = (0...10).map { |index| frame(index, index == 7 ? 50.0 : 16.0, collections: index == 7 ? 1_u32 : 0_u32, pause_ms: index == 7 ? 4.0 : 0.0) }
  systems = (0...10).flat_map do |index|
    frame_start = index.to_i64 * 16_000_000
    physics = index == 7 ? 30_000_000_i64 : 1_000_000_i64
    # Fixed updates first, then "game.ai" on the World thread.
    [P::SystemSample.new(index.to_u32, 0_u16, Garnet::Schedule::Phase::Update.value.to_u8, 1_u16, 2_000_000_i64,
      frame_start + 100_000 + physics, 0_u8),
     P::SystemSample.new(index.to_u32, 1_u16, Garnet::Schedule::Phase::FixedUpdate.value.to_u8, 2_u16, physics,
       frame_start + 100_000, 0_u8)]
  end
  # A `Profile.measure` span on Jobs worker 1, beside "game.ai".
  systems << P::SystemSample.new(3_u32, 4_u16, P::USER_PHASE, 1_u16, 500_000_i64, 3_i64 * 16_000_000 + 1_200_000, 2_u8)
  passes = (0...10).flat_map do |index|
    [P::PassSample.new(index.to_u32, 2_u16, 1_000_000_i64, 3_000_000_i64, 10, 20, 300_i64),
     P::PassSample.new(index.to_u32, 3_u16, 500_000_i64, P::NO_GPU, 2, 2, 4_i64)]
  end
  P::Session.new({"program" => JSON::Any.new("game")}, ["game.ai", "game.physics", "scene", "2d", "pathfind", "boss_spawn", "enemies"],
    frames, systems, passes,
    [P::MarkerSample.new(7_u32, 5_u16, 112_000_000_i64)],
    [P::CounterSample.new(2_u32, 6_u16, 4.0), P::CounterSample.new(8_u32, 6_u16, 12.0)],
    [P::GCPauseSample.new(7_u32, 113_000_000_i64, 4_000_000_i64, 1_500_000_i64)])
end

describe Garnet::Profile::Session do
  it "round-trips every sample through the .gprof format" do
    session = sample_session
    io = IO::Memory.new
    session.write(io)
    io.rewind
    read = P::Session.read(io)
    read.meta.should eq(session.meta)
    read.names.should eq(session.names)
    read.frames.should eq(session.frames)
    read.systems.should eq(session.systems)
    read.passes.should eq(session.passes)
    read.markers.should eq(session.markers)
    read.counters.should eq(session.counters)
    read.gc_pauses.should eq(session.gc_pauses)
  end

  it "writes files atomically and reads them back" do
    path = File.tempname("session", ".gprof")
    sample_session.write(path)
    P::Session.read(path).frames.size.should eq(10)
    Dir.glob("#{path}.tmp.*").should be_empty
  ensure
    path.try { |file| File.delete?(file) }
  end

  it "rejects files that are not sessions it can read" do
    expect_raises(P::FormatError, /too short/) { P::Session.read(IO::Memory.new("GP")) }
    expect_raises(P::FormatError, /bad magic/) { P::Session.read(IO::Memory.new("NOPE\u0001\u0000")) }
    newer = IO::Memory.new
    newer << "GPRF"
    newer.write_bytes(99_u16, IO::ByteFormat::LittleEndian)
    expect_raises(P::FormatError, /version 99/) { P::Session.read(IO::Memory.new(newer.to_slice)) }
    full = IO::Memory.new
    sample_session.write(full)
    expect_raises(P::FormatError, /truncated/) { P::Session.read(IO::Memory.new(full.to_slice[0, full.size - 9])) }
    bad = P::Session.new(names: ["only"], systems: [P::SystemSample.new(0_u32, 3_u16, 0_u8, 1_u16, 1_i64)])
    io = IO::Memory.new
    bad.write(io)
    expect_raises(P::FormatError, /doesn't define/) { P::Session.read(IO::Memory.new(io.to_slice)) }
  end

  it "round-trips v5 gpu_start_ns and exposes gpu_start_ms on TimelinePass" do
    frame_start = 10_000_000_i64
    frames = [P::FrameSample.new(0_u32, frame_start, 16_000_000_i64, 8_000_000_i64, 1_i64, 1_i64, 0_i64, 0_u32, 0_i64, 0, 0_i64)]
    passes = [
      P::PassSample.new(0_u32, 0_u16, 1_000_000_i64, 3_500_000_i64, 12, 24, 500_i64, 0_i64, frame_start + 6_200_000_i64),
      P::PassSample.new(0_u32, 1_u16, 500_000_i64, 2_000_000_i64, 4, 4, 80_i64, 0_i64, P::NO_START),
    ]
    session = P::Session.new(names: ["shadow", "scene"], frames: frames, passes: passes)
    io = IO::Memory.new
    session.write(io)
    io.rewind
    read = P::Session.read(io)
    read.passes.map(&.gpu_start_ns).should eq([frame_start + 6_200_000_i64, P::NO_START])
    tl = read.timeline(0).should_not be_nil
    tl.passes[0].gpu_start_ms.should eq(6.2)
    tl.passes[1].gpu_start_ms.should be_nil
    # Timeline span extends to cover GPU completion (6.2 + 3.5 = 9.7 ms > 8.0 ms work_ms).
    tl.span_ms.should be_close(9.7, 1e-6)
  end

  it "reads version 1 sessions, which have no start times or lanes" do
    io = IO::Memory.new
    le = IO::ByteFormat::LittleEndian
    io << "GPRF"
    io.write_bytes(1_u16, le)
    meta = %({"program":"old"})
    io.write_bytes(meta.bytesize.to_u32, le)
    io << meta
    io.write_bytes(2_u32, le)
    {"a", "b"}.each { |name| io.write_bytes(name.bytesize.to_u16, le); io << name }
    io.write_bytes(1_u32, le)
    [0_u32, 0_i64, 16_000_000_i64, 8_000_000_i64, 1_i64, 1_i64, 0_i64, 0_u32, 0_i64, 0_i32, 0_i64].each { |value| io.write_bytes(value, le) }
    io.write_bytes(2_u32, le)
    {0_u16, 1_u16}.each do |name|
      [0_u32, name, Garnet::Schedule::Phase::Update.value.to_u8, 1_u16, 3_000_000_i64].each { |value| io.write_bytes(value, le) }
    end
    4.times { io.write_bytes(0_u32, le) }
    session = P::Session.read(IO::Memory.new(io.to_slice))
    session.systems.map(&.start_ns).should eq([P::NO_START, P::NO_START])
    session.systems.map(&.lane).should eq([0_u8, 0_u8])
    timeline = session.timeline(0).should_not be_nil
    timeline.estimated?.should be_true
    timeline.lanes.map(&.lane).should eq([0])
    timeline.lanes.first.spans.map { |span| {span.name, span.start_ms, span.milliseconds} }.should eq([{"a", 0.0, 3.0}, {"b", 3.0, 3.0}])
    # Rewriting upgrades it to the current version.
    rewritten = IO::Memory.new
    session.write(rewritten)
    rewritten.to_slice[4, 2].should eq(Bytes[P::VERSION.to_u8, 0])
  end

  it "lays out a frame's systems, spans and collections in lanes" do
    session = sample_session
    session.timeline(99).should be_nil
    timeline = session.timeline(7).should_not be_nil
    timeline.estimated?.should be_false
    timeline.frame.should eq(7)
    timeline.work_ms.should eq(25.0)
    timeline.lanes.map { |lane| {lane.lane, lane.name} }.should eq([{0, "World thread"}, {P::Timeline::GC_LANE, "GC"}])
    world = timeline.lanes.first.spans
    world.map(&.name).should eq(["game.physics", "game.ai"])
    world.map(&.start_ms).should eq([0.1, 30.1])
    world.first.runs.should eq(2)
    world.first.phase.should eq("fixed_update")
    timeline.lanes.last.spans.first.start_ms.should eq(1.0)
    timeline.markers.map { |marker| {marker.name, marker.start_ms} }.should eq([{"boss_spawn", 0.0}])
    timeline.passes.map(&.name).should eq(["scene", "2d"])
    timeline.passes.last.gpu_ms.should be_nil
    timeline.span_ms.should eq(32.1)

    worker = session.timeline(3).should_not be_nil
    worker.lanes.map { |lane| {lane.lane, lane.name} }.should eq([{0, "World thread"}, {2, "Worker 1"}])
    worker.lanes.last.spans.first.phase.should eq("user")
    worker.lanes.last.spans.first.start_ms.should eq(1.2)
    JSON.parse(worker.to_json)["lanes"][1]["spans"][0]["name"].as_s.should eq("pathfind")
  end

  it "summarizes frame times, systems, passes, memory, markers and counters" do
    summary = sample_session.summary
    summary.frames.should eq(10)
    summary.first_frame.should eq(0)
    summary.last_frame.should eq(9)
    summary.frame_milliseconds.p50.should eq(16.0)
    summary.frame_milliseconds.max.should eq(50.0)
    summary.seconds.should be_close(0.194, 1e-9)
    summary.fps.should be_close(10 / 0.194, 1e-6)
    summary.histogram.should eq([0, 0, 0, 9, 0, 0, 1, 0])

    summary.hitches.map(&.frame).should eq([7_u32])
    summary.hitches.first.gc_pause_milliseconds.should eq(4.0)
    summary.hitches.first.markers.should eq(["boss_spawn"])

    # Sorted by p95, slowest first.
    summary.systems.map { |system| {system.name, system.phase} }.should eq([
      {"game.physics", "fixed_update"}, {"game.ai", "update"}, {"pathfind", "user"},
    ])
    summary.systems.first.runs_per_frame.should eq(2.0)
    summary.systems.first.milliseconds.max.should eq(30.0)
    summary.phases.keys.should eq(["fixed_update", "update", "user"])

    scene = summary.passes.find!(&.name.==("scene"))
    scene.gpu_milliseconds.try(&.p50).should eq(3.0)
    scene.draws.should eq(10.0)
    summary.passes.find!(&.name.==("2d")).gpu_milliseconds.should be_nil
    summary.draws.mean.should eq(12.0)
    summary.gpu_milliseconds.try(&.mean).should eq(3.0)

    summary.gc_collections.should eq(1)
    summary.gc_stop_the_world_milliseconds.max.should eq(1.5)
    summary.allocated_kilobytes_per_frame.mean.should eq(2.0)
    summary.jobs_completed_per_frame.mean.should eq(3.0)
    summary.markers.map(&.name).should eq(["boss_spawn"])
    summary.markers.first.seconds.should eq(0.112)
    counter = summary.counters.first
    {counter.name, counter.min, counter.max, counter.last}.should eq({"enemies", 4.0, 12.0, 12.0})
  end

  it "summarizes a frame range and serializes to JSON" do
    summary = sample_session.summary(8, 9)
    summary.frames.should eq(2)
    summary.hitches.should be_empty
    summary.gc_collections.should eq(0)
    summary.counters.first.samples.should eq(1)
    json = JSON.parse(summary.to_json)
    json["frames"].as_i.should eq(2)
    json["frame_ms"]["p50"].as_f.should eq(16.0)
    json["histogram"].as_a.size.should eq(8)
    json["histogram"].as_a.last["max_ms"].raw.should be_nil
    json["gc"]["collections"].as_i.should eq(0)
    json["meta"]["program"].as_s.should eq("game")
  end

  it "summarizes an empty session" do
    summary = P::Session.new.summary
    summary.frames.should eq(0)
    summary.fps.should eq(0.0)
    summary.frame_milliseconds.should eq(P::Stats::EMPTY)
    JSON.parse(summary.to_json)["first_frame"].raw.should be_nil
  end

  it "exports a Chrome/Perfetto trace" do
    io = IO::Memory.new
    sample_session.write_trace(io)
    events = JSON.parse(io.to_s)["traceEvents"].as_a
    events.count(&.["name"].as_s.starts_with?("frame ")).should eq(10)
    events.find! { |event| event["name"] == "gc" }["dur"].as_f.should eq(4000.0)
    events.find! { |event| event["name"] == "boss_spawn" }["ph"].should eq("i")
    events.count { |event| event["name"] == "enemies" }.should eq(2)
    # Systems sit on the lane of the thread that ran them, at their start.
    tid = P::Session::TRACE_LANE_TID
    ai = events.select { |event| event["name"] == "game.ai" }
    ai.size.should eq(10)
    ai.first["tid"].as_i.should eq(tid)
    ai.first["ts"].as_f.should eq(1100.0)
    ai.first["cat"].as_s.should eq("update")
    events.find! { |event| event["name"] == "pathfind" }["tid"].as_i.should eq(tid + 2)
    names = events.select { |event| event["name"] == "thread_name" }.to_h { |event| {event["tid"].as_i, event["args"]["name"].as_s} }
    names.should eq({0 => "frames", 1 => "gc", tid => "World thread", tid + 2 => "Worker 1"})
  end
end

describe Garnet::Profile do
  it "names phases, including the user phase" do
    P.phase_name(Garnet::Schedule::Phase::PostUpdate.value.to_u8).should eq("post_update")
    P.phase_name(P::USER_PHASE).should eq("user")
    P.phase_name(200_u8).should eq("phase_200")
  end

  it "runs annotations without a recorder" do
    world = Garnet::World.new
    P.mark(world, "start")
    P.count(world, "enemies", 3)
    P.measure(world, "work") { 42 }.should eq(42)
  end
end
