///|
/// Shader nodes on Metal. Each shader's MSL was translated from its WGSL at
/// build time (`moon run dev.mbtx shaders`, naga), so here it is only
/// compiled (`newLibraryWithSource`) into a pipeline, once per program and
/// pixel format. The uniform block is bound at `buffer(0)`. A node draws
/// into a `CAMetalLayer` sublayer (live) or into a texture read back into
/// its layer's contents (offscreen).

///|
/// The Metal device and queue every shader node draws with.
priv struct Gpu {
  device : @Metal.MTLDevice
  queue : @Metal.MTLCommandQueue
  pipelines : Map[String, Result[@Metal.MTLRenderPipelineState, String]]
}

///|
let gpu_state : Ref[Gpu?] = Ref(None)

///|
fn gpu() -> Gpu? {
  if gpu_state.val is Some(g) {
    return Some(g)
  }
  guard @Metal.mtl_create_system_default_device() is Some(device) else {
    return None
  }
  guard device.new_command_queue() is Some(queue) else { return None }
  let g = { device, queue, pipelines: Map([]), }
  gpu_state.val = Some(g)
  Some(g)
}

///|
/// The program's pipeline for `format`, compiled on first use. `key` names
/// the format in the cache.
fn pipeline(
  g : Gpu,
  program : @core.ShaderProgram,
  format : @Metal.MTLPixelFormat,
  key : String,
) -> Result[@Metal.MTLRenderPipelineState, String] {
  let cache = "\{key}\n\{program.msl}"
  if g.pipelines.get(cache) is Some(p) {
    return p
  }
  let made = try {
    let library = g.device.new_library_with_source(program.msl)
    match
      (
        library.new_function_with_name(program.vertex),
        library.new_function_with_name(program.fragment),
      ) {
      (Some(v), Some(f)) => {
        let desc = @Metal.MTLRenderPipelineDescriptor::new()
        desc.set_vertex_function(Some(v))
        desc.set_fragment_function(Some(f))
        desc
        .color_attachments()
        .object_at_indexed_subscript(0UL)
        .set_pixel_format(format)
        Ok(g.device.new_render_pipeline_state_with_descriptor(desc))
      }
      _ =>
        Err(
          "shader \{program.name}: no entry points \{program.vertex}/\{program.fragment}",
        )
    }
  } catch {
    e => Err("shader \{program.name}: \{e}")
  }
  g.pipelines[cache] = made
  made
}

///|
/// A block of float slots as the bytes Metal reads (32-bit, little endian).
fn pack(block : Array[Double]) -> Bytes {
  Bytes::makei(block.length() * 4, i => {
    let bits = Float::from_double(block[i / 4]).reinterpret_as_uint()
    (bits >> (8 * (i % 4))).to_byte()
  })
}

///|
fn unpack(bytes : Bytes) -> Array[Double] {
  Array::makei(bytes.length() / 4, k => {
    let mut bits = 0U
    for j in 0..<4 {
      bits = bits | (bytes[k * 4 + j].to_uint() << (8 * j))
    }
    Float::reinterpret_from_uint(bits).to_double()
  })
}

///|
/// How a shader node reaches the screen: a `CAMetalLayer` sublayer
/// presented each frame (live), or an offscreen texture read back into the
/// node layer's contents (snapshots and film, where `renderInContext`
/// cannot see Metal layers).
priv struct ShaderView {
  shader : @core.Shader
  host : @QuartzCore.CALayer
  metal : @QuartzCore.CAMetalLayer?
  scale : Double
  /// Last configured live drawable size `(pw, ph)` to avoid resetting the
  /// `CAMetalLayer` swapchain on every frame.
  mut drawable_size : (Int32, Int32)
  /// Last uniform block bytes submitted to the GPU, to skip redundant draws
  /// when paused or refreshed multiple times at the same timestamp.
  mut last_bytes : Bytes
  /// The offscreen texture and its pixel size, reused while the size holds.
  mut texture : (@Metal.MTLTexture, Int32, Int32)?
  /// The uniform block last handed to the GPU, as Metal reads it.
  mut sent : Array[Double]
  mut error : String?
}

///|
fn ShaderView::new(
  shader : @core.Shader,
  host : @QuartzCore.CALayer,
  scale : Double,
  offscreen : Bool,
) -> ShaderView {
  let metal = if offscreen {
    None
  } else {
    let m = @QuartzCore.CAMetalLayer::new()
    if gpu() is Some(g) {
      m.set_device(Some(g.device))
    }
    m.set_pixel_format(@Metal.MTLPixelFormat::bgra8_unorm())
    m.set_framebuffer_only(true)
    m.set_allows_next_drawable_timeout(true)
    m.set_presents_with_transaction(true)
    let layer = m.as_calayer()
    layer.set_opaque(false)
    layer.set_contents_scale(scale)
    layer.set_anchor_point(@CoreFoundation.CGPoint::new(0.0, 0.0))
    host.add_sublayer(layer)
    Some(m)
  }
  {
    shader,
    host,
    metal,
    scale,
    drawable_size: (0, 0),
    last_bytes: b"",
    texture: None,
    sent: [],
    error: None,
  }
}

///|
fn ShaderView::fail(self : ShaderView, e : String) -> Unit {
  if self.error is None {
    println("shader: \{e}")
  }
  self.error = Some(e)
}

///|
/// Encodes one draw of the shader into `target`, cleared first.
fn ShaderView::encode(
  self : ShaderView,
  g : Gpu,
  target : @Metal.MTLTexture,
  format : @Metal.MTLPixelFormat,
  key : String,
  bytes : Bytes,
) -> @Metal.MTLCommandBuffer? {
  let state = match pipeline(g, self.shader.program, format, key) {
    Ok(s) => s
    Err(e) => {
      self.fail(e)
      return None
    }
  }
  guard g.queue.command_buffer() is Some(cb) else { return None }
  let pass = @Metal.MTLRenderPassDescriptor::render_pass_descriptor()
  let color = pass.color_attachments().object_at_indexed_subscript(0UL)
  let attachment = color.as_mtlrenderpassattachmentdescriptor()
  attachment.set_texture(Some(target))
  attachment.set_load_action(@Metal.MTLLoadAction::clear())
  attachment.set_store_action(@Metal.MTLStoreAction::store())
  color.set_clear_color((0.0, 0.0, 0.0, 0.0))
  guard cb.render_command_encoder_with_descriptor(pass) is Some(enc) else {
    return None
  }
  enc.set_render_pipeline_state(state)
  enc.set_fragment_bytes(bytes, length=bytes.length().to_uint64(), at_index=0UL)
  enc.draw_primitives_vertex_start(
    @Metal.MTLPrimitiveType::triangle_strip(),
    0UL,
    vertex_count=4UL,
  )
  enc.as_mtlcommandencoder().end_encoding()
  Some(cb)
}

///|
/// Renders the uniform block `bytes` offscreen: premultiplied RGBA8 rows of
/// `(pw, ph)` pixels, or `None` when there is nothing to draw.
fn ShaderView::render(
  self : ShaderView,
  g : Gpu,
  pw : Int32,
  ph : Int32,
  bytes : Bytes,
) -> Bytes? {
  let format = @Metal.MTLPixelFormat::rgba8_unorm()
  let texture = match self.texture {
    Some((t, tw, th)) if tw == pw && th == ph => t
    _ => {
      let desc = @Metal.MTLTextureDescriptor::texture2_d_descriptor_with_pixel_format(
        format,
        width=pw.to_uint64(),
        height=ph.to_uint64(),
        mipmapped=false,
      )
      desc.set_usage(@Metal.MTLTextureUsage::render_target())
      desc.set_storage_mode(@Metal.MTLStorageMode::shared())
      guard g.device.new_texture_with_descriptor(desc) is Some(t) else {
        return None
      }
      self.texture = Some((t, pw, ph))
      t
    }
  }
  guard self.encode(g, texture, format, "rgba", bytes) is Some(cb) else {
    return None
  }
  cb.commit()
  cb.wait_until_completed()
  let pixels = Bytes::make(pw * ph * 4, b'\x00')
  texture.get_bytes(
    pixels,
    bytes_per_row=(pw * 4).to_uint64(),
    from_region=@Metal.MTLRegion::new_2d(
      0UL,
      0UL,
      pw.to_uint64(),
      ph.to_uint64(),
    ),
    mipmap_level=0UL,
  )
  Some(pixels)
}

///|
/// Draws the node's shader for frame node `n` at its current size.
fn ShaderView::draw(self : ShaderView, n : @core.NodeFrame) -> Unit {
  let bytes = pack(n.uniform_block())
  self.sent = unpack(bytes)
  let (w, h) = n.size
  let pw = (w * self.scale).ceil().to_int()
  let ph = (h * self.scale).ceil().to_int()
  guard pw > 0 && ph > 0 && gpu() is Some(g) else { return }
  match self.metal {
    Some(m) => {
      let size_changed = self.drawable_size != (pw, ph)
      if !size_changed && bytes == self.last_bytes {
        return
      }
      if size_changed {
        m.as_calayer().set_bounds(@CoreFoundation.CGRect::new(0.0, 0.0, w, h))
        m.as_calayer().set_position(@CoreFoundation.CGPoint::new(0.0, 0.0))
        m.set_drawable_size(
          @CoreFoundation.CGSize::new(pw.to_double(), ph.to_double()),
        )
        self.drawable_size = (pw, ph)
      }
      guard m.next_drawable() is Some(drawable) else { return }
      let format = @Metal.MTLPixelFormat::bgra8_unorm()
      guard self.encode(g, drawable.texture(), format, "bgra", bytes)
        is Some(cb) else {
        return
      }
      cb.commit()
      cb.wait_until_scheduled()
      drawable.as_mtldrawable().present()
      self.last_bytes = bytes
    }
    None =>
      if self.render(g, pw, ph, bytes) is Some(pixels) {
        ignore(self.host.set_contents_rgba8(pw, ph, pixels, premultiplied=true))
        self.last_bytes = bytes
      }
  }
}
