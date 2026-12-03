require "spec"
require "file_utils"
require "garnet-runtime"

# A program that uses the annotation API and a HostDriver, as games do.
private PROFILED_PROGRAM = <<-CRYSTAL
  require "garnet-runtime"

  class QuietHost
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

  world = Garnet::World.new
  world.add_resource(Garnet::FramePolicy.new(fixed_delta: 10.milliseconds, frame_limit: 2))
  world.schedule.add(:update, name: "tick") do |w, _|
    Garnet::Profile.mark(w, "tick")
    Garnet::Profile.count(w, "frames", w.schedule.frame_count)
    Garnet::Profile.measure(w, "work") { }
  end
  world.driver = Garnet::HostDriver.new(QuietHost.new)
  world.run
  CRYSTAL

# Builds PROFILED_PROGRAM in release mode with *flags* and returns the
# symbol names of the executable.
private def release_symbols(dir : String, name : String, flags : Array(String)) : String
  source = File.join(dir, "program.cr")
  File.write(source, PROFILED_PROGRAM)
  output = File.join(dir, name)
  errors = IO::Memory.new
  # A cache of its own: the compiler tidies its cache directory, which
  # would remove the running spec executable from the shared one.
  env = {"CRYSTAL_CACHE_DIR" => File.join(dir, "cache")}
  status = Process.run("crystal", ["build", "--release", "--no-debug", source, "-o", output] + flags, env: env, error: errors, output: errors)
  fail "crystal build failed: #{errors}" unless status.success?
  symbols = IO::Memory.new
  Process.run("nm", [output], output: symbols).success?.should be_true
  symbols.to_s
end

{% unless flag?(:garnet_profile) %}
  describe "Garnet::Profile without -Dgarnet_profile" do
    it "defines no recorder" do
      Garnet::Profile::ENABLED.should be_false
      {{ Garnet::Profile.has_constant?(:Recorder) }}.should be_false
      {{ Garnet::Profile.has_constant?(:Ring) }}.should be_false
    end

    # nm reads the executables of Unix hosts; the Windows job skips this.
    {% unless flag?(:win32) %}
      it "compiles the recorder out of release builds, and in with the flag" do
        dir = File.tempname("profile-compile-out")
        Dir.mkdir_p(dir)
        plain = release_symbols(dir, "plain", [] of String)
        plain.should_not contain("Recorder")
        plain.should_not contain("each_frame_timing")
        profiled = release_symbols(dir, "profiled", ["-Dgarnet_profile"])
        profiled.should contain("Recorder")
      ensure
        dir.try { |path| FileUtils.rm_rf(path) }
      end
    {% end %}
  end
{% end %}
