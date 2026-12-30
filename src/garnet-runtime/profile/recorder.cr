{% if flag?(:garnet_profile) %}
  module Garnet::Profile
    struct FrameSample
      # The frame this sample belongs to, as for the other samples.
      def frame : UInt32
        index
      end
    end

    # :nodoc:
    # A ring of pointer-free samples that drops the oldest sample only once
    # it falls out of the recorder's frame window, and grows otherwise, so
    # every kept frame keeps all its samples. After the first window it
    # stops allocating.
    class Ring(T)
      getter size = 0
      getter capacity : Int32
      @start = 0

      def initialize(@capacity : Int32)
        @buffer = Pointer(T).malloc(@capacity)
      end

      def push(item : T, keep_from : UInt32) : Nil
        if @size == @capacity
          if @buffer[@start].frame >= keep_from
            grow
          else
            @buffer[@start] = item
            @start = (@start + 1) % @capacity
            return
          end
        end
        @buffer[(@start + @size) % @capacity] = item
        @size += 1
      end

      # The samples of frames *keep_from* up to, not including, *before*,
      # oldest first.
      def to_a(keep_from : UInt32, before : UInt32 = UInt32::MAX) : Array(T)
        result = Array(T).new(@size)
        @size.times do |offset|
          item = @buffer[(@start + offset) % @capacity]
          result << item if item.frame >= keep_from && item.frame < before
        end
        result
      end

      private def grow : Nil
        bigger = Pointer(T).malloc(@capacity * 2)
        @size.times { |offset| bigger[offset] = @buffer[(@start + offset) % @capacity] }
        @buffer = bigger
        @start = 0
        @capacity *= 2
      end
    end

    # Records a profiling session in a build compiled with `-Dgarnet_profile`.
    #
    # `HostDriver` installs one as a world resource (`.install`) and calls
    # `#end_frame` at every frame boundary and `#close` when the game exits,
    # which writes the session file. Each frame records the time since the
    # previous frame and the time worked, every ECS system's time
    # (`Schedule#each_frame_timing`), garbage collections, heap size and
    # bytes allocated, `Jobs` worker activity, render passes reported with
    # `#pass` (the engine's renderers do), and the game's `Profile.mark`,
    # `Profile.count` and `Profile.measure` calls.
    #
    # Samples go into rings sized for the last `#window` frames, so a long
    # session keeps its most recent frames and stops allocating once the
    # rings hold a full window.
    class Recorder
      # Environment variable naming the session file. `0`, `off` or `false`
      # turn recording off.
      PATH_ENV = "GARNET_PROFILE"
      # Environment variable overriding `#window`.
      FRAMES_ENV = "GARNET_PROFILE_FRAMES"
      # Frames kept by default: one minute at 60 frames per second.
      DEFAULT_FRAMES = 3600
      # Initial room per frame for system samples; rings grow when needed.
      SYSTEMS_PER_FRAME = 32
      # Maximum stack frames kept per captured call stack.
      MAX_STACK_DEPTH = 24

      # Where `#close` writes the session, if anywhere.
      property path : String?
      # How many of the most recent frames the session keeps.
      getter window : Int32
      # The index of the frame being recorded; frames count from zero.
      getter frame_index = 0_u32
      # Session metadata written to the file. Add entries freely.
      getter meta = {} of String => JSON::Any

      @names = {} of String => UInt16
      @name_list = [] of String
      @raw_stacks = [] of Exception::CallStack
      @raw_stack_ids = {} of Exception::CallStack => UInt32
      @collectors = [] of Proc(Recorder, Nil)
      @origin : Time::Instant
      @origin_ticks : Int64
      @last_end : Time::Instant? = nil
      @gc_seen = 0_u64
      @gc_total_bytes : Int64
      @jobs_seen : Jobs::Stats? = nil
      @closed = false
      # Guards the rings and the name table: systems in a parallel batch
      # (and job threads) may annotate at the same time.
      @guard = Atomic(Int32).new(0)

      # Installs a recorder on *world* configured from *env*: the file comes
      # from `GARNET_PROFILE` (by default `garnet-profile-<time>.gprof` in
      # *directory*, or the current directory) and the window from
      # `GARNET_PROFILE_FRAMES`. Mobile drivers pass their app's writable
      # directory. Returns the existing recorder if *world* has one, or `nil`
      # when `GARNET_PROFILE` turns recording off.
      def self.install(world : World, env = ENV, *, directory : String? = nil) : Recorder?
        if existing = world.resource?(Recorder)
          return existing
        end
        path = env[PATH_ENV]?.presence
        return nil if path && {"0", "off", "false"}.includes?(path.downcase)
        path ||= begin
          name = "garnet-profile-#{Time.local.to_s("%Y%m%d-%H%M%S")}.gprof"
          directory ? File.join(directory, name) : name
        end
        window = env[FRAMES_ENV]?.try(&.to_i?) || DEFAULT_FRAMES
        recorder = new(path, window: window)
        recorder.attach(world)
        recorder
      end

      def initialize(@path : String? = nil, *, window : Int = DEFAULT_FRAMES)
        raise ArgumentError.new("Profile window must be positive, got #{window}") unless window > 0
        @window = window.to_i32
        @frames = Ring(FrameSample).new(@window)
        @systems = Ring(SystemSample).new(@window * SYSTEMS_PER_FRAME)
        @passes = Ring(PassSample).new(@window * 4)
        @markers = Ring(MarkerSample).new(64)
        @counters = Ring(CounterSample).new(64)
        @gc_pauses = Ring(GCPauseSample).new(64)
        @audio_voices = Ring(AudioVoiceSample).new(64)
        @origin = Time.instant
        @origin_ticks = Crystal::System::Time.ticks.to_i64!
        @gc_total_bytes = GC.stats.total_bytes.to_i64
        @meta["started_at"] = JSON::Any.new(Time.utc.to_rfc3339)
        @meta["format"] = JSON::Any.new("gprof")
        @meta["platform"] = JSON::Any.new({{ flag?(:darwin) ? "darwin" : flag?(:win32) ? "windows" : flag?(:linux) ? "linux" : flag?(:wasm32) ? "web" : "other" }})
        @meta["release"] = JSON::Any.new({{ flag?(:release) }})
        @meta["crystal"] = JSON::Any.new(Crystal::VERSION)
        @meta["window"] = JSON::Any.new(@window.to_i64)
        @meta["pid"] = JSON::Any.new(Process.pid.to_i64)
        @meta["program"] = JSON::Any.new(File.basename(PROGRAM_NAME))
      end

      # Adds this recorder to *world* as a resource and turns on the
      # measurements it reads: ECS system timing, worker timing and the GC
      # pause probe.
      def attach(world : World) : Nil
        world.add_resource(self)
        world.schedule.profiling = true
        jobs_pool(world).try &.profiling = true
        GCRuntime::Pauses.install
        @gc_seen = GCRuntime::Pauses.count
      end

      # Calls *block* at the end of every frame, before the frame is stored,
      # so it can report data with `#pass`, `#count` and `#mark`.
      def add_collector(&block : Recorder ->) : Nil
        @collectors << block
      end

      # The time since the session started.
      def elapsed : Time::Span
        Time.instant - @origin
      end

      # Captures the calling thread's raw return addresses (zero symbolication
      # overhead on the hot path) and returns a deduplicated 1-based stack ID.
      # Symbolication happens once in `#snapshot` / `#close`.
      def capture_stack : UInt32
        {% if flag?(:wasm32) %}
          NO_STACK
        {% else %}
          stack = Exception::CallStack.new
          locked { intern_raw_stack(stack) }
        {% end %}
      end

      # Records the instant *name* in the current frame.
      def mark(name : String, *, capture_stack : Bool = false, stack_id : UInt32 = NO_STACK) : Nil
        at = elapsed.total_nanoseconds.to_i64
        resolved_stack = stack_id != NO_STACK ? stack_id : (capture_stack ? self.capture_stack : NO_STACK)
        locked { @markers.push(MarkerSample.new(@frame_index, intern(name), at, resolved_stack), keep_from) }
      end

      # Records *value* for the counter *name* in the current frame.
      def count(name : String, value : Float64) : Nil
        locked { @counters.push(CounterSample.new(@frame_index, intern(name), value), keep_from) }
      end

      # Called on the World thread for observations collected from the mixer
      # or scene. Numeric identities never consume slots in the name table.
      def audio_voice(state : AudioVoiceState, *, cue : UInt64? = nil, mixer : UInt64? = nil,
                      voice : UInt64? = nil, bus : Int32? = nil, kind : AudioVoiceKind = AudioVoiceKind::Unknown,
                      gain : Float32? = nil, pan : Float32? = nil, entity : EntityHandle? = nil, name : String? = nil) : Nil
        return if @closed
        locked do
          # The shared name table can fill up. Omit a new label rather than
          # attributing this emitter to the last interned name.
          label = name.try { |text| @names[text]? || (intern(text) if @name_list.size <= UInt16::MAX) }
          sample = AudioVoiceSample.new(@frame_index, state, cue, mixer, voice, bus, kind, gain, pan, entity, label)
          # A snapshot taken mid-frame must still contain every voice
          # from the oldest completed frame.
          @audio_voices.push(sample, snapshot_start)
        end
      end

      # Records a span *name* of *duration* in the `user` phase. *started*
      # places it on the timeline, in *lane* (see `SystemSample`).
      def span(name : String, duration : Time::Span, started : Time::Instant? = nil, lane : UInt8 = 0_u8,
               *, stack_id : UInt32 = NO_STACK, allocated_bytes : Int64 = 0_i64) : Nil
        start_ns = started ? (started - @origin).total_nanoseconds.to_i64 : NO_START
        locked do
          @systems.push(SystemSample.new(@frame_index, intern(name), USER_PHASE, 1_u16, duration.total_nanoseconds.to_i64,
            start_ns, lane, stack_id, allocated_bytes), keep_from)
        end
      end

      # Records a render pass of the current frame. *gpu* is `nil` when the
      # backend can't time passes; *gpu_start_ns* is monotonic CPU-aligned
      # ticks when GPU execution began (converted to session-relative ns).
      def pass(name : String, cpu : Time::Span, gpu : Time::Span?, draws : Int, instances : Int, triangles : Int,
               *, allocated_bytes : Int64 = 0_i64, gpu_start_ns : Int64? = nil) : Nil
        gpu_ns = gpu ? gpu.total_nanoseconds.to_i64 : NO_GPU
        rel_start = gpu_start_ns ? (gpu_start_ns - @origin_ticks) : NO_START
        locked do
          @passes.push(PassSample.new(@frame_index, intern(name), cpu.total_nanoseconds.to_i64, gpu_ns,
            draws.to_i32, instances.to_i32, triangles.to_i64, allocated_bytes, rel_start), keep_from)
        end
      end

      # Ends the current frame, which began work at *work_started*, and
      # stores its samples.
      def end_frame(world : World, work_started : Time::Instant, now : Time::Instant = Time.instant) : Nil
        return if @closed
        @collectors.each &.call(self)
        locked { store_frame(world, work_started, now) }
      end

      private def store_frame(world : World, work_started : Time::Instant, now : Time::Instant) : Nil
        frame = @frame_index
        keep = keep_from
        schedule = world.schedule
        origin_ns = schedule.frame_started.try { |started| (started - @origin).total_nanoseconds.to_i64 }
        schedule.each_frame_timing do |timing|
          start_ns = origin_ns ? origin_ns + timing.started.total_nanoseconds.to_i64 : NO_START
          @systems.push(SystemSample.new(frame, intern(timing.name || "system"), timing.phase.value.to_u8,
            timing.runs.clamp(0, UInt16::MAX).to_u16, timing.duration.total_nanoseconds.to_i64,
            start_ns, timing.lane.clamp(0, UInt8::MAX).to_u8, NO_STACK, timing.allocated_bytes), keep)
        end
        collections = 0_u32
        pause_ns = 0_i64
        @gc_seen = GCRuntime::Pauses.each_since(@gc_seen) do |pause|
          collections += 1
          pause_ns += pause.duration.total_nanoseconds.to_i64
          @gc_pauses.push(GCPauseSample.new(frame, pause.start.total_nanoseconds.to_i64 - @origin_ticks,
            pause.duration.total_nanoseconds.to_i64, pause.stop_the_world.total_nanoseconds.to_i64), keep)
        end
        stats = GC.stats
        total = stats.total_bytes.to_i64
        allocated = total - @gc_total_bytes
        @gc_total_bytes = total
        jobs_completed, jobs_busy = jobs_delta(world)
        interval = now - (@last_end || work_started)
        @last_end = now
        @frames.push(FrameSample.new(frame, (work_started - @origin).total_nanoseconds.to_i64, interval.total_nanoseconds.to_i64,
          (now - work_started).total_nanoseconds.to_i64, stats.heap_size.to_i64, stats.free_bytes.to_i64, allocated,
          collections, pause_ns, jobs_completed, jobs_busy), keep)
        @frame_index += 1
      end

      # A snapshot of the frames kept so far.
      def session : Session
        locked { snapshot }
      end

      private def snapshot_start : UInt32
        @frame_index >= @window ? @frame_index - @window : 0_u32
      end

      private def snapshot : Session
        # The window of finished frames: the current one hasn't ended.
        keep = snapshot_start
        done = @frame_index
        meta = @meta.dup
        meta["frames_recorded"] = JSON::Any.new(done.to_i64)
        resolved_stacks = symbolicate_stacks
        Session.new(meta, @name_list.dup, @frames.to_a(keep, done), @systems.to_a(keep, done), @passes.to_a(keep, done),
          @markers.to_a(keep, done), @counters.to_a(keep, done), @gc_pauses.to_a(keep, done), resolved_stacks,
          @audio_voices.to_a(keep, done))
      end

      private def intern_raw_stack(stack : Exception::CallStack) : UInt32
        if existing = @raw_stack_ids[stack]?
          return existing
        end
        id = (@raw_stacks.size + 1).to_u32
        @raw_stacks << stack
        @raw_stack_ids[stack] = id
        id
      end

      private def symbolicate_stacks : Array(Array(UInt16))
        return [] of Array(UInt16) if @raw_stacks.empty?
        {% if flag?(:wasm32) %}
          @raw_stacks.map { [] of UInt16 }
        {% else %}
          @raw_stacks.map do |raw|
            frames = [] of UInt16
            raw.printable_backtrace.each do |entry|
              formatted = format_stack_frame(entry)
              next unless formatted
              frames << intern(formatted)
              break if frames.size >= MAX_STACK_DEPTH
            end
            frames
          end
        {% end %}
      end

      private INTERNAL_FRAME_PATTERNS = {
        "garnet-runtime/profile",
        "exception/call_stack",
        "Garnet::Profile",
        "__crystal_main",
        "main",
      }

      private def format_stack_frame(raw : String?) : String?
        return unless raw
        return if raw == "???" || raw.empty?
        return if INTERNAL_FRAME_PATTERNS.any? { |pattern| raw.includes?(pattern) }
        if idx = raw.index(" in '")
          loc = raw[0, idx]
          fn = raw[idx + 5..].rchop('\'')
          return if INTERNAL_FRAME_PATTERNS.any? { |pattern| fn == pattern || fn.includes?(pattern) }
          short_loc = shorten_location(loc)
          short_loc.empty? ? fn : "#{fn} (#{short_loc})"
        else
          raw
        end
      end

      private def shorten_location(loc : String) : String
        return "" if loc == "??" || loc.empty?
        parts = loc.split(':')
        file = File.basename(parts[0])
        line = parts[1]?
        line ? "#{file}:#{line}" : file
      end

      # Writes the session to *path*. Returns the path, or `nil` without one.
      def write(path : String? = @path) : String?
        return nil unless path
        session.write(path)
        path
      end

      # Writes the session file, stops recording and leaves *world*.
      # Repeated calls have no effect.
      def close(world : World? = nil) : Nil
        return if @closed
        @closed = true
        begin
          if written = write
            STDERR.puts "garnet: profile session written to #{written}"
          end
        ensure
          world.try { |owner| owner.remove_resource(Recorder) if owner.resource?(Recorder).same?(self) }
        end
      end

      # Reports whether `#close` has run.
      def closed? : Bool
        @closed
      end

      # The oldest frame the window still keeps once the current frame ends.
      private def keep_from : UInt32
        @frame_index >= @window ? @frame_index - @window + 1 : 0_u32
      end

      private def locked(&)
        until @guard.swap(1, :acquire) == 0
          while @guard.get(:relaxed) != 0
            Intrinsics.pause
          end
        end
        begin
          yield
        ensure
          @guard.set(0, :release)
        end
      end

      private def intern(name : String) : UInt16
        if index = @names[name]?
          return index
        end
        # The table is full: later new names share the last entry.
        return (@name_list.size - 1).to_u16 if @name_list.size > UInt16::MAX
        index = @name_list.size.to_u16
        @name_list << name
        @names[name] = index
        index
      end

      private def jobs_pool(world : World) : Jobs?
        world.resource?(Jobs) || Jobs.shared?
      end

      private def jobs_delta(world : World) : Tuple(Int32, Int64)
        pool = jobs_pool(world) || return {0, 0_i64}
        pool.profiling = true
        stats = pool.stats
        previous = @jobs_seen
        @jobs_seen = stats
        return {0, 0_i64} unless previous
        {(stats.completed - previous.completed).clamp(0, Int32::MAX).to_i32, (stats.busy - previous.busy).total_nanoseconds.to_i64}
      end
    end
  end
{% end %}
