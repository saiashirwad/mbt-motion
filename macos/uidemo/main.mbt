///|
/// Headless snapshot of the settings demo: a ui-native app whose switch and
/// success badge are MotionViews. The window is never shown.
///
///   uidemo --snapshot out.png [--toggle] [--save] [--at T] [--reduce-motion]
///
/// `--toggle` and `--save` press the toggle row and the Save button at time 0;
/// `--at` is how many seconds of animation to step before the capture.

///|
fn arg_value(args : Array[String], flag : String) -> String? {
  for i, a in args {
    if a == flag && i + 1 < args.length() {
      return Some(args[i + 1])
    }
  }
  None
}

///|
fn snapshot(args : Array[String], out : String) -> Int32 {
  let app = @AppKit.ns_app()
  ignore(
    app.set_activation_policy(
      @AppKit.NSApplicationActivationPolicy::prohibited(),
    ),
  )
  @UiAppKit.set_app_appearance(app, Some(false))
  let at = match arg_value(args, "--at") {
    Some(s) => @string.parse_double(s) catch { _ => 1.0 }
    None => 1.0
  }
  let style = @AppKit.NSWindowStyleMask::titled()
  let window = @AppKit.NSWindow::buffered_rect(
    @CoreFoundation.CGRect::new(0.0, 0.0, 380.0, 330.0),
    style,
  )
  let motion_ref : Ref[@motionview.MotionHost?] = { val: None }
  let (surface, root) = @UiAppKit.mount_window(
    window,
    settings_app(),
    (),
    setup=fn(s) {
      let m = @motionview.MotionHost::attach(s)
      m.override_visibility(Some(true))
      m.override_reduce_motion(Some(args.contains("--reduce-motion")))
      motion_ref.val = Some(m)
    },
  )
  let motion = motion_ref.val.unwrap()
  root.flush()
  root.relayout()
  motion.step(0.0)
  if args.contains("--toggle") {
    root.send(ToggleNotifications)
  }
  if args.contains("--save") {
    root.send(Save)
  }
  root.flush()
  root.relayout()
  motion.step(0.0)
  let dt = 1.0 / 60.0
  let frames = (at / dt).round().to_int()
  for _ in 0..<frames {
    motion.step(dt)
  }
  root.relayout()
  if surface.capture_window_png(out) {
    println(
      "snapshot: \{out} (toggle=\{args.contains("--toggle")}, save=\{args.contains("--save")}, at=\{at}s, reduce-motion=\{args.contains("--reduce-motion")})",
    )
    0
  } else {
    println("snapshot: could not write \{out}")
    1
  }
}

///|
fn main {
  let args = @env.args()
  match arg_value(args, "--snapshot") {
    Some(out) => @env.exit(snapshot(args, out))
    None => {
      println(
        "usage: uidemo --snapshot out.png [--toggle] [--save] [--at T] [--reduce-motion]",
      )
      @env.exit(2)
    }
  }
}
