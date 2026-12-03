require "garnet-ecs"
require "./garnet-runtime/diagnostics"
require "./garnet-runtime/crash_report"
require "./garnet-runtime/profile"

module Garnet
  # Describes a host lifecycle transition or service notification.
  enum HostEvent
    Resume
    Suspend
    SurfaceAvailable
    SurfaceLost
    MemoryPressure
    AudioInterrupted
    AudioRestored
    Close
  end

  # A host forwards its lifecycle events here and drives frames with its clock.
  # The World remains the sole simulation schedule.
  class Runtime
    @foreground = false
    @surface = false
    @closed = false
    @previous : Time::Instant?

    # Creates a host clock for *world*.
    #
    # Limits each active frame to *max_frame* (100 milliseconds by default).
    # Raises `ArgumentError` if the limit is zero or negative.
    def initialize(@world : World, *, @diagnostics : Diagnostics? = nil, @max_frame = 100.milliseconds,
                   @on_event : Proc(HostEvent, Nil)? = nil)
      raise ArgumentError.new("Runtime frame limit must be positive") unless @max_frame > Time::Span.zero
    end

    # Returns whether the host is resumed, has a surface, and can advance frames.
    def active? : Bool
      @foreground && @surface && !@closed
    end

    # Reports whether the host last reported `Resume` rather than `Suspend`.
    def foreground? : Bool
      @foreground
    end

    # Reports whether the host last reported `SurfaceAvailable`.
    def surface? : Bool
      @surface
    end

    # Reports whether `Close` has been handled.
    def closed? : Bool
      @closed
    end

    # Applies *event* and forwards it to the optional event callback.
    #
    # A change in active state resets the frame clock. Closing is final.
    def handle(event : HostEvent) : Nil
      return if @closed
      was_active = active?
      case event
      when .resume?            then @foreground = true
      when .suspend?           then @foreground = false
      when .surface_available? then @surface = true
      when .surface_lost?      then @surface = false
      when .close?             then @closed = true
      else # Forward other notifications to the services that own them.
      end
      @previous = nil if was_active != active?
      @on_event.try &.call(event)
    end

    # Advances the world schedule and returns `true` when active.
    #
    # The first active frame uses a zero delta. Subsequent frames use elapsed
    # time since the previous call, capped by the configured frame limit.
    # Raises `ArgumentError` if *now* moves backward while active.
    def frame(now : Time::Instant = Time.instant) : Bool
      return false unless active?
      previous = @previous
      delta = previous ? now - previous : Time::Span.zero
      raise ArgumentError.new("Runtime clock must be monotonic") if delta < Time::Span.zero
      @previous = now
      advance(delta.clamp(Time::Span.zero, @max_frame))
      true
    end

    # Advances the world by exactly *delta* and returns `true` when active.
    #
    # Use for deterministic capture and replays; *delta* is not clamped.
    # Raises `ArgumentError` if *delta* is negative.
    def step(delta : Time::Span) : Bool
      raise ArgumentError.new("Runtime step must be nonnegative") if delta < Time::Span.zero
      return false unless active?
      @previous = Time.instant
      advance(delta)
      true
    end

    private def advance(delta : Time::Span) : Nil
      seconds = delta.total_seconds.to_f32
      if diagnostics = @diagnostics
        diagnostics.measure(:frame) { @world.schedule.advance(seconds) }
      else
        @world.schedule.advance(seconds)
      end
    end
  end
end

require "./garnet-runtime/host"
