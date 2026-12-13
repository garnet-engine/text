require "spec"
require "../src/garnet-text"

private class MsdfTestFont < Garnet::Text::Font
  def metrics : Garnet::Text::Metrics
    Garnet::Text::Metrics.new(0.8_f32, 0.2_f32, 0.1_f32)
  end

  def glyph_path(id : UInt32) : Garnet::Vector::Path
    case id
    when 1_u32
      # Solid square [0.1, -0.7] .. [0.9, 0.1]
      Garnet::Vector::Path.rect(0.1, -0.7, 0.8, 0.8)
    when 2_u32
      # Hollow square ("O") with intentionally same-winding inner hole to verify winding normalization.
      Garnet::Vector::Path.build do |builder|
        builder.rect(0.1, -0.7, 0.8, 0.8)
        builder.rect(0.3, -0.5, 0.4, 0.4)
      end
    when 3_u32
      # Concave "L" shape
      Garnet::Vector::Path.build do |builder|
        builder.move_to(0.1, -0.7)
        builder.line_to(0.35, -0.7)
        builder.line_to(0.35, -0.15)
        builder.line_to(0.85, -0.15)
        builder.line_to(0.85, 0.1)
        builder.line_to(0.1, 0.1)
        builder.close
      end
    when 4_u32
      # Smooth circle
      Garnet::Vector::Path.circle(0.5, -0.3, 0.35)
    when 5_u32
      # Overlapping positive contours (like variable-font "P" / "T" / "k"),
      # where the second contour's first vertex starts inside the first contour.
      Garnet::Vector::Path.build do |builder|
        # Vertical stem [0.1, -0.7] .. [0.35, 0.1]
        builder.rect(0.1, -0.7, 0.25, 0.8)
        # Horizontal bar [0.2, -0.55] .. [0.85, -0.3] — starts at (0.2, -0.55) INSIDE the stem!
        builder.rect(0.2, -0.55, 0.65, 0.25)
      end
    when 6_u32
      # Single self-intersecting contour (like variable-font "e" / "a"):
      # outer frame whose horizontal crossbar loops back across the left stem.
      Garnet::Vector::Path.build do |builder|
        builder.move_to(0.1, 0.1)
        builder.line_to(0.1, -0.7)
        builder.line_to(0.85, -0.7)
        builder.line_to(0.85, -0.2)
        # Crossbar extends left into the stem, loops up, then returns to form an upper counter.
        builder.line_to(0.2, -0.2)
        builder.line_to(0.2, -0.4)
        builder.line_to(0.65, -0.4)
        builder.line_to(0.65, -0.55)
        builder.line_to(0.3, -0.55)
        builder.line_to(0.3, -0.1)
        builder.line_to(0.85, -0.1)
        builder.line_to(0.85, 0.1)
        builder.close
      end
    else
      # Whitespace / empty glyph
      Garnet::Vector::Path.build { }
    end
  end

  def shape(text : String, size : Float32, direction : Garnet::Text::Direction = Garnet::Text::Direction::LTR,
            script : String? = nil, language : String = "und",
            features : Enumerable(String) = [] of String) : Garnet::Text::GlyphRun
    glyphs = [] of Garnet::Text::Glyph
    cursor = 0_f32
    text.each_char_with_index do |char, byte_idx|
      id = case char
           when 'S' then 1_u32
           when 'O' then 2_u32
           when 'L' then 3_u32
           when 'C' then 4_u32
           else          0_u32
           end
      adv = size * 0.9_f32
      glyphs << Garnet::Text::Glyph.new(id, byte_idx, byte_idx + 1, cursor, 0_f32, adv, 0_f32)
      cursor += adv
    end
    Garnet::Text::GlyphRun.new(self, text, size, glyphs, direction)
  end
end

private def median_u8(r : UInt8, g : UInt8, b : UInt8) : UInt8
  { {r, g}.min, { {r, g}.max, b }.min }.max
end

private def sample_atlas(image : Garnet::Graphics::Image, x : Int32, y : Int32) : Tuple(UInt8, UInt8, UInt8, UInt8)
  off = y * image.row_stride + x * 4
  {image.pixels[off], image.pixels[off + 1], image.pixels[off + 2], image.pixels[off + 3]}
end

describe Garnet::Text::MsdfAtlas do
  it "bakes MTSDF solid, hollow, concave, and smooth glyphs with sharp corner reconstruction" do
    font = MsdfTestFont.new
    atlas = Garnet::Text::MsdfAtlas.new(font, glyph_size: 32, px_range: 4_f32, atlas_width: 256, atlas_height: 256)

    # Whitespace glyph produces nil metric
    atlas.glyph(0_u32).should be_nil

    sq = atlas.glyph(1_u32) || raise "expected square metric"
    hollow = atlas.glyph(2_u32) || raise "expected hollow metric"
    lshape = atlas.glyph(3_u32) || raise "expected L metric"
    circle = atlas.glyph(4_u32) || raise "expected circle metric"
    atlas.glyph_count.should eq(4)

    img = atlas.image

    # Square center should be strongly inside (> 200 in both MSDF median and true SDF alpha),
    # while outer margin corner should be strongly outside (< 60).
    sr, sg, sb, sa = sample_atlas(img, sq.x + sq.width // 2, sq.y + sq.height // 2)
    median_u8(sr, sg, sb).should be > 220
    sa.should be > 220

    or, og, ob, oa = sample_atlas(img, sq.x, sq.y)
    median_u8(or, og, ob).should be < 70
    oa.should be < 70

    # Hollow "O": center of the hole must be OUTSIDE (< 80), while the left vertical bar is INSIDE (> 190).
    hr, hg, hb, ha = sample_atlas(img, hollow.x + hollow.width // 2, hollow.y + hollow.height // 2)
    median_u8(hr, hg, hb).should be < 80
    ha.should be < 80

    ring_x = hollow.x + (hollow.width * 0.22).to_i
    ring_y = hollow.y + hollow.height // 2
    rr, rg, rb, ra = sample_atlas(img, ring_x, ring_y)
    median_u8(rr, rg, rb).should be > 190
    ra.should be > 190

    # Concave "L": top-right cutout must be OUTSIDE (< 80), bottom-left stem must be INSIDE (> 190).
    cut_r, cut_g, cut_b, cut_a = sample_atlas(img, lshape.x + (lshape.width * 0.72).to_i, lshape.y + (lshape.height * 0.28).to_i)
    median_u8(cut_r, cut_g, cut_b).should be < 80
    cut_a.should be < 80

    stem_r, stem_g, stem_b, stem_a = sample_atlas(img, lshape.x + (lshape.width * 0.25).to_i, lshape.y + (lshape.height * 0.75).to_i)
    median_u8(stem_r, stem_g, stem_b).should be > 190
    stem_a.should be > 190

    # Smooth circle center is inside.
    cr, cg, cb, ca = sample_atlas(img, circle.x + circle.width // 2, circle.y + circle.height // 2)
    median_u8(cr, cg, cb).should be > 220
    ca.should be > 220
  end

  it "batches an entire GlyphRun into a single MsdfTextEffect draw call and grows the atlas automatically" do
    font = MsdfTestFont.new
    # Start tiny (64x64) so packing 4 glyphs triggers automatic atlas growth.
    atlas = Garnet::Text::MsdfAtlas.new(font, glyph_size: 32, px_range: 4_f32, atlas_width: 64, atlas_height: 64)
    run = font.shape("S O L C", 48_f32)

    draw = atlas.draw(
      run,
      Garnet::Color::WHITE,
      outline_width: 0.1_f32,
      outline_color: Garnet::Color::BLACK,
      shadow_offset: Garnet::Math::Vec2.new(0.01_f32, 0.01_f32),
      shadow_color: Garnet::Color.new(0_f32, 0_f32, 0_f32, 0.5_f32)
    ) || raise "expected draw"

    # 4 visible glyphs (3 spaces skipped) -> 16 vertices, 24 indices in ONE draw!
    draw.mesh.vertex_count.should eq(16)
    draw.mesh.index_count.should eq(24)
    draw.material.sampler.filter.should eq(Garnet::Graphics::Filter::Linear)
    effect = draw.material.effect.as(Garnet::Graphics::MsdfTextEffect)
    effect.px_range.should eq(4_f32)
    effect.mode.should eq(Garnet::Graphics::MsdfMode::Mtsdf)
    effect.outline_width.should be_close(0.1_f32, 1e-6_f32)

    # Atlas grew automatically to fit all 4 cells cleanly while preserving glyph data.
    (atlas.atlas_width > 64 || atlas.atlas_height > 64).should be_true
    sq = atlas.glyph(1_u32) || raise "missing square"
    img = atlas.image
    sr, sg, sb, sa = sample_atlas(img, sq.x + sq.width // 2, sq.y + sq.height // 2)
    median_u8(sr, sg, sb).should be > 220
    sa.should be > 220

    # Drawing helper and polymorphic Graphics::Primitive dispatch work cleanly.
    drawing = run.msdf_drawing(atlas, Garnet::Color::WHITE)
    drawing.size.should eq(1)
    prim : Garnet::Graphics::Primitive = run.msdf_primitive(atlas, Garnet::Color::WHITE)
    collected = [] of Garnet::Graphics::Draw
    prim.each_draw { |item| collected << item }
    collected.size.should eq(1)
    collected.first.mesh.vertex_count.should eq(16)
  end

  it "resolves overlapping and self-intersecting variable-font contours without MSDF artifacts" do
    font = MsdfTestFont.new
    atlas = Garnet::Text::MsdfAtlas.new(font, glyph_size: 48, px_range: 4_f32, atlas_width: 256, atlas_height: 256)

    overlap = atlas.glyph(5_u32) || raise "expected overlapping glyph metric"
    self_x = atlas.glyph(6_u32) || raise "expected self-intersecting glyph metric"
    img = atlas.image

    # Helper: convert glyph-em coordinate (gx, gy) into atlas pixel coordinate.
    sample_em = ->(metric : Garnet::Text::MsdfAtlas::GlyphMetric, gx : Float64, gy : Float64) do
      u = (gx - metric.plane_left) / (metric.plane_right - metric.plane_left)
      v = (gy - metric.plane_top) / (metric.plane_bottom - metric.plane_top)
      px = (metric.x + (u * metric.width).floor.to_i).clamp(metric.x, metric.x + metric.width - 1)
      py = (metric.y + (v * metric.height).floor.to_i).clamp(metric.y, metric.y + metric.height - 1)
      r, g, b, a = sample_atlas(img, px, py)
      {median_u8(r, g, b), a}
    end

    # Glyph 5 (overlapping stem + bar):
    # - Inside overlap intersection (0.27, -0.42): solid INSIDE (no buried seam!)
    med, a = sample_em.call(overlap, 0.27, -0.42)
    med.should be > 190
    a.should be > 190

    # - Inside non-overlapping stem bottom (0.22, -0.05): solid INSIDE
    med, a = sample_em.call(overlap, 0.22, -0.05)
    med.should be > 190
    a.should be > 190

    # - Inside non-overlapping horizontal bar right (0.65, -0.42): solid INSIDE (must NOT invert!)
    med, a = sample_em.call(overlap, 0.65, -0.42)
    med.should be > 190
    a.should be > 190

    # - Exterior bottom-right (0.65, -0.05): solid OUTSIDE (no stray white triangle!)
    med, a = sample_em.call(overlap, 0.65, -0.05)
    med.should be < 70
    a.should be < 70

    # - Exterior top-right (0.65, -0.65): solid OUTSIDE
    med, a = sample_em.call(overlap, 0.65, -0.65)
    med.should be < 70
    a.should be < 70

    # Glyph 6 (single self-intersecting contour):
    # - Inside overlap where crossbar crosses left stem (0.25, -0.30): solid INSIDE
    med, a = sample_em.call(self_x, 0.25, -0.30)
    med.should be > 190
    a.should be > 190

    # - Inside upper counter hole (0.48, -0.48): solid OUTSIDE
    med, a = sample_em.call(self_x, 0.48, -0.48)
    med.should be < 80
    a.should be < 80

    # - Inside lower cutout (0.60, -0.15): solid OUTSIDE
    med, a = sample_em.call(self_x, 0.60, -0.15)
    med.should be < 80
    a.should be < 80

    # - Inside bottom bar (0.55, 0.0): solid INSIDE
    med, a = sample_em.call(self_x, 0.55, 0.0)
    med.should be > 190
    a.should be > 190
  end

  it "reuses a single persistent StreamingTexture and caches MsdfRunPrimitive meshes across draws" do
    font = MsdfTestFont.new
    atlas = Garnet::Text::MsdfAtlas.new(font, glyph_size: 24, px_range: 4_f32, atlas_width: 256, atlas_height: 256)

    atlas.glyph(1_u32)
    tex1 = atlas.texture
    atlas.glyph(2_u32)
    tex2 = atlas.texture
    tex2.resource.should be(tex1.resource)

    run = font.shape("S O", 24_f32)
    prim = run.msdf_primitive(atlas, Garnet::Color::WHITE)
    draws = [] of Garnet::Graphics::Draw
    2.times { prim.each_draw { |draw| draws << draw } }
    draws.size.should eq(2)
    draws[1].mesh.positions.should be(draws[0].mesh.positions)
  end
end
