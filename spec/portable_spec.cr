require "spec"
require "garnet-runtime"

describe Garnet::Runtime do
  it "advances the supplied world from an active host" do
    world = Garnet::World.new
    frames = 0
    world.schedule.add(:update) { |_, _| frames += 1 }
    runtime = Garnet::Runtime.new(world)
    runtime.handle(:resume)
    runtime.handle(:surface_available)
    runtime.frame.should be_true
    frames.should eq(1)
  end
end
