require "spec"
require "file_utils"
require "../src/garnet-runtime"

describe Garnet::CrashReport do
  it "writes an atomic structured crash report with stack trace, metadata, and recent logs on panic" do
    dir = File.join(Dir.tempdir, "garnet-crash-#{Random::Secure.hex(6)}")
    ring = Garnet::LogRing.new(capacity: 4)
    ring.push("boot: starting runtime")
    ring.push("scene: loaded level_01")
    ring.push("audio: device opened")
    ring.push("render: Metal pipeline ready")
    ring.push("gameplay: boss phase 2")

    written_path = nil.as(Path?)
    expect_raises(RuntimeError, "simulated engine panic") do
      Garnet::CrashReport.guard(
        dir,
        app_name: "Tideweave",
        app_version: "1.2.0",
        engine_version: "0.2.0",
        gpu_info: "Apple M3 Max (Metal)",
        logs: ring,
        tags: {"scene" => "level_01"},
        on_crash: ->(_report : Garnet::CrashReport, path : Path) { written_path = path; nil }
      ) do
        raise RuntimeError.new("simulated engine panic")
      end
    end

    path = written_path
    path.should_not be_nil
    if p = path
      File.exists?(p).should be_true
      parsed = JSON.parse(File.read(p))
      parsed["schema"].as_s.should eq("garnet-crash-v1")
      parsed["app_name"].as_s.should eq("Tideweave")
      parsed["app_version"].as_s.should eq("1.2.0")
      parsed["gpu_info"].as_s.should eq("Apple M3 Max (Metal)")
      parsed["exception_class"].as_s.should eq("RuntimeError")
      parsed["message"].as_s.should eq("simulated engine panic")
      parsed["backtrace"].as_a.size.should be > 0
      # Ring capacity was 4, so oldest line was evicted and last 4 retained
      logs = parsed["recent_logs"].as_a.map(&.as_s)
      logs.size.should eq(4)
      logs.first.should eq("scene: loaded level_01")
      logs.last.should eq("gameplay: boss phase 2")
      parsed["tags"]["scene"].as_s.should eq("level_01")
    end
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end
