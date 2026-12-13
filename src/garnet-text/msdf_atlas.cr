module Garnet::Text
  # Pure-Crystal Multi-channel + True Signed Distance Field (MSDF / MTSDF / SDF)
  # glyph generator and dynamic shelf-packed atlas.
  #
  # Generates resolution-independent RGBA8 glyph atlases from any `Font`
  # provider's `Vector::Path` outlines (`HarfBuzzFont`, `SystemFont`, or custom
  # fonts) with zero native dependencies:
  # - `R`, `G`, `B`: edge-colored multi-channel signed pseudo-distance fields
  #   whose `median(r, g, b)` preserves razor-sharp corners at any zoom scale.
  # - `A`: exact true signed distance field (with non-zero winding sign) for
  #   smooth outer outlines, glow, and drop shadows (`Graphics::MsdfMode::Mtsdf`).
  class MsdfAtlas
    # Em-normalized glyph placement and atlas pixel rect for one baked glyph.
    record GlyphMetric,
      id : UInt32,
      x : Int32,
      y : Int32,
      width : Int32,
      height : Int32,
      plane_left : Float32,
      plane_top : Float32,
      plane_right : Float32,
      plane_bottom : Float32

    private struct ColoredSegment
      getter ax : Float64, ay : Float64, bx : Float64, by : Float64
      getter dx : Float64, dy : Float64, length : Float64
      getter color : UInt8

      def initialize(@ax : Float64, @ay : Float64, @bx : Float64, @by : Float64,
                     @dx : Float64, @dy : Float64, @length : Float64, @color : UInt8)
      end
    end

    private struct ChannelState
      property dist : Float64 = Float64::INFINITY
      property ortho : Float64 = -1.0
      property pseudo : Float64 = -Float64::INFINITY

      def update(dist : Float64, ortho : Float64, pseudo : Float64) : Nil
        if dist < @dist - 1e-9 || ((dist - @dist).abs <= 1e-9 && ortho > @ortho)
          @dist = dist
          @ortho = ortho
          @pseudo = pseudo
        end
      end
    end

    # RGB edge color bitmasks (bit 0 = R, bit 1 = G, bit 2 = B).
    private COLOR_CYAN    = 6_u8 # G | B
    private COLOR_MAGENTA = 5_u8 # R | B
    private COLOR_YELLOW  = 3_u8 # R | G
    private COLOR_WHITE   = 7_u8 # R | G | B

    getter font : Font
    getter glyph_size : Int32
    getter px_range : Float32
    getter padding : Int32
    getter atlas_width : Int32
    getter atlas_height : Int32
    getter mode : Graphics::MsdfMode
    getter corner_angle : Float64

    @pixels : Bytes
    @metrics = {} of UInt32 => GlyphMetric?
    @shelf_x = 0
    @shelf_y = 0
    @shelf_height = 0
    @stream : Graphics::StreamingTexture? = nil
    @dirty = true
    getter atlas_generation : UInt64 = 0_u64

    protected def dirty? : Bool
      @dirty
    end

    def initialize(
      @font : Font,
      *,
      @glyph_size : Int32 = 32,
      px_range : Number = 4_f32,
      @atlas_width : Int32 = 512,
      @atlas_height : Int32 = 512,
      @padding : Int32 = 2,
      @mode : Graphics::MsdfMode = Graphics::MsdfMode::Mtsdf,
      corner_angle : Float64 = 30.0 * ::Math::PI / 180.0,
    )
      raise ArgumentError.new("MsdfAtlas glyph_size must be in 8..256") unless 8 <= @glyph_size <= 256
      @px_range = px_range.to_f32
      raise ArgumentError.new("MsdfAtlas px_range must be positive") unless @px_range.finite? && @px_range > 0_f32
      raise ArgumentError.new("MsdfAtlas dimensions must be in 32..4096") unless 32 <= @atlas_width <= 4096 && 32 <= @atlas_height <= 4096
      raise ArgumentError.new("MsdfAtlas padding must be nonnegative") unless @padding >= 0
      @corner_angle = corner_angle
      @pixels = Bytes.new(@atlas_width * @atlas_height * 4, 0_u8)
    end

    # Number of non-empty glyphs currently packed in the atlas.
    def glyph_count : Int32
      @metrics.each_value.count { |metric| !metric.nil? }
    end

    # Returns the cached `GlyphMetric` for glyph *id*, baking and packing it on
    # first request. Returns `nil` for whitespace or empty-outline glyphs.
    def glyph(id : UInt32) : GlyphMetric?
      return @metrics[id] if @metrics.has_key?(id)
      metric = bake_and_pack(id, @font.glyph_path(id))
      @metrics[id] = metric
      metric
    end

    # Pre-bakes all glyphs in *run*.
    def preload(run : GlyphRun) : self
      run.glyphs.each { |item| glyph(item.id) }
      self
    end

    # Pre-bakes an explicit collection of glyph IDs.
    def preload_ids(ids : Enumerable(UInt32)) : self
      ids.each { |id| glyph(id) }
      self
    end

    # CPU snapshot of the packed RGBA8 MTSDF atlas image.
    def image : Graphics::Image
      Graphics::Image.new(@atlas_width, @atlas_height, @pixels.dup, color_space: Graphics::ColorSpace::Linear)
    end

    # GPU texture for this atlas, backed by a single persistent `StreamingTexture`
    # updated in place when new glyphs are packed so cached drawings never pin
    # stale full-atlas copies in RAM or VRAM.
    def texture : Graphics::Texture
      stream = @stream
      if stream.nil? || stream.width != @atlas_width || stream.height != @atlas_height
        stream = Graphics::StreamingTexture.new(@atlas_width, @atlas_height, color_space: Graphics::ColorSpace::Linear)
        @stream = stream
        @dirty = true
      end
      if @dirty
        stream.update(@pixels)
        @dirty = false
      end
      stream.texture
    end

    # Builds a single batched `Graphics::Draw` for all visible glyphs in *run*
    # using `Graphics::MsdfTextEffect`, or `nil` when *run* has no visible glyphs.
    def draw(
      run : GlyphRun,
      color : Garnet::Color = Garnet::Color::WHITE,
      *,
      outline_width : Number = 0_f32,
      outline_color : Garnet::Color = Garnet::Color::TRANSPARENT,
      shadow_offset : Math::Vec2 = Math::Vec2.zero,
      shadow_color : Garnet::Color = Garnet::Color::TRANSPARENT,
      shadow_softness : Number = 0.5_f32,
    ) : Graphics::Draw?
      glyphs = run.glyphs
      return if glyphs.empty?

      # Bake all glyphs first so atlas dimensions stabilize before computing UVs.
      metrics = glyphs.map { |item| {item, glyph(item.id)} }
      visible = metrics.count { |entry| !entry[1].nil? }
      return if visible == 0

      positions = Array(Float32).new(visible * 8)
      uvs = Array(Float32).new(visible * 8)
      indices = Array(UInt32).new(visible * 6)
      inv_w = 1_f32 / @atlas_width.to_f32
      inv_h = 1_f32 / @atlas_height.to_f32
      size = run.size
      vertex_base = 0_u32

      metrics.each do |entry|
        g, metric = entry
        next unless metric

        x0 = g.x + metric.plane_left * size
        y0 = g.y + metric.plane_top * size
        x1 = g.x + metric.plane_right * size
        y1 = g.y + metric.plane_bottom * size

        u0 = metric.x.to_f32 * inv_w
        v0 = metric.y.to_f32 * inv_h
        u1 = (metric.x + metric.width).to_f32 * inv_w
        v1 = (metric.y + metric.height).to_f32 * inv_h

        positions << x0 << y0 << x1 << y0 << x1 << y1 << x0 << y1
        uvs << u0 << v0 << u1 << v0 << u1 << v1 << u0 << v1
        indices << vertex_base << (vertex_base + 1) << (vertex_base + 2)
        indices << vertex_base << (vertex_base + 2) << (vertex_base + 3)
        vertex_base += 4_u32
      end

      mesh = Graphics::Mesh.new(
        Graphics::Stream(Float32).new(positions),
        Graphics::Stream(Float32).new(uvs),
        Graphics::Stream(UInt32).new(indices)
      )
      effect = Graphics::MsdfTextEffect.new(
        @px_range,
        mode: @mode,
        outline_width: outline_width,
        outline_color: outline_color,
        shadow_offset: shadow_offset,
        shadow_color: shadow_color,
        shadow_softness: shadow_softness
      )
      material = Graphics::Material.new(
        Graphics::TextureRegion.new(texture),
        Graphics::Sampler.new(Graphics::Filter::Linear),
        tint: color,
        effect: effect
      )
      Graphics::Draw.new(mesh, material, transient: true)
    end

    # Returns a `Graphics::Primitive` rendering *run* through this MSDF atlas.
    def primitive(
      run : GlyphRun,
      color : Garnet::Color = Garnet::Color::WHITE,
      *,
      outline_width : Number = 0_f32,
      outline_color : Garnet::Color = Garnet::Color::TRANSPARENT,
      shadow_offset : Math::Vec2 = Math::Vec2.zero,
      shadow_color : Garnet::Color = Garnet::Color::TRANSPARENT,
      shadow_softness : Number = 0.5_f32,
    ) : Graphics::Primitive
      MsdfRunPrimitive.new(self, run, color, outline_width.to_f32, outline_color,
        shadow_offset, shadow_color, shadow_softness.to_f32)
    end

    # Records a `Graphics::Drawing` for *run* using this MSDF atlas.
    def drawing(
      run : GlyphRun,
      color : Garnet::Color = Garnet::Color::WHITE,
      *,
      outline_width : Number = 0_f32,
      outline_color : Garnet::Color = Garnet::Color::TRANSPARENT,
      shadow_offset : Math::Vec2 = Math::Vec2.zero,
      shadow_color : Garnet::Color = Garnet::Color::TRANSPARENT,
      shadow_softness : Number = 0.5_f32,
    ) : Graphics::Drawing
      Graphics::Drawing.record do |rec|
        rec.draw(primitive(run, color, outline_width: outline_width, outline_color: outline_color,
          shadow_offset: shadow_offset, shadow_color: shadow_color, shadow_softness: shadow_softness))
      end
    end

    private class MsdfRunPrimitive < Graphics::Primitive
      @cached_gen : UInt64 = UInt64::MAX
      @cached_draw : Graphics::Draw? = nil
      @cached_built : Bool = false

      def initialize(
        @atlas : MsdfAtlas,
        @run : GlyphRun,
        @color : Garnet::Color,
        @outline_width : Float32,
        @outline_color : Garnet::Color,
        @shadow_offset : Math::Vec2,
        @shadow_color : Garnet::Color,
        @shadow_softness : Float32,
      )
      end

      def each_draw(&block : Graphics::Draw ->)
        if !@cached_built || @cached_gen != @atlas.atlas_generation
          @cached_draw = @atlas.draw(@run, @color, outline_width: @outline_width, outline_color: @outline_color,
            shadow_offset: @shadow_offset, shadow_color: @shadow_color, shadow_softness: @shadow_softness)
          @cached_gen = @atlas.atlas_generation
          @cached_built = true
        elsif @atlas.dirty?
          # Flush newly baked glyphs from other runs into the shared StreamingTexture.
          @atlas.texture
        end
        if built = @cached_draw
          block.call(built)
        end
      end
    end

    private def bake_and_pack(id : UInt32, path : Vector::Path) : GlyphMetric?
      contours = extract_normalized_contours(path)
      return if contours.empty?

      min_x, min_y, max_x, max_y = contour_bounds(contours)
      return if max_x <= min_x || max_y <= min_y

      scale = @glyph_size.to_f64
      margin_em = (@px_range.to_f64 * 0.5 + @padding.to_f64) / scale
      plane_left = min_x - margin_em
      plane_top = min_y - margin_em
      plane_right = max_x + margin_em
      plane_bottom = max_y + margin_em

      cell_w = ((plane_right - plane_left) * scale).ceil.to_i32.clamp(1, 512)
      cell_h = ((plane_bottom - plane_top) * scale).ceil.to_i32.clamp(1, 512)
      # Snap right/bottom to exact integer pixel extent so texel-to-em scale matches.
      plane_right = plane_left + cell_w.to_f64 / scale
      plane_bottom = plane_top + cell_h.to_f64 / scale

      atlas_x, atlas_y = allocate_rect(cell_w, cell_h)
      segments = build_colored_segments(contours)
      rasterize_cell(atlas_x, atlas_y, cell_w, cell_h, plane_left, plane_top, scale, contours, segments)
      @dirty = true

      GlyphMetric.new(
        id: id,
        x: atlas_x,
        y: atlas_y,
        width: cell_w,
        height: cell_h,
        plane_left: plane_left.to_f32,
        plane_top: plane_top.to_f32,
        plane_right: plane_right.to_f32,
        plane_bottom: plane_bottom.to_f32
      )
    end

    private def extract_normalized_contours(path : Vector::Path) : Array(Array(Vector::Point))
      cleaned = [] of Array(Vector::Point)
      path.contours(0.0025).each do |pts|
        loop_pts = dedupe_contour(pts)
        cleaned << loop_pts if loop_pts.size >= 3 && signed_area(loop_pts).abs > 1e-10
      end
      return cleaned if cleaned.empty?
      if has_contour_intersections?(cleaned)
        resolved = resolve_non_zero_contours(cleaned)
        return resolved unless resolved.empty?
      end
      normalize_winding(cleaned)
    end

    private def dedupe_contour(pts : Array(Vector::Point)) : Array(Vector::Point)
      loop_pts = [] of Vector::Point
      pts.each do |point|
        if loop_pts.empty? || !same_point?(point, loop_pts.last)
          loop_pts << point
        end
      end
      loop_pts.pop if loop_pts.size > 1 && same_point?(loop_pts.last, loop_pts.first)
      loop_pts
    end

    private def same_point?(first : Vector::Point, second : Vector::Point) : Bool
      (first[0] - second[0]).abs <= 1e-7 && (first[1] - second[1]).abs <= 1e-7
    end

    private struct RawEdge
      getter contour : Int32
      getter index : Int32
      getter ax : Float64, ay : Float64, bx : Float64, by : Float64
      getter min_x : Float64, min_y : Float64, max_x : Float64, max_y : Float64

      def initialize(@contour : Int32, @index : Int32, @ax : Float64, @ay : Float64, @bx : Float64, @by : Float64)
        @min_x = @ax < @bx ? @ax : @bx
        @max_x = @ax > @bx ? @ax : @bx
        @min_y = @ay < @by ? @ay : @by
        @max_y = @ay > @by ? @ay : @by
      end
    end

    private struct UniqueSubEdge
      getter u : Int32, v : Int32
      getter ax : Float64, ay : Float64, bx : Float64, by : Float64
      getter mx : Float64, my : Float64, dx : Float64, dy : Float64, length : Float64

      def initialize(@u : Int32, @v : Int32, @ax : Float64, @ay : Float64, @bx : Float64, @by : Float64,
                     @dx : Float64, @dy : Float64, @length : Float64)
        @mx = (@ax + @bx) * 0.5
        @my = (@ay + @by) * 0.5
      end
    end

    private def collect_raw_edges(contours : Array(Array(Vector::Point))) : Array(RawEdge)
      edges = [] of RawEdge
      contours.each_with_index do |contour, contour_index|
        n = contour.size
        n.times do |i|
          a = contour[i]
          b = contour[(i + 1) % n]
          dx = b[0] - a[0]
          dy = b[1] - a[1]
          next if dx * dx + dy * dy <= 1e-18
          edges << RawEdge.new(contour_index, i, a[0], a[1], b[0], b[1])
        end
      end
      edges
    end

    # Detects whether any two non-adjacent segments intersect or overlap
    # (either between different contours or via self-intersection within one contour).
    private def has_contour_intersections?(contours : Array(Array(Vector::Point))) : Bool
      edges = collect_raw_edges(contours)
      counts = contours.map(&.size)
      each_edge_pair(edges) do |i, j|
        first, second = edges[i], edges[j]
        adjacent = first.contour == second.contour && begin
          count = counts[first.contour]
          (first.index + 1) % count == second.index || (second.index + 1) % count == first.index
        end
        return true if intersecting_edges?(first, second, adjacent)
      end
      false
    end

    private def each_edge_pair(edges : Array(RawEdge), & : Int32, Int32 ->) : Nil
      eps = 1e-7
      edges.each_with_index do |first, i|
        ((i + 1)...edges.size).each do |j|
          second = edges[j]
          next if first.max_x < second.min_x - eps || second.max_x < first.min_x - eps ||
                  first.max_y < second.min_y - eps || second.max_y < first.min_y - eps
          yield i, j
        end
      end
    end

    private def on_segment?(position : Float64, eps : Float64) : Bool
      position >= -eps && position <= 1.0 + eps
    end

    private def intersecting_edges?(si : RawEdge, sj : RawEdge, adjacent : Bool) : Bool
      eps = 1e-7
      dix = si.bx - si.ax
      diy = si.by - si.ay
      djx = sj.bx - sj.ax
      djy = sj.by - sj.ay
      denom = dix * djy - diy * djx
      rx = sj.ax - si.ax
      ry = sj.ay - si.ay

      if denom.abs > 1e-12
        return false if adjacent
        t = (rx * djy - ry * djx) / denom
        u = (rx * diy - ry * dix) / denom
        return on_segment?(t, eps) && on_segment?(u, eps)
      end
      collinear_overlap?(si, sj, adjacent, eps)
    end

    private def collinear_overlap?(si : RawEdge, sj : RawEdge, adjacent : Bool, eps : Float64) : Bool
      dix = si.bx - si.ax
      diy = si.by - si.ay
      rx = sj.ax - si.ax
      ry = sj.ay - si.ay
      len_i = ::Math.sqrt(dix * dix + diy * diy)
      return false if len_i <= 1e-12
      perp = (rx * diy - ry * dix).abs / len_i
      return false if perp > 1e-6
      inv_len_sq = 1.0 / (dix * dix + diy * diy)
      t0 = (rx * dix + ry * diy) * inv_len_sq
      t1 = ((sj.bx - si.ax) * dix + (sj.by - si.ay) * diy) * inv_len_sq
      lo = t0 < t1 ? t0 : t1
      hi = t0 > t1 ? t0 : t1
      if adjacent
        ({hi, 1.0}.min - {lo, 0.0}.max) > 1e-6
      else
        hi >= -eps && lo <= 1.0 + eps
      end
    end

    private def add_split(splits : Array(Float64), value : Float64, eps : Float64) : Nil
      splits << value if value > eps && value < 1.0 - eps
    end

    private def split_edge_pair(si : RawEdge, sj : RawEdge, first : Array(Float64), second : Array(Float64)) : Nil
      eps = 1e-7
      dix = si.bx - si.ax
      diy = si.by - si.ay
      len_i_sq = dix * dix + diy * diy
      len_i = ::Math.sqrt(len_i_sq)
      djx = sj.bx - sj.ax
      djy = sj.by - sj.ay
      denom = dix * djy - diy * djx
      rx = sj.ax - si.ax
      ry = sj.ay - si.ay

      if denom.abs > 1e-12
        t = (rx * djy - ry * djx) / denom
        u = (rx * diy - ry * dix) / denom
        if on_segment?(t, eps) && on_segment?(u, eps)
          tc = t.clamp(0.0, 1.0)
          uc = u.clamp(0.0, 1.0)
          add_split(first, tc, eps)
          add_split(second, uc, eps)
        end
      elsif len_i > 1e-12
        perp = (rx * diy - ry * dix).abs / len_i
        return if perp > 1e-6
        t0 = (rx * dix + ry * diy) / len_i_sq
        t1 = ((sj.bx - si.ax) * dix + (sj.by - si.ay) * diy) / len_i_sq
        add_split(first, t0, eps)
        add_split(first, t1, eps)
        len_j_sq = djx * djx + djy * djy
        if len_j_sq > 1e-18
          u0 = ((si.ax - sj.ax) * djx + (si.ay - sj.ay) * djy) / len_j_sq
          u1 = ((si.bx - sj.ax) * djx + (si.by - sj.ay) * djy) / len_j_sq
          add_split(second, u0, eps)
          add_split(second, u1, eps)
        end
      end
    end

    # Resolves overlapping and self-intersecting contours (common in variable fonts
    # such as Apple SF Pro) under the non-zero winding rule into clean, simple,
    # non-overlapping contours oriented with interior on the +cross (left in Y-down) side.
    private def resolve_non_zero_contours(contours : Array(Array(Vector::Point))) : Array(Array(Vector::Point))
      edges = collect_raw_edges(contours)
      return [] of Array(Vector::Point) if edges.empty?

      splits = Array(Array(Float64)).new(edges.size) { [0.0, 1.0] }
      each_edge_pair(edges) do |i, j|
        split_edge_pair(edges[i], edges[j], splits[i], splits[j])
      end
      vertices = [] of Vector::Point
      unique_edges = split_edges(edges, splits, vertices)
      directed = boundary_edges(unique_edges, contours)
      trace_contours(directed, vertices)
    end

    private def split_edges(edges : Array(RawEdge), splits : Array(Array(Float64)), vertices : Array(Vector::Point)) : Array(UniqueSubEdge)
      seen_undirected = Set(Tuple(Int32, Int32)).new
      unique_edges = [] of UniqueSubEdge

      edges.each_with_index do |seg, i|
        ts = splits[i]
        ts.sort!
        dix = seg.bx - seg.ax
        diy = seg.by - seg.ay
        prev_t = ts[0]
        (1...ts.size).each do |k|
          t = ts[k]
          next if t - prev_t <= 1e-7
          u = intern_vertex(seg.ax + prev_t * dix, seg.ay + prev_t * diy, vertices)
          v = intern_vertex(seg.ax + t * dix, seg.ay + t * diy, vertices)
          prev_t = t
          next if u == v
          key = u < v ? {u, v} : {v, u}
          next unless seen_undirected.add?(key)
          pa = vertices[key[0]]
          pb = vertices[key[1]]
          ex = pb[0] - pa[0]
          ey = pb[1] - pa[1]
          elen = ::Math.sqrt(ex * ex + ey * ey)
          next if elen <= 1e-8
          unique_edges << UniqueSubEdge.new(key[0], key[1], pa[0], pa[1], pb[0], pb[1], ex / elen, ey / elen, elen)
        end
      end

      # Classify every unique sub-edge by probing non-zero winding on both sides of its midpoint.
      unique_edges
    end

    private def boundary_edges(unique_edges : Array(UniqueSubEdge), contours : Array(Array(Vector::Point))) : Array(Tuple(Int32, Int32))
      directed = [] of Tuple(Int32, Int32)
      unique_edges.each_with_index do |edge, edge_index|
        min_clearance = Float64::INFINITY
        unique_edges.each_with_index do |other, other_index|
          next if other_index == edge_index
          d = point_to_segment_distance(edge.mx, edge.my, other)
          min_clearance = d if d < min_clearance
        end
        probe_eps = {1e-5, edge.length * 0.25, min_clearance * 0.25}.min.clamp(1e-9, 1e-5)
        nx = -edge.dy
        ny = edge.dx
        in_pos = point_in_glyph?(edge.mx + nx * probe_eps, edge.my + ny * probe_eps, contours)
        in_neg = point_in_glyph?(edge.mx - nx * probe_eps, edge.my - ny * probe_eps, contours)
        if in_pos && !in_neg
          directed << {edge.u, edge.v}
        elsif !in_pos && in_neg
          directed << {edge.v, edge.u}
        end
      end

      directed
    end

    private def next_boundary_edge(candidates : Array(Int32), directed : Array(Tuple(Int32, Int32)), vertices : Array(Vector::Point), u : Int32, v : Int32) : Int32
      return candidates.first if candidates.size == 1
      two_pi = 2.0 * ::Math::PI
      # At a pinch vertex, hug the glyph interior (+cross / left in Y-down).
      pu = vertices[u]
      pv = vertices[v]
      in_ang = ::Math.atan2(pu[1] - pv[1], pu[0] - pv[0])
      best_idx = candidates[0]
      best_turn = Float64::INFINITY
      candidates.each do |cidx|
        pw = vertices[directed[cidx][1]]
        out_ang = ::Math.atan2(pw[1] - pv[1], pw[0] - pv[0])
        turn = in_ang - out_ang
        while turn <= 0.0
          turn += two_pi
        end
        while turn > two_pi
          turn -= two_pi
        end
        if turn < best_turn
          best_turn = turn
          best_idx = cidx
        end
      end
      best_idx
    end

    private def trace_contours(directed : Array(Tuple(Int32, Int32)), vertices : Array(Vector::Point)) : Array(Array(Vector::Point))
      return [] of Array(Vector::Point) if directed.empty?

      # Stitch directed boundary edges into simple closed contours.
      outgoing = Hash(Int32, Array(Int32)).new { |adjacency, vertex| adjacency[vertex] = [] of Int32 }
      directed.each_with_index { |edge, idx| outgoing[edge[0]] << idx }
      used = Array(Bool).new(directed.size, false)
      resolved = [] of Array(Vector::Point)

      directed.size.times do |start_idx|
        next if used[start_idx]
        loop_pts = [] of Vector::Point
        start_u = directed[start_idx][0]
        curr_idx = start_idx
        closed = false

        while !used[curr_idx]
          used[curr_idx] = true
          u, v = directed[curr_idx]
          loop_pts << vertices[u]
          if v == start_u
            closed = true
            break
          end

          candidates = outgoing[v].select { |eidx| !used[eidx] }
          break if candidates.empty?

          curr_idx = next_boundary_edge(candidates, directed, vertices, u, v)
        end

        next unless closed && loop_pts.size >= 3
        simplified = collapse_collinear(loop_pts)
        resolved << simplified if simplified.size >= 3 && signed_area(simplified).abs > 1e-10
      end

      resolved
    end

    private def intern_vertex(x : Float64, y : Float64, vertices : Array(Vector::Point)) : Int32
      tol = 1e-6
      tol_sq = tol * tol
      vertices.each_with_index do |point, idx|
        dx = point[0] - x
        next if dx.abs > tol
        dy = point[1] - y
        next if dy.abs > tol
        return idx if dx * dx + dy * dy <= tol_sq
      end
      vertices << {x, y}
      vertices.size - 1
    end

    private def point_to_segment_distance(px : Float64, py : Float64, seg : UniqueSubEdge) : Float64
      rx = px - seg.ax
      ry = py - seg.ay
      t = ((rx * seg.dx + ry * seg.dy) / seg.length).clamp(0.0, 1.0)
      qx = seg.ax + t * (seg.bx - seg.ax)
      qy = seg.ay + t * (seg.by - seg.ay)
      vx = px - qx
      vy = py - qy
      ::Math.sqrt(vx * vx + vy * vy)
    end

    private def collapse_collinear(points : Array(Vector::Point)) : Array(Vector::Point)
      pts = points.dup
      changed = true
      while changed && pts.size >= 3
        changed = false
        next_pts = [] of Vector::Point
        n = pts.size
        n.times do |i|
          a = pts[(i - 1 + n) % n]
          b = pts[i]
          c = pts[(i + 1) % n]
          abx = b[0] - a[0]; aby = b[1] - a[1]
          bcx = c[0] - b[0]; bcy = c[1] - b[1]
          len_ab = ::Math.sqrt(abx * abx + aby * aby)
          len_bc = ::Math.sqrt(bcx * bcx + bcy * bcy)
          if len_ab <= 1e-9 || len_bc <= 1e-9
            changed = true
            next
          end
          cross = (abx * bcy - aby * bcx).abs
          dot = abx * bcx + aby * bcy
          if cross <= 1e-7 * len_ab * len_bc && dot > 0.0
            changed = true
            next
          end
          next_pts << b
        end
        pts = next_pts
      end
      pts
    end

    # Outer boundaries CW (positive area in Y-down), holes CCW (negative area).
    private def normalize_winding(contours : Array(Array(Vector::Point))) : Array(Array(Vector::Point))
      contours.map_with_index do |contour, idx|
        probe = contour[0]
        depth = 0
        contours.each_with_index do |other, other_idx|
          next if other_idx == idx
          depth += 1 if point_in_contour?(probe[0], probe[1], other)
        end
        area = signed_area(contour)
        want_positive = depth.even?
        (want_positive && area < 0.0) || (!want_positive && area > 0.0) ? contour.reverse : contour
      end
    end

    private def signed_area(contour : Array(Vector::Point)) : Float64
      sum = 0.0
      n = contour.size
      n.times do |i|
        a = contour[i]
        b = contour[(i + 1) % n]
        sum += a[0] * b[1] - b[0] * a[1]
      end
      sum * 0.5
    end

    private def point_in_contour?(px : Float64, py : Float64, contour : Array(Vector::Point)) : Bool
      inside = false
      n = contour.size
      n.times do |i|
        a = contour[i]
        b = contour[(i + 1) % n]
        if (a[1] > py) != (b[1] > py)
          x_hit = a[0] + (py - a[1]) * (b[0] - a[0]) / (b[1] - a[1])
          inside = !inside if px < x_hit
        end
      end
      inside
    end

    private def point_in_glyph?(px : Float64, py : Float64, contours : Array(Array(Vector::Point))) : Bool
      winding = 0
      contours.each do |contour|
        n = contour.size
        n.times do |i|
          a = contour[i]
          b = contour[(i + 1) % n]
          if a[1] <= py && b[1] > py
            winding += 1 if (b[0] - a[0]) * (py - a[1]) - (px - a[0]) * (b[1] - a[1]) > 0.0
          elsif b[1] <= py && a[1] > py
            winding -= 1 if (b[0] - a[0]) * (py - a[1]) - (px - a[0]) * (b[1] - a[1]) < 0.0
          end
        end
      end
      winding != 0
    end

    private def contour_bounds(contours : Array(Array(Vector::Point))) : Tuple(Float64, Float64, Float64, Float64)
      min_x = Float64::INFINITY
      min_y = Float64::INFINITY
      max_x = -Float64::INFINITY
      max_y = -Float64::INFINITY
      contours.each do |contour|
        contour.each do |point|
          min_x = point[0] if point[0] < min_x
          min_y = point[1] if point[1] < min_y
          max_x = point[0] if point[0] > max_x
          max_y = point[1] if point[1] > max_y
        end
      end
      {min_x, min_y, max_x, max_y}
    end

    private def build_colored_segments(contours : Array(Array(Vector::Point))) : Array(ColoredSegment)
      segments = [] of ColoredSegment
      cos_threshold = ::Math.cos(@corner_angle)
      contours.each do |contour|
        dirs = contour_edge_dirs(contour)
        corners = find_corners(dirs, cos_threshold)
        colors = assign_edge_colors(contour.size, corners)
        contour.size.times do |i|
          dx, dy, len = dirs[i]
          next if len <= 1e-12
          a = contour[i]
          b = contour[(i + 1) % contour.size]
          segments << ColoredSegment.new(a[0], a[1], b[0], b[1], dx, dy, len, colors[i])
        end
      end
      segments
    end

    private def contour_edge_dirs(contour : Array(Vector::Point)) : Array(Tuple(Float64, Float64, Float64))
      n = contour.size
      Array(Tuple(Float64, Float64, Float64)).new(n) do |i|
        a = contour[i]
        b = contour[(i + 1) % n]
        vx = b[0] - a[0]
        vy = b[1] - a[1]
        len = ::Math.sqrt(vx * vx + vy * vy)
        len > 1e-12 ? {vx / len, vy / len, len} : {0.0, 0.0, 0.0}
      end
    end

    private def find_corners(dirs : Array(Tuple(Float64, Float64, Float64)), cos_threshold : Float64) : Array(Int32)
      n = dirs.size
      corners = [] of Int32
      n.times do |i|
        prev = dirs[(i - 1 + n) % n]
        curr = dirs[i]
        next if prev[2] <= 1e-12 || curr[2] <= 1e-12
        dot = prev[0] * curr[0] + prev[1] * curr[1]
        corners << i if dot < cos_threshold
      end
      corners
    end

    private def assign_edge_colors(edge_count : Int32, corners : Array(Int32)) : Array(UInt8)
      colors = Array(UInt8).new(edge_count, COLOR_WHITE)
      if corners.size == 1
        start = corners[0]
        edge_count.times do |offset|
          idx = (start + offset) % edge_count
          colors[idx] = if offset * 3 < edge_count
                          COLOR_MAGENTA
                        elsif offset * 3 < edge_count * 2
                          COLOR_WHITE
                        else
                          COLOR_YELLOW
                        end
        end
      elsif corners.size >= 2
        palette = StaticArray[COLOR_CYAN, COLOR_MAGENTA, COLOR_YELLOW]
        chain_count = corners.size
        chain_count.times do |chain|
          color = palette[chain % 3]
          color = palette[1] if chain == chain_count - 1 && color == palette[0]
          idx = corners[chain]
          to_idx = corners[(chain + 1) % chain_count]
          loop do
            colors[idx] = color
            idx = (idx + 1) % edge_count
            break if idx == to_idx
          end
        end
      end
      colors
    end

    private def rasterize_cell(
      atlas_x : Int32,
      atlas_y : Int32,
      cell_w : Int32,
      cell_h : Int32,
      plane_left : Float64,
      plane_top : Float64,
      scale : Float64,
      contours : Array(Array(Vector::Point)),
      segments : Array(ColoredSegment),
    ) : Nil
      inv_scale = 1.0 / scale
      inv_range = 1.0 / @px_range.to_f64

      cell_h.times do |row|
        gy = plane_top + (row.to_f64 + 0.5) * inv_scale
        row_offset = (atlas_y + row) * @atlas_width * 4
        cell_w.times do |col|
          gx = plane_left + (col.to_f64 + 0.5) * inv_scale
          red = ChannelState.new
          green = ChannelState.new
          blue = ChannelState.new
          true_dist = Float64::INFINITY

          segments.each do |seg|
            rel_x = gx - seg.ax
            rel_y = gy - seg.ay
            proj = rel_x * seg.dx + rel_y * seg.dy
            t = proj / seg.length
            tc = t.clamp(0.0, 1.0)
            qx = seg.ax + tc * (seg.bx - seg.ax)
            qy = seg.ay + tc * (seg.by - seg.ay)
            vx = gx - qx
            vy = gy - qy
            dist = ::Math.sqrt(vx * vx + vy * vy)
            true_dist = dist if dist < true_dist

            ortho = dist > 1e-12 ? ((seg.dx * vy - seg.dy * vx) / dist).abs : 0.0
            cross = seg.dx * rel_y - seg.dy * rel_x
            # Signed pseudo-distance along the extended line for sharp corner reconstruction.
            pseudo = (t < 0.0 || t > 1.0) ? cross : (cross >= 0.0 ? dist : -dist)

            red.update(dist, ortho, pseudo) if (seg.color & 1_u8) != 0_u8
            green.update(dist, ortho, pseudo) if (seg.color & 2_u8) != 0_u8
            blue.update(dist, ortho, pseudo) if (seg.color & 4_u8) != 0_u8
          end

          inside = point_in_glyph?(gx, gy, contours)
          true_sd = (inside ? true_dist : -true_dist) * scale

          off = row_offset + (atlas_x + col) * 4
          @pixels[off] = encode_distance(red.pseudo * scale, inv_range)
          @pixels[off + 1] = encode_distance(green.pseudo * scale, inv_range)
          @pixels[off + 2] = encode_distance(blue.pseudo * scale, inv_range)
          @pixels[off + 3] = encode_distance(true_sd, inv_range)
        end
      end
    end

    private def encode_distance(sd_px : Float64, inv_range : Float64) : UInt8
      ((0.5 + sd_px * inv_range).clamp(0.0, 1.0) * 255.0).round.to_u8
    end

    private def allocate_rect(width : Int32, height : Int32) : Tuple(Int32, Int32)
      gap = 1
      loop do
        if @shelf_x + width + gap <= @atlas_width && @shelf_y + height + gap <= @atlas_height
          x = @shelf_x
          y = @shelf_y
          @shelf_x += width + gap
          @shelf_height = height + gap if height + gap > @shelf_height
          return {x, y}
        end

        # Advance to next shelf.
        next_y = @shelf_y + @shelf_height
        if width + gap <= @atlas_width && next_y + height + gap <= @atlas_height
          @shelf_x = width + gap
          @shelf_y = next_y
          @shelf_height = height + gap
          return {0, next_y}
        end

        grow_atlas!
      end
    end

    private def grow_atlas! : Nil
      new_w = @atlas_width <= @atlas_height ? @atlas_width * 2 : @atlas_width
      new_h = @atlas_height < @atlas_width ? @atlas_height * 2 : @atlas_height
      raise Error.new("MsdfAtlas exceeded maximum 4096x4096 size") if new_w > 4096 || new_h > 4096

      grown = Bytes.new(new_w * new_h * 4, 0_u8)
      @atlas_height.times do |row|
        src_off = row * @atlas_width * 4
        dst_off = row * new_w * 4
        grown[dst_off, @atlas_width * 4].copy_from(@pixels[src_off, @atlas_width * 4])
      end
      @pixels = grown
      @atlas_width = new_w
      @atlas_height = new_h
      @atlas_generation &+= 1
      @dirty = true
    end
  end

  class GlyphRun
    # Returns a `Graphics::Primitive` rendering this run through an `MsdfAtlas`.
    def msdf_primitive(
      atlas : MsdfAtlas,
      color : Garnet::Color = Garnet::Color::WHITE,
      *,
      outline_width : Number = 0_f32,
      outline_color : Garnet::Color = Garnet::Color::TRANSPARENT,
      shadow_offset : Math::Vec2 = Math::Vec2.zero,
      shadow_color : Garnet::Color = Garnet::Color::TRANSPARENT,
      shadow_softness : Number = 0.5_f32,
    ) : Graphics::Primitive
      atlas.primitive(self, color, outline_width: outline_width, outline_color: outline_color,
        shadow_offset: shadow_offset, shadow_color: shadow_color, shadow_softness: shadow_softness)
    end

    # Records a `Graphics::Drawing` rendering this run through an `MsdfAtlas`.
    def msdf_drawing(
      atlas : MsdfAtlas,
      color : Garnet::Color = Garnet::Color::WHITE,
      *,
      outline_width : Number = 0_f32,
      outline_color : Garnet::Color = Garnet::Color::TRANSPARENT,
      shadow_offset : Math::Vec2 = Math::Vec2.zero,
      shadow_color : Garnet::Color = Garnet::Color::TRANSPARENT,
      shadow_softness : Number = 0.5_f32,
    ) : Graphics::Drawing
      atlas.drawing(self, color, outline_width: outline_width, outline_color: outline_color,
        shadow_offset: shadow_offset, shadow_color: shadow_color, shadow_softness: shadow_softness)
    end
  end
end
