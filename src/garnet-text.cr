require "garnet-vector"

module Garnet::Text
  # Base class for errors specific to `garnet-text` and its providers.
  #
  # Invalid text, sizes or glyph runs raise `ArgumentError`, and a provider
  # that cannot shape raises `NotImplementedError` from `Font#shape`.
  class Error < Garnet::Error
  end

  enum Direction
    LTR
    RTL
    TTB
    BTT
  end

  # Em-normalized metrics; ascender and descender are positive distances.
  record Metrics, ascender : Float32, descender : Float32, line_gap : Float32 do
    def line_height(size : Number) : Float32
      (ascender + descender + line_gap)*size.to_f32
    end
  end

  # Font providers produce em-normalized paths with positive Y down.
  abstract class Font
    abstract def metrics : Metrics
    abstract def glyph_path(id : UInt32) : Vector::Path

    def supports?(char : Char) : Bool
      true
    end

    def script(char : Char) : String?
      nil
    end

    # Shapes *text* at *size* into positioned glyphs.
    #
    # Override this method in a shaping provider. The base implementation raises
    # `NotImplementedError`.
    def shape(text : String, size : Float32, direction : Direction = Direction::LTR, script : String? = nil, language : String = "und", features : Enumerable(String) = [] of String) : GlyphRun
      raise NotImplementedError.new("Font provider does not implement shaping")
    end
  end

  record Cluster, byte_start : Int32, byte_end : Int32
  record Glyph, id : UInt32, byte_start : Int32, byte_end : Int32,
    x : Float32, y : Float32, advance_x : Float32, advance_y : Float32

  class GlyphRun
    getter font : Font, text : String, size : Float32, direction : Direction
    @glyphs : Array(Glyph)
    @paths : Hash(UInt32, Vector::Path)

    def initialize(@font, @text, @size, glyphs : Enumerable(Glyph), @direction = Direction::LTR)
      raise ArgumentError.new("Invalid text or font size") unless text.valid_encoding? && size.finite? && 0 < size <= 4096
      @glyphs = glyphs.to_a.dup
      raise ArgumentError.new("Glyph run limit exceeded") if @glyphs.size > 262_144 || text.bytesize > 65_536
      @glyphs.each do |glyph|
        raise ArgumentError.new("Invalid glyph placement") unless {glyph.x, glyph.y, glyph.advance_x, glyph.advance_y}.all?(&.finite?)
        a, b = glyph.byte_start, glyph.byte_end
        raise ArgumentError.new("Invalid UTF-8 cluster range") unless 0 <= a < b <= text.bytesize && boundary?(a) && boundary?(b)
      end
      raise ArgumentError.new("Glyph advance range exceeded") unless @glyphs.sum(&.advance_x.to_f64).to_f32.finite? && @glyphs.sum(&.advance_y.to_f64).to_f32.finite?
      @paths = {} of UInt32 => Vector::Path
      @glyphs.each { |glyph| @paths[glyph.id] ||= font.glyph_path(glyph.id) }
    end

    private def boundary?(offset)
      offset == text.bytesize || text.byte_at(offset) & 0xc0 != 0x80
    end

    def glyphs : Array(Glyph)
      @glyphs.dup
    end

    def advance_x : Float32
      @glyphs.sum(&.advance_x.to_f64).to_f32
    end

    def advance_y : Float32
      @glyphs.sum(&.advance_y.to_f64).to_f32
    end

    # Nearest visual glyph advance, returning the entire logical UTF-8 cluster.
    # This deliberately does not invent caret positions inside ligatures.
    def hit_test(x : Float32, y : Float32) : Cluster?
      raise ArgumentError.new("Hit position must be finite") unless x.finite? && y.finite?
      nearest = @glyphs.min_by? do |g|
        dx, dy = x.to_f64 - g.x, y.to_f64 - g.y
        ax, ay = g.advance_x.to_f64, g.advance_y.to_f64
        length = ax*ax + ay*ay
        t = length > 0 ? ((dx*ax + dy*ay)/length).clamp(0.0, 1.0) : 0.0
        (dx - t*ax)**2 + (dy - t*ay)**2
      end
      nearest.try { |g| Cluster.new(g.byte_start, g.byte_end) }
    end

    def bounds : Tuple(Float64, Float64, Float64, Float64)?
      result = nil.as(Tuple(Float64, Float64, Float64, Float64)?)
      @glyphs.each do |g|
        matrix = Math::Mat4.identity.translate(g.x, g.y).scale(size, size)
        if box = @paths[g.id].bounds(matrix)
          result = if previous = result
                     { {previous[0], box[0]}.min, {previous[1], box[1]}.min, {previous[2], box[2]}.max, {previous[3], box[3]}.max }
                   else
                     box
                   end
        end
      end
      result
    end

    def primitive(paint : Garnet::Color | Graphics::Gradient | Graphics::ImagePattern = Garnet::Color::WHITE) : Graphics::Primitive
      RunPrimitive.new(self, paint)
    end

    def drawing(paint : Garnet::Color | Graphics::Gradient | Graphics::ImagePattern = Garnet::Color::WHITE) : Graphics::Drawing
      Graphics::Drawing.record { |r| r.draw(primitive(paint)) }
    end

    @placed = {} of Tuple(Garnet::Color | Graphics::Gradient | Graphics::ImagePattern, Int32) => Array(Graphics::Draw)

    # Positioned glyph draws are cached per paint and tolerance bucket, so a
    # retained run reuses the same meshes every frame.
    protected def each_draw(paint, tolerance : Float64, &block : Graphics::Draw ->)
      key = {paint, ::Math.log2(tolerance).floor.to_i.clamp(-30, 30)}
      unless draws = @placed[key]?
        @placed.clear if @placed.size >= 8
        draws = [] of Graphics::Draw
        place(paint, tolerance) { |draw| draws << draw }
        @placed[key] = draws
      end
      draws.each { |draw| block.call(draw) }
    end

    private def place(paint, tolerance : Float64, &block : Graphics::Draw ->)
      positions = [] of Float32
      indices = [] of UInt32
      material : Graphics::Material? = nil
      @glyphs.each do |glyph|
        Vector::Shape.new(@paths[glyph.id], paint).each_draw(tolerance / size) do |draw|
          material ||= draw.material
          base = (positions.size // 2).to_u32
          glyph_positions = draw.mesh.positions.to_a
          idx = 0
          while idx + 1 < glyph_positions.size
            positions << glyph_positions[idx] * size + glyph.x
            positions << glyph_positions[idx + 1] * size + glyph.y
            idx += 2
          end
          draw.mesh.indices.to_a.each { |vertex_index| indices << (base + vertex_index) }
        end
      end
      mat = material
      return if indices.empty? || mat.nil?
      mesh = Graphics::Mesh.new(
        Graphics::Stream(Float32).new(positions),
        Graphics::Stream(Float32).new(Array(Float32).new(positions.size, 0_f32)),
        Graphics::Stream(UInt32).new(indices))
      block.call(Graphics::Draw.new(mesh, mat))
    end

    private class RunPrimitive < Graphics::Primitive
      def initialize(@run : GlyphRun, @paint : Garnet::Color | Graphics::Gradient | Graphics::ImagePattern)
      end

      def each_draw(&block : Graphics::Draw ->)
        each_draw(0.1, &block)
      end

      def each_draw(tolerance : Float64, &block : Graphics::Draw ->)
        @run.each_draw(@paint, tolerance, &block)
      end
    end
  end
end

require "./garnet-text/msdf_atlas"
