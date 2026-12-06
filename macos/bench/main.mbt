///|
/// Main-thread stall benchmark. Plays an example's first interaction in one
/// mode (`native`: Core Animation lowering plus the sampler for what stays
/// sampled; `sampler`: every layer set from the core frame each tick),
/// blocks the main thread with a busy loop mid-animation, and reports what
/// was drawn meanwhile. Frames come from capture.m, on threads that never
/// enter MoonBit:
///
/// - default (headless): a CARenderer renders the committed layer tree at
///   60 Hz from a background thread (no window, nothing on screen);
/// - `--visible` (opt-in, run by a person): the window is shown and
///   ScreenCaptureKit records it as composited by the WindowServer (needs
///   Screen Recording permission).
///
/// Usage: bench <example> --mode native|sampler [--visible] [--no-stall]
///   [--stall-at T] [--stall-ms MS] [--out DIR]
///
/// `--no-stall` is the control: the same window of scene time is measured
/// with the main thread free.

///|
extern "C" fn renderer_start(
  layer : @Objc2Runtime.Ptr,
  w : Int32,
  h : Int32,
  fps : Double,
) -> Int32 = "mbtm_bench_renderer_start"

///|
extern "C" fn window_start(
  number : Int64,
  fps : Double,
  scale : Double,
) -> Int32 = "mbtm_bench_window_start"

///|
extern "C" fn capture_state() -> Int32 = "mbtm_bench_state"

///|
#borrow(out)
extern "C" fn capture_failure(out : Bytes, len : Int32) -> Unit = "mbtm_bench_failure"

///|
extern "C" fn capture_stop() -> Unit = "mbtm_bench_stop"

///|
#borrow(path)
extern "C" fn capture_report(
  s0 : Double,
  s1 : Double,
  path : Bytes,
  strip : Int32,
) -> Int32 = "mbtm_bench_report"

///|
fn c_string(s : String) -> Bytes {
  let out = []
  for c in s {
    let n = c.to_int()
    out.push((if n < 128 { n } else { 63 }).to_byte())
  }
  out.push(b'\x00')
  Bytes::from_array(out)
}

///|
fn failure() -> String {
  let buf = Bytes::make(512, b'\x00')
  capture_failure(buf, 512)
  let chars = StringBuilder()
  for b in buf {
    if b == b'\x00' {
      break
    }
    chars.write_char(b.to_int().unsafe_to_char())
  }
  chars.to_string()
}

///|
fn stop_app() -> Unit {
  let app = @AppKit.ns_app()
  app.stop()
  match
    @AppKit.NSEvent::other_event_with_type(
      @AppKit.NSEventTypeApplicationDefined,
      location=@CoreGraphics.CGPoint::new(0.0, 0.0),
      modifier_flags=@Objc2Runtime.Bitflags::new(0L),
      timestamp=0.0,
      window_number=0L,
      context=None,
      subtype=0,
      data1=0L,
      data2=0L,
    ) {
    Some(event) => app.post_event(event, at_start=true)
    None => ()
  }
}

///|
/// The example's first interaction: its script up to the first pointer
/// release (or its first event), and where to stall by default (50 ms
/// after that, mid-animation).
fn interaction(example : @examples.Example) -> (Array[@core.Event], Double) {
  let out = []
  for e in example.script {
    out.push(e)
    if e.kind is Pointer(Release, _, _) {
      break
    }
  }
  if out.length() == example.script.length() && !out.is_empty() {
    // No release: just the first event.
    let first = out[0]
    return ([first], first.at + 0.05)
  }
  let last = if out.is_empty() { 0.0 } else { out[out.length() - 1].at }
  (out, last + 0.05)
}

///|
fn busy(seconds : Double) -> Double {
  let until = @QuartzCore.ca_current_media_time() + seconds
  let mut x = 1.0
  while @QuartzCore.ca_current_media_time() < until {
    for _ in 0..<1000 {
      x = x * 1.0000001 + 1.0e-9
    }
  }
  x
}

///|
fn main {
  let args = @env.args()
  let mut name = "like-button"
  let mut mode = "native"
  let mut stall_at : Double? = None
  let mut stall_ms = 500.0
  let mut out_dir = "_build/bench"
  let visible = args.contains("--visible")
  // Control run: the same window of scene time, without blocking.
  let control = args.contains("--no-stall")
  let mut i = 1
  while i < args.length() {
    let arg = args[i]
    let value = if i + 1 < args.length() { args[i + 1] } else { "" }
    match arg {
      "--mode" => {
        mode = value
        i += 2
      }
      "--stall-at" => {
        stall_at = Some(@string.parse_double(value) catch { _ => 0.0 })
        i += 2
      }
      "--stall-ms" => {
        stall_ms = @string.parse_double(value) catch { _ => 500.0 }
        i += 2
      }
      "--out" => {
        out_dir = value
        i += 2
      }
      _ => {
        if !arg.has_prefix("--") {
          name = arg
        }
        i += 1
      }
    }
  }
  guard mode == "native" || mode == "sampler" else {
    println("bench: --mode must be native or sampler")
    @env.exit(1)
    return
  }
  guard @examples.find(name) is Some(example) else {
    println("bench: unknown example \{name}")
    @env.exit(1)
    return
  }
  let scene = example.scene
  scene.measure_text(@ca.CoreTextMeasure::new())
  let (events, default_stall) = interaction(example)
  let stall_at = stall_at.unwrap_or(default_stall)
  let stall = stall_ms / 1000.0
  let end = stall_at + stall + 0.6
  let lowering = @lower.Native::new(scene)
  let stage = if mode == "native" {
    @ca.Stage::new(scene, native=lowering)
  } else {
    @ca.Stage::new(scene)
  }
  let app = @AppKit.ns_app()
  let (w, h) = scene.size
  let source = if visible { "screen" } else { "renderer" }
  if visible {
    ignore(
      app.set_activation_policy(
        @AppKit.NSApplicationActivationPolicy::regular(),
      ),
    )
    let zoom = 2.0
    let window = @AppKit.NSWindow::buffered_rect(
      @CoreFoundation.CGRect::new(0.0, 0.0, w * zoom, h * zoom),
      @AppKit.NSWindowStyleMask::titled(),
    )
    window.set_title("mbt-motion bench: \{name} (\{mode})")
    let view = match window.content_view() {
      Some(v) => v
      None => abort("contentView")
    }
    view.set_wants_layer(true)
    let host = match view.layer() {
      Some(layer) => layer
      None => abort("layer-backed view")
    }
    stage.container.set_position(@CoreFoundation.CGPoint::new(0.0, 0.0))
    stage.container.set_transform({
      ..@QuartzCore.CATransform3D::identity(),
      m11: zoom,
      m22: zoom,
    })
    host.add_sublayer(stage.container)
    window.center()
    window.make_key_and_order_front()
    app.activate_ignoring_other_apps(true)
    ignore(
      window_start(window.window_number(), 120.0, window.backing_scale_factor()),
    )
  } else {
    ignore(
      app.set_activation_policy(
        @AppKit.NSApplicationActivationPolicy::prohibited(),
      ),
    )
    let root = @QuartzCore.CALayer::new()
    root.set_anchor_point(@CoreFoundation.CGPoint::new(0.0, 0.0))
    root.set_bounds(@CoreFoundation.CGRect::new(0.0, 0.0, w, h))
    root.set_position(@CoreFoundation.CGPoint::new(0.0, 0.0))
    let raw_root = root.as_object().raw_ptr()
    defer @Objc2Runtime.keep_alive(root)
    ignore(
      renderer_start(raw_root, w.ceil().to_int(), h.ceil().to_int(), 60.0),
    )
    @QuartzCore.CATransaction::begin()
    @QuartzCore.CATransaction::set_disable_actions(true)
    stage.container.set_position(@CoreFoundation.CGPoint::new(0.0, 0.0))
    root.add_sublayer(stage.container)
    @QuartzCore.CATransaction::commit()
  }
  println(
    "bench: \{name} mode=\{mode} source=\{source} control=\{control} stall_at=\{stall_at} stall_ms=\{stall_ms} events=\{events.length()}",
  )
  let player = @core.Player::new(scene)
  let next = Ref(0)
  let ready_at : Ref[Double?] = Ref(None)
  let started : Ref[Double?] = Ref(None)
  let stalled : Ref[(Double, Double)?] = Ref(None)
  let code = Ref(0)
  let tick = fn(_timer : @Foundation.NSTimer) {
    let now = @QuartzCore.ca_current_media_time()
    match started.val {
      None => {
        let s = capture_state()
        if s < 0 {
          println("bench: capture failed: \{failure()}")
          code.val = 2
          stop_app()
          return
        }
        if s == 1 && ready_at.val is None {
          ready_at.val = Some(now)
        }
        // Let the capture run 0.3 s before the scene starts.
        if ready_at.val is Some(r) && now - r >= 0.3 {
          started.val = Some(now)
          stage.start(player)
          stage.play()
        }
      }
      Some(origin) => {
        let t = now - origin
        // Only the native stage takes lowered ops; the sampler sets every
        // layer from the frame below.
        let react = (x : Double) => {
          if mode == "native" {
            stage.apply(lowering.react(player, x))
          }
        }
        let send = (e : @core.Event) => {
          while player.next_pass(e.at) is Some(x) {
            player.advance_to(x)
            react(x)
          }
          player.send(e)
          react(e.at)
        }
        while next.val < events.length() && events[next.val].at <= t {
          send(events[next.val])
          next.val += 1
        }
        while player.next_pass(t) is Some(x) {
          player.advance_to(x)
          react(x)
        }
        @QuartzCore.CATransaction::begin()
        @QuartzCore.CATransaction::set_disable_actions(true)
        stage.show(player.frame(t))
        @QuartzCore.CATransaction::commit()
        if stalled.val is None && t >= stall_at {
          // Commit what this tick drew, then block the main thread.
          @QuartzCore.CATransaction::flush()
          let s0 = @QuartzCore.ca_current_media_time()
          if control {
            stalled.val = Some((s0, s0 + stall))
          } else {
            ignore(busy(stall))
            stalled.val = Some((s0, @QuartzCore.ca_current_media_time()))
          }
        }
        if t >= end {
          capture_stop()
          match stalled.val {
            Some((s0, s1)) => {
              let run = if control { "-control" } else { "" }
              let path = "\{out_dir}/\{name}-\{mode}-\{source}\{run}.png"
              println(
                if control {
                  "bench: control window \{((s1 - s0) * 1000.0).round()} ms at scene t=\{stall_at}, main thread free"
                } else {
                  "bench: stall measured \{((s1 - s0) * 1000.0).round()} ms at scene t=\{stall_at}"
                },
              )
              ignore(capture_report(s0, s1, c_string(path), 11))
            }
            None => code.val = 1
          }
          stop_app()
        }
      }
    }
  }
  @Dispatch.DispatchQueue::async_main(fn() {
    let timer = @Foundation.NSTimer::scheduled_timer_with_time_interval_repeats(
      1.0 / 60.0,
      true,
      block=tick,
    )
    @Foundation.NSRunLoop::main_run_loop().add_timer(
      timer,
      for_mode="kCFRunLoopCommonModes",
    )
  })
  app.run()
  @env.exit(code.val)
}
