require "json"
require "garnet-ecs"
require "./profile/audio"

module Garnet
  # Profiling sessions recorded by player builds.
  #
  # A build compiled with `-Dgarnet_profile` (`garnet build --profiling`)
  # includes `Profile::Recorder`, which samples every frame into
  # preallocated rings and writes a `.gprof` session file when the game
  # exits. The editor's Profiler opens those files. Recording only writes
  # to disk: there is no channel back to the editor, and builds without the
  # flag contain none of the recorder.
  #
  # The data types, `Session.read` and `Session#summary` are always
  # available, so tools can read sessions without the flag.
  #
  # Games annotate sessions with `Profile.mark`, `Profile.count` and
  # `Profile.measure`. Without the flag they compile to nothing.
  module Profile
    # Whether this build includes the recorder.
    ENABLED = {{ flag?(:garnet_profile) }}

    # The session file's leading bytes.
    MAGIC = "GPRF"
    # The session format version this build writes. It reads this and every
    # older version.
    VERSION = 6_u16
    # Phase code of spans recorded with `Profile.measure`.
    USER_PHASE = 255_u8
    # Phase code of editor host/UI overhead spans recorded during in-editor Preview.
    EDITOR_PHASE = 254_u8
    # Lane code of editor host/UI overhead spans recorded during in-editor Preview.
    EDITOR_LANE = 250_u8
    # `PassSample#gpu_ns` when the backend can't time passes on the GPU.
    NO_GPU = -1_i64
    # `SystemSample#start_ns` when the session didn't record start times
    # (version 1 sessions).
    NO_START = -1_i64
    # `SystemSample#stack_id` / `MarkerSample#stack_id` when no call stack was
    # captured. Non-zero values are 1-based indices into `Session#stacks`.
    NO_STACK = 0_u32

    # Raised for a file that is not a session this build can read.
    class FormatError < Exception
    end

    # One frame. Times are nanoseconds; *start_ns* counts from the start of
    # the session. *interval_ns* is the time since the previous frame ended
    # (what players feel, including vsync waits), and *work_ns* the time
    # this frame spent from polling input to its frame boundary. Memory
    # figures come from the collector at the end of the frame;
    # *allocated_bytes* is what the frame allocated.
    record FrameSample,
      index : UInt32,
      start_ns : Int64,
      interval_ns : Int64,
      work_ns : Int64,
      heap_bytes : Int64,
      free_bytes : Int64,
      allocated_bytes : Int64,
      gc_collections : UInt32,
      gc_pause_ns : Int64,
      jobs_completed : Int32,
      jobs_busy_ns : Int64

    # One ECS system's time in a frame (or a `Profile.measure` span when
    # *phase* is `USER_PHASE`). *name* indexes `Session#names`.
    #
    # *start_ns* is when its first run that frame began, counted from the
    # start of the session (`NO_START` when unknown), *lane* the thread
    # it ran on: 0 for the World thread, `n` for `Jobs` worker `n - 1`, and
    # *stack_id* a 1-based index into `Session#stacks` (`NO_STACK` when none).
    record SystemSample, frame : UInt32, name : UInt16, phase : UInt8, runs : UInt16, duration_ns : Int64,
      start_ns : Int64 = NO_START, lane : UInt8 = 0_u8, stack_id : UInt32 = NO_STACK,
      allocated_bytes : Int64 = 0_i64

    # One render pass. *gpu_ns* is `NO_GPU` when unavailable; *gpu_start_ns* is
    # session-relative nanoseconds when GPU execution began (`NO_START` when
    # unavailable, e.g. format versions 1–4).
    record PassSample, frame : UInt32, name : UInt16, cpu_ns : Int64, gpu_ns : Int64,
      draws : Int32, instances : Int32, triangles : Int64, allocated_bytes : Int64 = 0_i64,
      gpu_start_ns : Int64 = NO_START

    # A `Profile.mark` call, *at_ns* from the start of the session, with an
    # optional 1-based *stack_id* into `Session#stacks`.
    record MarkerSample, frame : UInt32, name : UInt16, at_ns : Int64, stack_id : UInt32 = NO_STACK

    # A `Profile.count` value.
    record CounterSample, frame : UInt32, name : UInt16, value : Float64

    # One garbage collection: its start, full duration and the part that
    # stopped the world.
    record GCPauseSample, frame : UInt32, start_ns : Int64, duration_ns : Int64, stop_the_world_ns : Int64

    # Adds a named instant to the session, for example `"boss_spawn"`.
    # Captures the calling stack when *stack* is true.
    def self.mark(world : World, name : String, *, stack : Bool = true) : Nil
      {% if flag?(:garnet_profile) %}
        world.resource?(Recorder).try &.mark(name, capture_stack: stack)
      {% end %}
    end

    # Records *value* for the counter *name* in the current frame.
    def self.count(world : World, name : String, value : Number) : Nil
      {% if flag?(:garnet_profile) %}
        world.resource?(Recorder).try &.count(name, value.to_f64)
      {% end %}
    end

    # Runs the block, recording its duration as the span *name* in the
    # session's `user` phase. Captures the caller stack when *stack* is true.
    # Returns the block's value.
    def self.measure(world : World, name : String, *, stack : Bool = true, &)
      {% if flag?(:garnet_profile) %}
        if recorder = world.resource?(Recorder)
          stack_id = stack ? recorder.capture_stack : NO_STACK
          started = Time.instant
          alloc_before = GC.stats.total_bytes.to_i64
          begin
            return yield
          ensure
            alloc_delta = (GC.stats.total_bytes.to_i64 - alloc_before).clamp(0_i64, Int64::MAX)
            recorder.span(name, Time.instant - started, started, lane(world), stack_id: stack_id, allocated_bytes: alloc_delta)
          end
        end
      {% end %}
      yield
    end

    # The timeline lane of the calling thread in *world*: 0 off the job
    # pool's workers (the World thread), `n` on worker `n - 1`.
    def self.lane(world : World) : UInt8
      # `World#jobs` would start the shared pool; only look at one that runs.
      jobs = world.resource?(Jobs) || Jobs.shared? || return 0_u8
      index = jobs.worker_index
      index >= jobs.worker_count ? 0_u8 : (index + 1).clamp(0, UInt8::MAX).to_u8
    end

    # A display name for timeline *lane*.
    def self.lane_name(lane : Int) : String
      return "World thread" if lane == 0
      return "Editor" if lane == EDITOR_LANE
      "Worker #{lane - 1}"
    end

    # The phase name for a `SystemSample#phase` code.
    def self.phase_name(code : UInt8) : String
      return "user" if code == USER_PHASE
      return "editor" if code == EDITOR_PHASE
      Schedule::Phase.from_value?(code.to_i32).try(&.to_s.underscore) || "phase_#{code}"
    end

    # A recorded session: its metadata, name table and samples, oldest first.
    class Session
      getter meta : Hash(String, JSON::Any)
      getter names : Array(String)
      getter frames : Array(FrameSample)
      getter systems : Array(SystemSample)
      getter passes : Array(PassSample)
      getter markers : Array(MarkerSample)
      getter counters : Array(CounterSample)
      getter gc_pauses : Array(GCPauseSample)
      getter audio_voices : Array(AudioVoiceSample)
      # Deduplicated call stacks (innermost caller first), each frame an index
      # into `#names`. Referenced by 1-based `stack_id` on `SystemSample` and
      # `MarkerSample`.
      getter stacks : Array(Array(UInt16))

      def initialize(@meta = {} of String => JSON::Any, @names = [] of String, @frames = [] of FrameSample,
                     @systems = [] of SystemSample, @passes = [] of PassSample, @markers = [] of MarkerSample,
                     @counters = [] of CounterSample, @gc_pauses = [] of GCPauseSample,
                     @stacks = [] of Array(UInt16), @audio_voices = [] of AudioVoiceSample)
      end

      # Reads the session file at *path*.
      def self.read(path : String | Path) : Session
        File.open(path, "rb") { |file| read(file) }
      end

      # Reads a session from *io*. Raises `FormatError` when *io* doesn't
      # hold a session of a supported version.
      private def self.read_system(io : IO, version : UInt16) : SystemSample
        frame, name, phase, runs, duration = read_u32(io), read_u16(io), read_u8(io), read_u16(io), read_i64(io)
        if version >= 4
          SystemSample.new(frame, name, phase, runs, duration, read_i64(io), read_u8(io), read_u32(io), read_i64(io))
        elsif version >= 3
          SystemSample.new(frame, name, phase, runs, duration, read_i64(io), read_u8(io), read_u32(io))
        elsif version >= 2
          SystemSample.new(frame, name, phase, runs, duration, read_i64(io), read_u8(io))
        else
          SystemSample.new(frame, name, phase, runs, duration)
        end
      end

      def self.read(io : IO) : Session
        magic = Bytes.new(MAGIC.bytesize)
        io.read_fully?(magic) || raise FormatError.new("Not a Garnet profile session (file too short)")
        raise FormatError.new("Not a Garnet profile session (bad magic)") unless String.new(magic) == MAGIC
        version = read_u16(io)
        raise FormatError.new("Profile session version #{version} is newer than this build reads (#{VERSION})") if version > VERSION
        meta = JSON.parse(read_string(io, read_u32(io))).as_h? || raise FormatError.new("Profile session metadata is not an object")
        names = Array(String).new(read_u32(io)) { read_string(io, read_u16(io)) }
        frames = read_array(io) do
          FrameSample.new(read_u32(io), read_i64(io), read_i64(io), read_i64(io), read_i64(io), read_i64(io),
            read_i64(io), read_u32(io), read_i64(io), read_i32(io), read_i64(io))
        end
        systems = read_array(io) { read_system(io, version) }
        passes = read_array(io) do
          if version >= 5
            PassSample.new(read_u32(io), read_u16(io), read_i64(io), read_i64(io), read_i32(io), read_i32(io), read_i64(io), read_i64(io), read_i64(io))
          elsif version >= 4
            PassSample.new(read_u32(io), read_u16(io), read_i64(io), read_i64(io), read_i32(io), read_i32(io), read_i64(io), read_i64(io))
          else
            PassSample.new(read_u32(io), read_u16(io), read_i64(io), read_i64(io), read_i32(io), read_i32(io), read_i64(io))
          end
        end
        markers = read_array(io) do
          if version >= 3
            MarkerSample.new(read_u32(io), read_u16(io), read_i64(io), read_u32(io))
          else
            MarkerSample.new(read_u32(io), read_u16(io), read_i64(io))
          end
        end
        counters = read_array(io) { CounterSample.new(read_u32(io), read_u16(io), read_f64(io)) }
        pauses = read_array(io) { GCPauseSample.new(read_u32(io), read_i64(io), read_i64(io), read_i64(io)) }
        stacks = if version >= 3
                   read_array(io) do
                     count = read_u16(io)
                     Array(UInt16).new(count) { read_u16(io) }
                   end
                 else
                   [] of Array(UInt16)
                 end
        voices = version >= 6 ? read_array(io) { read_audio_voice(io) } : [] of AudioVoiceSample
        session = new(meta, names, frames, systems, passes, markers, counters, pauses, stacks, voices)
        session.validate!
        session
      rescue IO::EOFError
        raise FormatError.new("Profile session is truncated")
      end

      # Writes the session to *path* atomically (through a temporary file).
      def write(path : String | Path) : Nil
        path = path.to_s
        dir = File.dirname(path)
        Dir.mkdir_p(dir) unless dir.empty? || dir == "."
        temporary = "#{path}.tmp.#{Process.pid}"
        begin
          File.open(temporary, "wb") { |file| write(file) }
          File.rename(temporary, path)
        ensure
          File.delete?(temporary)
        end
      end

      # Writes the session in the `.gprof` format to *io*.
      def write(io : IO) : Nil
        io << MAGIC
        io.write_bytes(VERSION, IO::ByteFormat::LittleEndian)
        Session.write_string(io, @meta.to_json, UInt32)
        io.write_bytes(@names.size.to_u32, IO::ByteFormat::LittleEndian)
        @names.each { |name| Session.write_string(io, name, UInt16) }
        Session.write_array(io, @frames) do |frame|
          Session.put(io, frame.index, frame.start_ns, frame.interval_ns, frame.work_ns, frame.heap_bytes, frame.free_bytes,
            frame.allocated_bytes, frame.gc_collections, frame.gc_pause_ns, frame.jobs_completed, frame.jobs_busy_ns)
        end
        Session.write_array(io, @systems) do |sample|
          Session.put(io, sample.frame, sample.name, sample.phase, sample.runs, sample.duration_ns, sample.start_ns,
            sample.lane, sample.stack_id, sample.allocated_bytes)
        end
        Session.write_array(io, @passes) do |pass|
          Session.put(io, pass.frame, pass.name, pass.cpu_ns, pass.gpu_ns, pass.draws, pass.instances, pass.triangles,
            pass.allocated_bytes, pass.gpu_start_ns)
        end
        Session.write_array(io, @markers) { |marker| Session.put(io, marker.frame, marker.name, marker.at_ns, marker.stack_id) }
        Session.write_array(io, @counters) { |counter| Session.put(io, counter.frame, counter.name, counter.value) }
        Session.write_array(io, @gc_pauses) do |pause|
          Session.put(io, pause.frame, pause.start_ns, pause.duration_ns, pause.stop_the_world_ns)
        end
        Session.write_array(io, @stacks) do |stack|
          io.write_bytes(stack.size.to_u16, IO::ByteFormat::LittleEndian)
          stack.each { |frame_idx| io.write_bytes(frame_idx, IO::ByteFormat::LittleEndian) }
        end
        Session.write_array(io, @audio_voices) { |sample| Session.write_audio_voice(io, sample) }
      end

      # The name at *index* of `#names`.
      def name(index : UInt16) : String
        @names[index]? || "?"
      end

      # Resolved caller frame strings (innermost caller first) for 1-based *stack_id*.
      def stack_frames(stack_id : UInt32) : Array(String)
        return [] of String if stack_id == NO_STACK || stack_id > @stacks.size
        @stacks[stack_id - 1].map { |idx| name(idx) }
      end

      # Raises `FormatError` if a sample names an index outside `#names` or `#stacks`.
      def validate! : Nil
        count = @names.size
        stack_count = @stacks.size
        @audio_voices.each &.validate!(count)
        bad = @systems.any? { |sample| sample.name >= count || sample.stack_id > stack_count } ||
              @passes.any? { |sample| sample.name >= count } ||
              @markers.any? { |sample| sample.name >= count || sample.stack_id > stack_count } ||
              @counters.any? { |sample| sample.name >= count } ||
              @stacks.any? { |stack| stack.any?(&.>=(count)) }
        raise FormatError.new("Profile session refers to a name or stack it doesn't define") if bad
      end

      # Statistics over the session, or over frames *from_frame* to
      # *to_frame* (inclusive frame indices) when given.
      def summary(from_frame : Int? = nil, to_frame : Int? = nil, *, hitch_ms : Float64? = nil) : Summary
        Summary.new(self, from_frame.try(&.to_u32), to_frame.try(&.to_u32), hitch_ms)
      end

      # Writes a Chrome/Perfetto JSON trace: frames, GC collections and
      # markers as slices and instants, every system and `Profile.measure`
      # span on the lane of the thread that ran it, and heap, allocation and
      # counter tracks. Each lane is a named thread: `frames`, `gc`, `World
      # thread` and `Worker n`.
      def write_trace(io : IO) : Nil
        lanes = Set(Int32).new
        JSON.build(io) do |json|
          json.object do
            json.field "traceEvents" do
              json.array do
                @frames.each do |frame|
                  {name: "frame #{frame.index}", ph: "X", pid: 1, tid: 0, ts: frame.start_ns / 1000.0, dur: frame.work_ns / 1000.0}.to_json(json)
                  {name: "heap", ph: "C", pid: 1, tid: 0, ts: frame.start_ns / 1000.0,
                   args: {heap_bytes: frame.heap_bytes, allocated_bytes: frame.allocated_bytes}}.to_json(json)
                end
                @gc_pauses.each do |pause|
                  {name: "gc", ph: "X", pid: 1, tid: 1, ts: pause.start_ns / 1000.0, dur: pause.duration_ns / 1000.0,
                   args: {stop_the_world_us: pause.stop_the_world_ns / 1000.0}}.to_json(json)
                end
                @systems.each do |sample|
                  next if sample.start_ns == NO_START
                  lanes << sample.lane.to_i32
                  {name: name(sample.name), cat: Profile.phase_name(sample.phase), ph: "X", pid: 1, tid: TRACE_LANE_TID + sample.lane,
                   ts: sample.start_ns / 1000.0, dur: sample.duration_ns / 1000.0, args: {frame: sample.frame, runs: sample.runs}}.to_json(json)
                end
                @markers.each do |marker|
                  {name: name(marker.name), ph: "i", s: "g", pid: 1, tid: 0, ts: marker.at_ns / 1000.0}.to_json(json)
                end
                starts = @frames.to_h { |frame| {frame.index, frame.start_ns} }
                @counters.each do |counter|
                  {name: name(counter.name), ph: "C", pid: 1, tid: 0, ts: (starts[counter.frame]? || 0_i64) / 1000.0,
                   args: {value: counter.value}}.to_json(json)
                end
                unless @audio_voices.empty?
                  {name: "thread_name", ph: "M", pid: 1, tid: 2, args: {name: "Audio voices"}}.to_json(json)
                  @audio_voices.each do |sample|
                    label = sample.name.try { |index| name(index) } || "Audio voice"
                    {name: label, cat: "audio", ph: "i", s: "t", pid: 1, tid: 2,
                     ts: (starts[sample.frame]? || 0_i64) / 1000.0, args: sample.trace_args}.to_json(json)
                  end
                end
                {name: "process_name", ph: "M", pid: 1, args: {name: @meta["program"]?.try(&.as_s?) || "garnet"}}.to_json(json)
                {name: "thread_name", ph: "M", pid: 1, tid: 0, args: {name: "frames"}}.to_json(json)
                {name: "thread_name", ph: "M", pid: 1, tid: 1, args: {name: "gc"}}.to_json(json)
                lanes.each do |lane|
                  {name: "thread_name", ph: "M", pid: 1, tid: TRACE_LANE_TID + lane, args: {name: Profile.lane_name(lane)}}.to_json(json)
                  {name: "thread_sort_index", ph: "M", pid: 1, tid: TRACE_LANE_TID + lane, args: {sort_index: TRACE_LANE_TID + lane}}.to_json(json)
                end
              end
            end
          end
        end
      end

      # Trace thread id of timeline lane 0; lane `n` is this plus `n`.
      TRACE_LANE_TID = 10

      # The timeline of the frame with index *frame*: one lane per thread
      # that ran systems or `Profile.measure` spans, then a GC lane when
      # collections ran. Returns `nil` when the session doesn't keep that
      # frame.
      def timeline(frame : Int) : Timeline?
        index = frame.to_u32
        sample = @frames.find { |candidate| candidate.index == index } || return
        Timeline.new(self, sample)
      end

      protected def self.put(io : IO, *values) : Nil
        values.each { |value| io.write_bytes(value, IO::ByteFormat::LittleEndian) }
      end

      protected def self.write_string(io : IO, text : String, size : T.class) : Nil forall T
        bytes = text.to_slice
        bytes = bytes[0, T::MAX.to_i32] if bytes.size > T::MAX
        io.write_bytes(T.new(bytes.size), IO::ByteFormat::LittleEndian)
        io.write(bytes)
      end

      protected def self.write_array(io : IO, items : Array(T), & : T ->) : Nil forall T
        io.write_bytes(items.size.to_u32, IO::ByteFormat::LittleEndian)
        items.each { |item| yield item }
      end

      private def self.read_array(io : IO, & : -> T) : Array(T) forall T
        count = read_u32(io)
        Array(T).new(count) { yield }
      end

      private def self.read_string(io : IO, size : Int) : String
        bytes = Bytes.new(size)
        io.read_fully(bytes)
        String.new(bytes)
      end

      {% for pair in [{"u8", UInt8}, {"u16", UInt16}, {"u32", UInt32}, {"i32", Int32}, {"i64", Int64}, {"f64", Float64}, {"u64", UInt64}, {"f32", Float32}] %}
        private def self.read_{{ pair[0].id }}(io : IO) : {{ pair[1] }}
          io.read_bytes({{ pair[1] }}, IO::ByteFormat::LittleEndian)
        end
      {% end %}
    end
  end
end

require "./profile/summary"
require "./profile/timeline"
require "./profile/recorder"
