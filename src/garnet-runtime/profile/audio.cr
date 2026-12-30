module Garnet::Profile
  # Wire values in version 6. Queued and skipped cues need no mixer voice.
  enum AudioVoiceState : UInt8
    Queued    = 0
    Scheduled = 1
    Playing   = 2
    Virtual   = 3
    Finished  = 4
    Stopped   = 5
    Failed    = 6
    Skipped   = 7
    Culled    = 8
  end

  enum AudioVoiceKind : UInt8
    Unknown = 0
    Clip    = 1
    Stream  = 2
    Source  = 3
  end

  # Observation on a game frame. A mixer voice is identified by the pair
  # (mixer, voice). A retained entity handle is historical, never a live
  # lookup in the editor. Only the optional display name is interned.
  record AudioVoiceSample, frame : UInt32, state : AudioVoiceState,
    cue : UInt64? = nil, mixer : UInt64? = nil, voice : UInt64? = nil,
    bus : Int32? = nil, kind : AudioVoiceKind = AudioVoiceKind::Unknown,
    gain : Float32? = nil, pan : Float32? = nil,
    entity : EntityHandle? = nil, name : UInt16? = nil do
    def validate!(name_count : Int32) : Nil
      raise FormatError.new("Unknown audio emitter name") if @name.try { |index| index >= name_count }
      raise FormatError.new("Invalid audio gain") if @gain.try { |value| !value.finite? || value < 0 }
      raise FormatError.new("Invalid audio pan") if @pan.try { |value| !(-1..1).includes?(value) }
      raise FormatError.new("Missing audio mixer identity") if @voice && !@mixer
    end

    # Keep 64-bit IDs exact when consumed by JavaScript trace viewers.
    def trace_args
      {frame: @frame, state: @state.to_s.underscore, kind: @kind.to_s.underscore,
       cue: @cue.try(&.to_s), mixer: @mixer.try(&.to_s), voice: @voice.try(&.to_s),
       bus: @bus, gain: @gain, pan: @pan, world: @entity.try(&.world_id.to_s),
       slot: @entity.try(&.slot), generation: @entity.try(&.generation.to_s)}
    end
  end

  class Session
    # Presence bits distinguish missing values from valid zeroes (e.g.
    # silence, center pan, master bus and the first interned name).
    protected def self.write_audio_voice(io, sample)
      mask = 0_u8
      mask |= 1_u8 if sample.cue
      mask |= 2_u8 if sample.mixer
      mask |= 4_u8 if sample.voice
      mask |= 8_u8 if sample.bus
      mask |= 16_u8 if sample.gain
      mask |= 32_u8 if sample.pan
      mask |= 64_u8 if sample.entity
      mask |= 128_u8 if sample.name
      put(io, sample.frame, sample.state.value, sample.kind.value, mask)
      sample.cue.try { |value| put(io, value) }
      sample.mixer.try { |value| put(io, value) }
      sample.voice.try { |value| put(io, value) }
      sample.bus.try { |value| put(io, value) }
      sample.gain.try { |value| put(io, value) }
      sample.pan.try { |value| put(io, value) }
      sample.entity.try { |handle| put(io, handle.world_id, handle.slot, handle.generation) }
      sample.name.try { |value| put(io, value) }
    end

    private def self.read_audio_voice(io) : AudioVoiceSample
      frame = read_u32(io)
      state = AudioVoiceState.from_value?(read_u8(io)) || raise FormatError.new("Unknown audio voice state")
      kind = AudioVoiceKind.from_value?(read_u8(io)) || raise FormatError.new("Unknown audio voice kind")
      mask = read_u8(io)
      cue = read_u64(io) if mask.bit(0) == 1
      mixer = read_u64(io) if mask.bit(1) == 1
      voice = read_u64(io) if mask.bit(2) == 1
      bus = read_i32(io) if mask.bit(3) == 1
      gain = read_f32(io) if mask.bit(4) == 1
      pan = read_f32(io) if mask.bit(5) == 1
      entity = EntityHandle.new(read_u64(io), read_i32(io), read_u64(io)) if mask.bit(6) == 1
      name = read_u16(io) if mask.bit(7) == 1
      AudioVoiceSample.new(frame, state, cue, mixer, voice, bus, kind, gain, pan, entity, name)
    end
  end
end
