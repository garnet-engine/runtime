require "json"
require "log"
require "file_utils"

module Garnet
  # Fixed-capacity thread-safe ring buffer of recent log lines for crash reports.
  class LogRing < ::Log::Backend
    @mutex = Mutex.new
    @entries : Deque(String)
    @capacity : Int32

    def initialize(@capacity : Int32 = 128, dispatch_mode : ::Log::DispatchMode = :sync)
      raise ArgumentError.new("LogRing capacity must be positive") unless @capacity > 0
      super(dispatch_mode)
      @entries = Deque(String).new(@capacity)
    end

    def write(entry : ::Log::Entry) : Nil
      line = "#{entry.timestamp.to_rfc3339} [#{entry.severity}] #{entry.source}: #{entry.message}"
      push(line)
    end

    def push(line : String) : Nil
      @mutex.synchronize do
        @entries.shift if @entries.size >= @capacity
        @entries << line
      end
    end

    def entries : Array(String)
      @mutex.synchronize { @entries.to_a }
    end

    def clear : Nil
      @mutex.synchronize { @entries.clear }
    end
  end

  # Structured crash/panic report capturing exception class, message, stack trace,
  # app/engine version, OS/arch/GPU metadata, and recent log entries, written
  # atomically to disk on unhandled exceptions across macOS, Linux, and Windows.
  struct CrashReport
    SCHEMA          = "garnet-crash-v1"
    DEFAULT_VERSION = "0.1.0"
    alias LogSource = LogRing | Enumerable(String)

    getter timestamp : String
    getter app_name : String
    getter app_version : String
    getter engine_version : String
    getter platform : String
    getter arch : String
    getter gpu_info : String?
    getter exception_class : String
    getter message : String
    getter backtrace : Array(String)
    getter recent_logs : Array(String)
    getter tags : Hash(String, String)

    def initialize(@timestamp : String, @app_name : String, @app_version : String,
                   @engine_version : String, @platform : String, @arch : String,
                   @gpu_info : String?, @exception_class : String, @message : String,
                   @backtrace : Array(String), @recent_logs : Array(String),
                   @tags : Hash(String, String) = {} of String => String)
    end

    def self.capture(exception : Exception, *,
                     app_name : String = "garnet-app",
                     app_version : String = DEFAULT_VERSION,
                     engine_version : String = DEFAULT_VERSION,
                     gpu_info : String? = nil,
                     logs : LogSource? = nil,
                     tags : Hash(String, String) = {} of String => String) : self
      recent = case logs
               when LogRing            then logs.entries
               when Enumerable(String) then logs.to_a
               else                         [] of String
               end
      trace = exception.backtrace? || [] of String
      new(
        timestamp: Time.utc.to_rfc3339,
        app_name: app_name,
        app_version: app_version,
        engine_version: engine_version,
        platform: current_platform,
        arch: current_arch,
        gpu_info: gpu_info,
        exception_class: exception.class.name,
        message: exception.message || "",
        backtrace: trace,
        recent_logs: recent,
        tags: tags.dup
      )
    end

    def self.current_platform : String
      {% if flag?(:darwin) %}
        "macos"
      {% elsif flag?(:win32) %}
        "windows"
      {% elsif flag?(:linux) %}
        "linux"
      {% else %}
        "unknown"
      {% end %}
    end

    def self.current_arch : String
      {% if flag?(:aarch64) %}
        "aarch64"
      {% elsif flag?(:x86_64) %}
        "x86_64"
      {% else %}
        "unknown"
      {% end %}
    end

    def to_json(io : IO) : Nil
      JSON.build(io) do |json|
        json.object do
          json.field "schema", SCHEMA
          json.field "timestamp", @timestamp
          json.field "app_name", @app_name
          json.field "app_version", @app_version
          json.field "engine_version", @engine_version
          json.field "platform", @platform
          json.field "arch", @arch
          json.field "gpu_info", @gpu_info
          json.field "exception_class", @exception_class
          json.field "message", @message
          json.field "backtrace", @backtrace
          json.field "recent_logs", @recent_logs
          json.field "tags", @tags
        end
      end
    end

    # Atomically writes this crash report as JSON into *directory* and returns
    # the written file path.
    def write_to(directory : String | Path) : Path
      dir = Path[directory.to_s]
      Dir.mkdir_p(dir)
      stamp = Time.utc.to_s("%Y%m%dT%H%M%SZ")
      file_name = "crash-#{stamp}-#{Process.pid}-#{Random::Secure.hex(3)}.json"
      final_path = dir / file_name
      temp_path = dir / ".#{file_name}.tmp"
      File.write(temp_path, to_json)
      File.rename(temp_path, final_path)
      final_path
    end

    # Runs the block and, on any unhandled exception, writes a structured crash
    # report into *directory*, invokes *on_crash* if supplied, and re-raises
    # (unless *rethrow* is false).
    def self.guard(directory : String | Path, *,
                   app_name : String = "garnet-app",
                   app_version : String = DEFAULT_VERSION,
                   engine_version : String = DEFAULT_VERSION,
                   gpu_info : String? = nil,
                   logs : LogSource? = nil,
                   tags : Hash(String, String) = {} of String => String,
                   rethrow : Bool = true,
                   on_crash : Proc(CrashReport, Path, Nil)? = nil,
                   &)
      yield
    rescue ex : Exception
      report = capture(ex, app_name: app_name, app_version: app_version,
        engine_version: engine_version, gpu_info: gpu_info, logs: logs, tags: tags)
      path = report.write_to(directory)
      on_crash.try(&.call(report, path))
      raise ex if rethrow
    end
  end
end
