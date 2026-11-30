require "spec"
require "../src/garnet-text"

class TestTextFont < Garnet::Text::Font
  def metrics : Garnet::Text::Metrics
    Garnet::Text::Metrics.new(0.8_f32, 0.2_f32, 0.1_f32)
  end

  def glyph_path(id : UInt32) : Garnet::Vector::Path
    Garnet::Vector::Path.rect(0, -0.8, 0.5, 1)
  end

  def shape(text : String, size : Float32, direction : Garnet::Text::Direction = Garnet::Text::Direction::LTR, script : String? = nil, language : String = "und", features : Enumerable(String) = [] of String) : Garnet::Text::GlyphRun
    glyphs = [] of Garnet::Text::Glyph
    byte = 0
    text.each_char do |char|
      last = byte + char.bytesize
      glyphs << Garnet::Text::Glyph.new(1_u32, byte, last, glyphs.size*size/2, 0_f32, size/2, 0_f32)
      byte = last
    end
    Garnet::Text::GlyphRun.new(self, text, size, glyphs, direction)
  end
end

it "keeps glyph data immutable and maps ligatures to complete source clusters" do
  glyphs = [Garnet::Text::Glyph.new(1_u32, 0, 3, 0_f32, 0_f32, 15_f32, 0_f32)]
  run = Garnet::Text::GlyphRun.new(TestTextFont.new, "ffi", 20_f32, glyphs)
  glyphs.clear
  run.glyphs.size.should eq(1)
  run.glyphs.clear
  run.glyphs.size.should eq(1)
  run.hit_test(7_f32, 0_f32).not_nil!.byte_end.should eq(3)
  run.advance_x.should eq(15)
  run.bounds.not_nil![1].should be_close(-16, 0.0001)
  drawing = run.drawing(Garnet::Color::WHITE)
  drawing.size.should eq(1)
end

it "uses run-local coordinates for paints spanning several glyphs" do
  glyphs = [Garnet::Text::Glyph.new(1_u32, 0, 1, 10_f32, 20_f32, 15_f32, 0_f32)]
  run = Garnet::Text::GlyphRun.new(TestTextFont.new, "A", 20_f32, glyphs)
  gradient = Garnet::Graphics::LinearGradient.new(0, 0, 40, 0, [Garnet::Graphics::GradientStop.new(0, Garnet::Color::BLACK), Garnet::Graphics::GradientStop.new(1, Garnet::Color::WHITE)])
  draw = nil.as(Garnet::Graphics::Draw?)
  run.primitive(gradient).each_draw { |value| draw = value }
  positions = draw.not_nil!.mesh.positions.to_a
  positions.each_slice(2).map(&.first).min.should be_close(10, 0.0001)
  positions.each_slice(2).map(&.last).min.should be_close(4, 0.0001)
end

it "rejects cluster ranges which split a UTF-8 codepoint" do
  glyph = Garnet::Text::Glyph.new(1_u32, 1, 2, 0_f32, 0_f32, 1_f32, 0_f32)
  expect_raises(ArgumentError) { Garnet::Text::GlyphRun.new(TestTextFont.new, "é", 12_f32, [glyph]) }
  empty = Garnet::Text::GlyphRun.new(TestTextFont.new, "", 12_f32, [] of Garnet::Text::Glyph)
  empty.hit_test(0_f32, 0_f32).should be_nil
end

it "accumulates long-run advances without per-glyph Float32 rounding drift" do
  glyphs = Array(Garnet::Text::Glyph).new(10_000) { Garnet::Text::Glyph.new(1_u32, 0, 1, 0_f32, 0_f32, 0.1_f32, 0_f32) }
  run = Garnet::Text::GlyphRun.new(TestTextFont.new, "A", 12_f32, glyphs)
  run.advance_x.should be_close(1000_f32, 0.001)
end

it "roots text errors in Garnet::Error" do
  Garnet::Text::Error.new.should be_a(Garnet::Error)
end
