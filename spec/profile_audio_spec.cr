require "spec"
require "garnet-runtime"

private alias AP = Garnet::Profile

describe "Recorded audio voices" do
  it "preserves exact cue, mixer, voice and emitter identities on disk and in traces" do
    frame = AP::FrameSample.new(7_u32, 1500_i64, 100_i64, 50_i64, 0_i64, 0_i64, 0_i64, 0_u32, 0_i64, 0, 0_i64)
    handle = Garnet::EntityHandle.new(2_u64, 17, 3_u64)
    voice = AP::AudioVoiceSample.new(7_u32, :playing, cue: UInt64::MAX, mixer: 5_u64, voice: 39_u64,
      bus: 2, kind: :clip, gain: 0.5_f32, pan: -0.3_f32, entity: handle, name: 0_u16)
    skipped = AP::AudioVoiceSample.new(7_u32, :skipped, cue: 9_u64)
    session = AP::Session.new(names: ["Bell"], frames: [frame], audio_voices: [voice, skipped])
    file = IO::Memory.new
    session.write(file)
    file.rewind
    read = AP::Session.read(file)
    read.audio_voices.should eq([voice, skipped])
    trace = IO::Memory.new
    read.write_trace(trace)
    events = JSON.parse(trace.to_s)["traceEvents"].as_a.select { |event| event["cat"]? == "audio" }
    events.size.should eq(2)
    events.first["name"].should eq("Bell")
    events.first["ts"].should eq(1.5)
    events.first["args"]["cue"].should eq(UInt64::MAX.to_s)
    events.first["args"]["generation"].should eq("3")
    events.last["args"]["state"].should eq("skipped")
    events.last["args"]["voice"].raw.should be_nil
    expect_raises(AP::FormatError, /truncated/) { AP::Session.read(IO::Memory.new(file.to_slice[0...-1])) }
  end

  it "keeps zero values distinct from absent values and rejects unknown wire tags" do
    sample = AP::AudioVoiceSample.new(0_u32, :scheduled, mixer: 0_u64, voice: 0_u64, bus: 0, gain: 0_f32, pan: 0_f32)
    session = AP::Session.new(audio_voices: [sample])
    file = IO::Memory.new
    session.write(file)
    file.rewind
    AP::Session.read(file).audio_voices.should eq([sample])
    # With no optional fields, the final sample occupies seven bytes.
    file = IO::Memory.new
    AP::Session.new(audio_voices: [AP::AudioVoiceSample.new(0_u32, :culled)]).write(file)
    file.to_slice[-3] = 255_u8
    file.rewind
    expect_raises(AP::FormatError, /voice state/) { AP::Session.read(file) }
  end

  it "reads a v5 file with no audio section" do
    file = IO::Memory.new
    file << "GPRF"
    file.write_bytes(5_u16, IO::ByteFormat::LittleEndian)
    file.write_bytes(2_u32, IO::ByteFormat::LittleEndian)
    file << "{}"
    8.times { file.write_bytes(0_u32, IO::ByteFormat::LittleEndian) }
    file.rewind
    AP::Session.read(file).audio_voices.should be_empty
  end

  it "rejects invalid label references and non-finite mix parameters" do
    sample = AP::AudioVoiceSample.new(0_u32, :playing, name: 1_u16)
    expect_raises(AP::FormatError) { AP::Session.new(audio_voices: [sample]).validate! }
    bad = AP::AudioVoiceSample.new(0_u32, :playing, gain: Float32::NAN)
    expect_raises(AP::FormatError) { AP::Session.new(audio_voices: [bad]).validate! }
  end
end

{% if flag?(:garnet_profile) %}
  describe Garnet::Profile::Recorder do
    it "keeps the last finished frame when the next frame fills the ring" do
      recorder = Garnet::Profile::Recorder.new(window: 1)
      world = Garnet::World.new
      64.times { |id| recorder.audio_voice(:playing, mixer: 1_u64, voice: id.to_u64) }
      recorder.end_frame(world, Time.instant)
      recorder.audio_voice(:skipped, cue: 91_u64)
      recorder.session.audio_voices.size.should eq(64)
      recorder.end_frame(world, Time.instant)
      recorder.session.audio_voices.map(&.cue).should eq([91_u64])
    ensure
      world.try &.close
    end

    it "keeps emitter identities in the rolling window without interning unique cue IDs" do
      recorder = Garnet::Profile::Recorder.new(window: 2)
      world = Garnet::World.new
      4.times do |index|
        handle = Garnet::EntityHandle.new(1_u64, 3, index.to_u64)
        100.times do |id|
          recorder.audio_voice(:scheduled, cue: (index * 100 + id + 1).to_u64, entity: handle, name: "Bell")
        end
        recorder.end_frame(world, Time.instant)
      end
      snapshot = recorder.session
      snapshot.audio_voices.size.should eq(200)
      snapshot.audio_voices.first.frame.should eq(2)
      snapshot.audio_voices.first.entity.should eq(Garnet::EntityHandle.new(1_u64, 3, 2_u64))
      snapshot.audio_voices.last.cue.should eq(400)
      snapshot.names.should eq(["Bell"])
      recorder.audio_voice(:skipped, cue: 401_u64)
      recorder.session.audio_voices.last.cue.should eq(400)
      recorder.close
      recorder.audio_voice(:queued, cue: 402_u64)
      recorder.session.audio_voices.should eq(snapshot.audio_voices)
    ensure
      world.try &.close
    end
  end
{% end %}
