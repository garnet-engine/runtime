module Garnet
  # Host lifecycle state shared with plugins, as a world resource.
  #
  # Drivers call `#dispatch` as soon as the host reports an event, even
  # between frames, so services such as audio can stop immediately on
  # suspension. The same events are also emitted into the world as
  # `HostEvent` for systems to read on the next frame.
  class Lifecycle
    # Reports whether the application is in the foreground.
    getter? foreground = false
    # Reports whether a drawable surface exists.
    getter? surface = false
    # Reports whether the platform interrupted audio (for example, a call).
    getter? audio_interrupted = false
    # Reports whether the host is closing.
    getter? closed = false
    @subscribers = [] of Tuple(Schedule::Registration, Proc(HostEvent, Nil))

    # Reports whether frames are advancing.
    def active? : Bool
      @foreground && @surface && !@closed
    end

    # Calls *block* synchronously for each host event until the returned
    # registration closes. A plugin subscribing in `build` is unsubscribed
    # when it is removed.
    def subscribe(world : World? = nil, &block : HostEvent ->) : Schedule::Registration
      registration = Schedule::Registration.new("lifecycle") do |closed|
        @subscribers.reject! { |entry| entry[0].same?(closed) }
      end
      @subscribers << {registration, block}
      world.try &.track_registration(registration)
      registration
    end

    # Applies *event* and notifies subscribers in subscription order.
    def dispatch(event : HostEvent) : Nil
      case event
      in .resume?            then @foreground = true
      in .suspend?           then @foreground = false
      in .surface_available? then @surface = true
      in .surface_lost?      then @surface = false
      in .audio_interrupted? then @audio_interrupted = true
      in .audio_restored?    then @audio_interrupted = false
      in .close?             then @closed = true
      in .memory_pressure?
      end
      @subscribers.dup.each { |(registration, block)| block.call(event) unless registration.closed? }
    end
  end

  # Frame pacing for host drivers, as a world resource.
  #
  # Drivers read it every frame, so plugins such as the capture harness can
  # adjust it after the world is built.
  class FramePolicy
    # Longest delta a single frame may advance.
    property max_frame : Time::Span = 100.milliseconds
    # When set, every frame advances exactly this delta, for deterministic
    # captures and replays.
    property fixed_delta : Time::Span? = nil
    # Suspends simulation while the window lacks focus.
    property? pause_when_unfocused : Bool = true
    # Stops the driver after this many frames.
    property frame_limit : Int32? = nil
    # How long an inactive host waits for events before polling again.
    property idle_wait : Time::Span = 50.milliseconds
    # Caps active frames per second by sleeping out the rest of each frame;
    # 0 leaves pacing to the host (for example vsync). Ignored while
    # `#fixed_delta` is set, so captures and replays run as fast as possible.
    property max_fps : Int32 = 0

    def initialize(*, @max_frame = 100.milliseconds, @fixed_delta = nil, @pause_when_unfocused = true,
                   @frame_limit = nil, @idle_wait = 50.milliseconds, @max_fps = 0)
      raise ArgumentError.new("max_fps cannot be negative") if @max_fps < 0
    end

    # The shortest time an active frame may take under `#max_fps`, or `nil`.
    def frame_budget : Time::Span?
      return nil if @max_fps <= 0 || @fixed_delta
      (1.0 / @max_fps).seconds
    end
  end

  # A platform window or screen that a `HostDriver` can drive.
  #
  # Implementations poll native events (feeding input), report the window's
  # state, and prepare and finish each frame. Every call happens on the
  # world owner thread.
  module Host
    # Processes pending native events.
    abstract def poll : Nil

    # Reports whether the user or platform asked to close.
    abstract def close_requested? : Bool

    # Reports whether the window has input focus.
    abstract def focused? : Bool

    # Reports whether the window has a drawable surface (visible and nonzero).
    abstract def drawable? : Bool

    # Blocks for up to *timeout* waiting for native events.
    def wait(timeout : Time::Span) : Nil
      sleep(timeout)
    end

    # Runs before each active frame, for example to update screen metrics.
    def before_frame(world : World) : Nil
    end

    # Runs after each active frame.
    def after_frame(world : World) : Nil
    end

    # Registers a callback invoked synchronously during OS modal live-resize /
    # window-refresh loops (e.g. macOS AppKit / Win32 drag-resizing where
    # `#poll` blocks until mouse release) so the driver can recompute layout and
    # present continuously while the user drags a window edge.
    def on_live_resize(&_block : -> Nil) : Nil
    end

    # Removes any live-resize callback registered with `#on_live_resize`.
    def clear_live_resize : Nil
    end
  end

  # Drives a world from a `Host` using `Runtime`'s lifecycle and clock.
  #
  # Each iteration polls the host, translates focus and visibility into
  # `Resume`/`Suspend` and `SurfaceAvailable`/`SurfaceLost`, and advances one
  # frame while active, with deltas bounded by `FramePolicy#max_frame`. Host
  # events go to `Lifecycle#dispatch` immediately and into the world as
  # `HostEvent`. A close request or `World#exit` ends the loop with `Close`.
  class HostDriver
    include Driver

    # Frames advanced so far.
    getter frames = 0
    # The runtime clock, available once `#run` starts.
    getter runtime : Runtime?
    @gc_seen = 0_u64
    @in_step = false
    {% if flag?(:garnet_profile) %}
      @recorder : Profile::Recorder?
    {% end %}

    def initialize(@host : Host, @diagnostics : Diagnostics? = nil)
    end

    def run(world : World) : Nil
      lifecycle = world.resource(Lifecycle) { Lifecycle.new }
      policy = world.resource(FramePolicy) { FramePolicy.new }
      runtime = Runtime.new(world, diagnostics: @diagnostics, max_frame: policy.max_frame,
        on_event: ->(event : HostEvent) { lifecycle.dispatch(event); world.emit(event); nil })
      @runtime = runtime
      {% if flag?(:garnet_profile) %}
        @recorder = Profile::Recorder.install(world)
        {% if !flag?(:win32) && !flag?(:wasm32) %}
          Signal::TERM.trap { world.exit }
          Signal::INT.trap { world.exit }
        {% end %}
      {% end %}
      begin
        @host.on_live_resize do
          next if @in_step || world.exiting? || @host.close_requested?
          sync(runtime, @host.drawable?, !policy.pause_when_unfocused? || @host.focused?)
          step_frame(world, runtime, policy) if runtime.active?
          nil
        end

        until world.exiting?
          @host.poll
          # A live-resize frame inside poll can already have reached the limit.
          break if world.exiting? || @host.close_requested?
          sync(runtime, @host.drawable?, !policy.pause_when_unfocused? || @host.focused?)
          if runtime.active?
            started = Time.instant
            next unless step_frame(world, runtime, policy)
            if budget = policy.frame_budget
              rest = budget - (Time.instant - started)
              sleep(rest) if rest > Time::Span.zero
            end
          else
            @host.wait(policy.idle_wait)
          end
        end
      ensure
        @host.clear_live_resize
        {% if flag?(:garnet_profile) && !flag?(:win32) && !flag?(:wasm32) %}
          Signal::TERM.reset
          Signal::INT.reset
        {% end %}
        runtime.handle(:close)
        {% if flag?(:garnet_profile) %}
          @recorder.try &.close(world)
        {% end %}
      end
    end

    private def step_frame(world : World, runtime : Runtime, policy : FramePolicy) : Bool
      return false if @in_step
      @in_step = true
      begin
        started = Time.instant
        @host.before_frame(world)
        advanced = if delta = policy.fixed_delta
                     runtime.step(delta)
                   else
                     runtime.frame
                   end
        return false unless advanced
        @host.after_frame(world)
        boundary(world, started)
        @frames += 1
        if (limit = policy.frame_limit) && @frames >= limit
          world.exit
        end
        true
      ensure
        @in_step = false
      end
    end

    # Frame-boundary housekeeping: deferred native releases, the GC policy,
    # GC pause telemetry into the diagnostics trace and, in profiling
    # builds, the frame's profile samples.
    private def boundary(world : World, started : Time::Instant) : Nil
      world.frame_boundary
      if diagnostics = @diagnostics
        @gc_seen = diagnostics.record_gc_pauses(@gc_seen)
      end
      {% if flag?(:garnet_profile) %}
        @recorder.try &.end_frame(world, started)
      {% end %}
    end

    private def sync(runtime : Runtime, surface : Bool, foreground : Bool) : Nil
      runtime.handle(surface ? HostEvent::SurfaceAvailable : HostEvent::SurfaceLost) if runtime.surface? != surface
      runtime.handle(foreground ? HostEvent::Resume : HostEvent::Suspend) if runtime.foreground? != foreground
    end
  end
end
