require "spec"
require "garnet-runtime"

private class FakeHost
  include Garnet::Host
  property focused = true
  property drawable = true
  property close_after : Int32? = nil
  getter polls = 0
  getter waits = 0
  getter prepared = 0

  def poll : Nil
    @polls += 1
  end

  def close_requested? : Bool
    (limit = @close_after) ? @polls > limit : false
  end

  def focused? : Bool
    @focused
  end

  def drawable? : Bool
    @drawable
  end

  def wait(timeout : Time::Span) : Nil
    @waits += 1
    @focused = true
  end

  def before_frame(world : Garnet::World) : Nil
    @prepared += 1
  end
end

describe Garnet::HostDriver do
  it "runs the frame boundary after every frame, collecting for the GC policy and tracing its pauses" do
    world = Garnet::World.new
    policy = world.add_plugin(Garnet::GCPolicy.new(valve_interval: nil))
    world.add_resource(Garnet::FramePolicy.new(fixed_delta: 10.milliseconds, frame_limit: 3))
    world.schedule.add(:update) { |w, _| w.request_collect }
    diagnostics = Garnet::Diagnostics.new
    world.driver = Garnet::HostDriver.new(FakeHost.new, diagnostics)
    world.run
    policy.collections.should eq(3)
    diagnostics.counters[:gc_collections].should be >= 3
    diagnostics.samples.count(&.name.==(:gc_collection)).should be >= 3
    Garnet::GCRuntime.automatic?.should be_true
  end

  it "advances active frames with a fixed delta until the frame limit" do
    world = Garnet::World.new(fixed_seconds: 0.01_f32)
    ticks = 0
    world.schedule.add(:fixed_update) { |_, _| ticks += 1 }
    world.add_resource(Garnet::FramePolicy.new(fixed_delta: 10.milliseconds, frame_limit: 5))
    host = FakeHost.new
    world.driver = Garnet::HostDriver.new(host)
    world.run
    ticks.should eq(5)
    host.prepared.should eq(5)
    world.closed?.should be_true
  end

  it "caps frames per second with max_fps but not with a fixed delta" do
    Garnet::FramePolicy.new(max_fps: 50).frame_budget.should eq(20.milliseconds)
    Garnet::FramePolicy.new(max_fps: 50, fixed_delta: 10.milliseconds).frame_budget.should be_nil
    Garnet::FramePolicy.new.frame_budget.should be_nil
    expect_raises(ArgumentError) { Garnet::FramePolicy.new(max_fps: -1) }

    world = Garnet::World.new
    world.add_resource(Garnet::FramePolicy.new(max_fps: 100, frame_limit: 5))
    world.driver = Garnet::HostDriver.new(FakeHost.new)
    started = Time.instant
    world.run
    (Time.instant - started).should be >= 45.milliseconds
  end

  it "suspends while unfocused and tells subscribers immediately" do
    world = Garnet::World.new
    events = [] of Garnet::HostEvent
    lifecycle = world.add_resource(Garnet::Lifecycle.new)
    lifecycle.subscribe { |event| events << event }
    host = FakeHost.new
    host.focused = false
    host.close_after = 3
    world.driver = Garnet::HostDriver.new(host)
    world.run
    host.waits.should eq(1)
    events.should eq([Garnet::HostEvent::SurfaceAvailable, Garnet::HostEvent::Resume, Garnet::HostEvent::Close])
    lifecycle.closed?.should be_true
  end

  it "stops on World#exit and reports Close" do
    world = Garnet::World.new
    world.schedule.add(:update) { |w, _| w.exit }
    driver = Garnet::HostDriver.new(FakeHost.new)
    world.driver = driver
    world.run
    driver.frames.should eq(1)
    world.resource(Garnet::Lifecycle).closed?.should be_true
  end

  it "renders continuously during modal live-resize callbacks inside poll" do
    host = LiveResizeHost.new
    world = Garnet::World.new
    seen_widths = [] of Int32
    world.schedule.add(:update) { |_, _| seen_widths << host.width }
    driver = Garnet::HostDriver.new(host)
    world.driver = driver
    world.run

    seen_widths.should eq([800, 920, 1040, 1040])
    driver.frames.should eq(4)
    host.cleared?.should be_true
  end

  it "stops at the frame limit reached inside a live-resize callback" do
    host = LiveResizeHost.new
    world = Garnet::World.new
    world.add_resource(Garnet::FramePolicy.new(fixed_delta: 10.milliseconds, frame_limit: 2))
    widths = [] of Int32
    world.schedule.add(:update) { |_, _| widths << host.width }
    driver = Garnet::HostDriver.new(host)
    world.driver = driver
    world.run

    widths.should eq([800, 920])
    driver.frames.should eq(2)
    host.cleared?.should be_true
  end
end

private class LiveResizeHost
  include Garnet::Host

  getter width = 800
  getter? cleared = false
  @polls = 0
  @on_resize : Proc(Nil)? = nil

  def on_live_resize(&block : -> Nil) : Nil
    @on_resize = block
  end

  def clear_live_resize : Nil
    @on_resize = nil
    @cleared = true
  end

  def poll : Nil
    @polls += 1
    if @polls == 2
      # Simulate OS modal drag-resize blocking inside poll while firing two resize ticks
      @width = 920
      @on_resize.try &.call
      @width = 1040
      @on_resize.try &.call
    end
  end

  def close_requested? : Bool
    @polls >= 3
  end

  def focused? : Bool
    true
  end

  def drawable? : Bool
    true
  end
end

describe Garnet::Runtime do
  it "steps an exact delta while active" do
    world = Garnet::World.new(fixed_seconds: 0.5_f32)
    ticks = 0
    world.schedule.add(:fixed_update) { |_, _| ticks += 1 }
    runtime = Garnet::Runtime.new(world)
    runtime.step(1.second).should be_false
    runtime.handle(:resume)
    runtime.handle(:surface_available)
    runtime.step(1.second).should be_true
    ticks.should eq(2)
  end
end
