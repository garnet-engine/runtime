# garnet-runtime

Add the runtime shard from your workspace or exported Garnet SDK to the
host application's `shard.yml`. For an SDK exported to `vendor/garnet`:

```yaml
dependencies:
  garnet-runtime:
    path: vendor/garnet/runtime
```

Require `garnet-runtime` for `Garnet::Runtime`, `HostEvent`, `Diagnostics`,
and ECS. The host forwards lifecycle events and supplies its clock on the
simulation owner thread. Once resumed with a surface, each call to `frame`
advances the world's schedule. Use one frame driver per world.

```crystal
require "garnet-runtime"

world = Garnet::World.new
runtime = Garnet::Runtime.new(world)
registration = world.schedule.add(:fixed_update) { |_, seconds| puts seconds }
runtime.handle(:resume)
runtime.handle(:surface_available)
runtime.frame
registration.close
```

Run `scripts/check-portable-runtime` from the workspace to export the portable
SDK, install its dependencies offline, and exercise a host frame.

## Drivers, lifecycle and frame pacing

`World#run` hands control to a `Garnet::Driver`. `Garnet::HostDriver` drives
any `Garnet::Host` (a window or screen adapter that implements `poll`,
`close_requested?`, `focused?` and `drawable?`, plus optional `wait`,
`before_frame` and `after_frame`). App plugins such as
`Garnet::App::Desktop` install one for you.

Each iteration polls the host, maps focus to `Resume`/`Suspend` and
visibility to `SurfaceAvailable`/`SurfaceLost`, and advances one frame while
active. A close request or `World#exit` ends the loop with `Close`.

- `Garnet::Lifecycle` (resource) tracks foreground, surface, audio
  interruption and close. `lifecycle.subscribe(world) { |event| }` runs
  synchronously when the host reports an event, even between frames, so
  services like audio can stop immediately. The same events are emitted into
  the world as `HostEvent` for systems.
- `Garnet::FramePolicy` (resource) holds `max_frame` (delta clamp, 100 ms),
  `fixed_delta` (exact per-frame delta for captures and replays),
  `pause_when_unfocused`, `frame_limit` and `idle_wait`. Drivers read it
  every frame. Frames drawn during a live window resize also count toward
  `frame_limit`. If one reaches the limit, the driver exits as soon as
  the host finishes polling.

`Runtime#step(delta)` advances an exact delta while active, alongside
`Runtime#frame`, which measures the host clock. `Runtime` and the raw hosts
stay usable directly for custom loops.

## Profiling sessions

Builds compiled with `-Dgarnet_profile` (`garnet build --profiling`, or
`garnet run --profiling`) record a profiling session and write it to a
`.gprof` file when the game exits. Without the flag the recorder is not
compiled at all. Recording is read-only observation: it writes a file and
never talks to the editor. Open the file in the editor's Profiler.

- `HostDriver` installs a `Garnet::Profile::Recorder` world resource.
  `GARNET_PROFILE=path.gprof` names the file (default
  `garnet-profile-<time>.gprof` in the working directory; `0`/`off`
  disables recording) and `GARNET_PROFILE_FRAMES` the rolling window of
  most recent frames kept (default 3600).
- Each frame records the time since the previous frame and the time
  worked, every ECS system's time, run count, start time and thread (its
  timeline lane: the World thread or a `Jobs` worker), GC collections and pauses,
  heap size and bytes allocated, `Jobs` worker activity, and render passes
  (CPU and GPU time, draws, instances, triangles) that the renderer
  reports through `Recorder#pass` or `#add_collector`.
- Games annotate with `Garnet::Profile.mark(world, "boss_spawn")`,
  `Profile.count(world, "enemies", n)` and
  `Profile.measure(world, "ai.plan") { ... }`, which compile to nothing
  without the flag.
- `Garnet::Profile::Session.read(path)` reads a session in any build;
  `#summary(from_frame, to_frame)` gives frame-time percentiles and
  histogram, hitches, per-system and per-phase statistics, pass and draw
  statistics, GC and allocation statistics, markers and counters as
  JSON-serializable data. `#timeline(frame)` lays one frame out in lanes
  (one per thread, plus GC) with markers and the frame's passes, and
  `#write_trace(io)` exports Chrome/Perfetto JSON with systems and spans on
  named per-thread tracks.

Samples go into preallocated rings of pointer-free structs, so recording
stops allocating once the rings hold a window. The `.gprof` format is
little-endian binary: `GPRF`, a version, JSON metadata, a name table, then
fixed-size frame, system, pass, marker, counter and GC records. Version 2
added each system record's start time and lane; version 1 files still
read, with `NO_START` starts (their timelines are laid end to end and
marked estimated).

### Audio voice observations

Version 6 appends a frame-indexed audio voice track. Rebuild the editor to
read new recordings. Files from versions 1 through 5 open with an empty
`Session#audio_voices` array.

In a profiling build, `Recorder#audio_voice` records a cue or mixer voice
observation in the current game frame. A cue can be queued or skipped
before it acquires a mixer voice. Group voices by mixer ID and voice serial.
If an emitter is known, its world, slot and generation identify the original
entity even when its slot is reused. The optional display name indexes the
session name table. Missing gain, pan or bus values remain absent.

The trace exporter places observations on the Audio voices track at the
start of their game frame. These are observations at frame granularity.
The 64-bit identifiers are decimal strings in JSON to preserve precision.

## Crash Reporting

`Garnet::CrashReport.guard(dir, app_name:, app_version:, gpu_info:, logs: ring)`
captures unhandled exceptions (exception class, message, stack trace, platform,
arch, GPU info, tags, and recent `Garnet::LogRing` entries) and writes an
atomic `garnet-crash-v1` JSON report to disk before re-raising.
