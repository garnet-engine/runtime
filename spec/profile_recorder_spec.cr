require "spec"
require "garnet-runtime"

# Runs only in builds with the recorder: `crystal spec -Dgarnet_profile`.
{% if flag?(:garnet_profile) %}
  private class ProfiledHost
    include Garnet::Host

    def poll : Nil
    end

    def close_requested? : Bool
      false
    end

    def focused? : Bool
      true
    end

    def drawable? : Bool
      true
    end
  end

  private def with_profile_env(path : String, frames : Int32? = nil, &)
    previous = {ENV["GARNET_PROFILE"]?, ENV["GARNET_PROFILE_FRAMES"]?}
    ENV["GARNET_PROFILE"] = path
    frames ? (ENV["GARNET_PROFILE_FRAMES"] = frames.to_s) : ENV.delete("GARNET_PROFILE_FRAMES")
    begin
      yield
    ensure
      previous[0] ? (ENV["GARNET_PROFILE"] = previous[0]) : ENV.delete("GARNET_PROFILE")
      previous[1] ? (ENV["GARNET_PROFILE_FRAMES"] = previous[1]) : ENV.delete("GARNET_PROFILE_FRAMES")
    end
  end

  private def profiled_world(frames : Int32) : Garnet::World
    world = Garnet::World.new
    world.add_resource(Garnet::FramePolicy.new(fixed_delta: 10.milliseconds, frame_limit: frames))
    world.schedule.add(:update, name: "game.tick") do |w, _|
      Garnet::Profile.measure(w, "game.plan") { sleep 100.microseconds }
      Garnet::Profile.count(w, "enemies", w.schedule.frame_count)
      Garnet::Profile.mark(w, "boss_spawn") if w.schedule.frame_count == 2
    end
    world.driver = Garnet::HostDriver.new(ProfiledHost.new)
    world
  end

  describe Garnet::Profile::Recorder do
    it "records every frame of a HostDriver run and writes the session on exit" do
      path = File.tempname("recorded", ".gprof")
      with_profile_env(path) do
        world = profiled_world(5)
        world.schedule.add(:update, name: "game.alloc") { |w, _| w.request_collect if w.schedule.frame_count == 3 }
        world.add_plugin(Garnet::GCPolicy.new(valve_interval: nil))
        world.run
        world.resource?(Garnet::Profile::Recorder).should be_nil
      end
      session = Garnet::Profile::Session.read(path)
      session.meta["frames_recorded"].as_i.should eq(5)
      session.frames.map(&.index).should eq([0_u32, 1_u32, 2_u32, 3_u32, 4_u32])
      session.frames.all? { |frame| frame.work_ns > 0 && frame.interval_ns >= frame.work_ns && frame.heap_bytes > 0 }.should be_true
      session.frames.sum(&.gc_collections).should be >= 1
      session.gc_pauses.should_not be_empty

      ticks = session.systems.select { |sample| session.name(sample.name) == "game.tick" }
      ticks.map(&.frame).should eq([0_u32, 1_u32, 2_u32, 3_u32, 4_u32])
      ticks.first.phase.should eq(Garnet::Schedule::Phase::Update.value)
      plans = session.systems.select { |sample| session.name(sample.name) == "game.plan" }
      plans.size.should eq(5)
      plans.all? { |sample| sample.phase == Garnet::Profile::USER_PHASE && sample.duration_ns >= 100_000 }.should be_true
      ticks.zip(plans).all? { |tick, plan| tick.duration_ns >= plan.duration_ns }.should be_true
      # Spans sit inside their frame, on the World thread: the plan inside its tick.
      session.frames.zip(ticks, plans).each do |frame, tick, plan|
        tick.lane.should eq(0)
        plan.lane.should eq(0)
        tick.start_ns.should be >= frame.start_ns
        (tick.start_ns + tick.duration_ns).should be <= frame.start_ns + frame.work_ns
        plan.start_ns.should be >= tick.start_ns
        (plan.start_ns + plan.duration_ns).should be <= tick.start_ns + tick.duration_ns
      end
      timeline = session.timeline(1).should_not be_nil
      timeline.estimated?.should be_false
      timeline.lanes.first.spans.map(&.name).should contain("game.plan")

      session.markers.map { |marker| {marker.frame, session.name(marker.name)} }.should eq([{2_u32, "boss_spawn"}])
      session.counters.map(&.value).should eq([0.0, 1.0, 2.0, 3.0, 4.0])

      summary = session.summary
      summary.systems.map(&.name).should contain("game.tick")
      summary.frame_milliseconds.count.should eq(5)
    ensure
      path.try { |file| File.delete?(file) }
    end

    it "keeps the most recent window of frames with all their samples" do
      path = File.tempname("window", ".gprof")
      with_profile_env(path, frames: 3) { profiled_world(10).run }
      session = Garnet::Profile::Session.read(path)
      session.meta["frames_recorded"].as_i.should eq(10)
      session.frames.map(&.index).should eq([7_u32, 8_u32, 9_u32])
      session.systems.map(&.frame).uniq.should eq([7_u32, 8_u32, 9_u32])
      session.counters.map(&.value).should eq([7.0, 8.0, 9.0])
      session.markers.should be_empty
    ensure
      path.try { |file| File.delete?(file) }
    end

    it "records render passes from collectors" do
      world = Garnet::World.new
      recorder = Garnet::Profile::Recorder.new(window: 4)
      recorder.attach(world)
      recorder.add_collector do |active|
        active.pass("scene", 2.milliseconds, 1.milliseconds, 12, 40, 900)
        active.pass("2d", 1.milliseconds, nil, 3, 3, 6)
      end
      started = Time.instant
      world.frame(0.016_f32)
      recorder.end_frame(world, started)
      passes = recorder.session.passes
      passes.map { |pass| {recorder.session.name(pass.name), pass.gpu_ns, pass.draws} }.should eq([
        {"scene", 1_000_000_i64, 12}, {"2d", Garnet::Profile::NO_GPU, 3},
      ])
      recorder.write.should be_nil
      recorder.close(world)
      recorder.closed?.should be_true
      world.resource?(Garnet::Profile::Recorder).should be_nil
    end

    it "is configured from the environment and can be turned off" do
      world = Garnet::World.new
      Garnet::Profile::Recorder.install(world, {"GARNET_PROFILE" => "off"}).should be_nil
      recorder = Garnet::Profile::Recorder.install(world, {"GARNET_PROFILE" => "x.gprof", "GARNET_PROFILE_FRAMES" => "120"}).not_nil!
      {recorder.path, recorder.window}.should eq({"x.gprof", 120})
      world.schedule.profiling?.should be_true
      Garnet::Profile::Recorder.install(world, {} of String => String).should be(recorder)
      Garnet::Profile::Recorder.install(Garnet::World.new, {} of String => String).not_nil!.path.not_nil!.should match(/\Agarnet-profile-\d{8}-\d{6}\.gprof\z/)
      Garnet::Profile::Recorder.install(Garnet::World.new, {} of String => String, directory: "/data/app").not_nil!.path.not_nil!.should start_with(File.join("/data/app", "garnet-profile-"))
      expect_raises(ArgumentError, /positive/) { Garnet::Profile::Recorder.new(window: 0) }
    end

    it "takes annotations from several threads at once" do
      world = Garnet::World.new
      jobs = Garnet::Jobs.new(4)
      recorder = Garnet::Profile::Recorder.new(window: 2)
      recorder.attach(world)
      jobs.parallel_for(8, chunk_size: 1) do |_range, chunk|
        500.times do |index|
          recorder.mark("chunk.#{chunk % 4}")
          recorder.count("value.#{chunk}", index.to_f64)
          recorder.span("work", 1.microsecond)
        end
      end
      recorder.end_frame(world, Time.instant)
      session = recorder.session
      session.markers.size.should eq(4000)
      session.counters.size.should eq(4000)
      session.systems.count(&.phase.==(Garnet::Profile::USER_PHASE)).should eq(4000)
      session.names.count(&.starts_with?("chunk.")).should eq(4)
      session.names.size.should eq(session.names.uniq.size)
    ensure
      jobs.try &.close
    end

    it "grows rings until they hold a window, then reuses them" do
      ring = Garnet::Profile::Ring(Garnet::Profile::MarkerSample).new(2)
      4.times { |index| ring.push(Garnet::Profile::MarkerSample.new(0_u32, 0_u16, index.to_i64), 0_u32) }
      ring.capacity.should eq(4)
      ring.push(Garnet::Profile::MarkerSample.new(1_u32, 0_u16, 9_i64), 1_u32)
      ring.capacity.should eq(4)
      ring.to_a(0_u32).map(&.at_ns).should eq([1_i64, 2_i64, 3_i64, 9_i64])
      ring.to_a(1_u32).map(&.at_ns).should eq([9_i64])
    end

    it "captures and deduplicates caller stacks on Profile.measure and Profile.mark in gprof v3" do
      path = File.tempname("stacks", ".gprof")
      world = Garnet::World.new
      recorder = Garnet::Profile::Recorder.new(path, window: 4)
      recorder.attach(world)

      started = Time.instant
      2.times do
        Garnet::Profile.measure(world, "shared.helper") { 1 + 1 }
      end
      Garnet::Profile.mark(world, "important_event")
      recorder.end_frame(world, started)
      recorder.close(world)

      session = Garnet::Profile::Session.read(path)
      session.stacks.should_not be_empty
      measure_samples = session.systems.select { |sample| session.name(sample.name) == "shared.helper" }
      measure_samples.size.should eq(2)
      measure_samples[0].stack_id.should be > 0_u32
      # Both calls came from the exact same call site and share one deduplicated stack ID.
      measure_samples[0].stack_id.should eq(measure_samples[1].stack_id)
      session.stack_frames(measure_samples[0].stack_id).should_not be_empty

      marker = session.markers.find! { |item| session.name(item.name) == "important_event" }
      marker.stack_id.should be > 0_u32

      timeline = session.timeline(0).should_not be_nil
      span = timeline.lanes.first.spans.find! { |item| item.name == "shared.helper" }
      span.stack.should_not be_empty
      timeline.markers.first.stack.should_not be_empty
    ensure
      path.try { |file| File.delete?(file) }
    end
  end
{% end %}
