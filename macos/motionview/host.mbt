///|
/// One native motion view: the NSView ui-native created, the layer tree of its
/// scene and the last props it was given.
priv struct Live {
  view : @AppKit.NSView
  props : Map[String, @Ui.PropValue]
  mut dirty : Bool
  mut ctl : @widget.Controller?
  mut stage : @ca.Stage?
  mut bounds : (Double, Double)
}

///|
/// Hosts MotionViews on one `AppKitSurface`: registers the custom view, owns
/// the 60 Hz tick that advances every visible controller, and reads Reduce
/// Motion and visibility from AppKit.
///
/// Attach it via `mount_window(..., setup=fn(surface) { ... })`:
///
/// ```
/// let motion : Ref[@motionview.MotionHost?] = { val: None }
/// let (surface, root) = @UiAppKit.mount_window(
///   window,
///   comp,
///   (),
///   setup=fn(s) { motion.val = Some(@motionview.MotionHost::attach(s)) },
/// )
/// motion.val.unwrap().start()
/// ```
pub struct MotionHost {
  surface : @UiAppKit.AppKitSurface
  priv views : Map[Int32, Live]
  priv mut timer : @Foundation.NSTimer?
  priv mut last_tick : Double
  priv mut reduce_override : Bool?
  priv mut visible_override : Bool?
}

///|
/// Registers the view with `surface`. Must run before the first mount.
pub fn MotionHost::attach(surface : @UiAppKit.AppKitSurface) -> MotionHost {
  let host = {
    surface,
    views: Map([]),
    timer: None,
    last_tick: 0.0,
    reduce_override: None,
    visible_override: None,
  }
  surface.define_view(
    view_name,
    @UiNativeReconciler.CustomViewSpec::make(
      create=fn() { host.create() },
      set_prop=fn(id, prop) { host.set_prop(id, prop) },
      measure_leaf=fn(id, _w, _h) { host.measure(id) },
      set_frame=fn(id, _x, _y, w, h) { host.on_frame(id, w, h) },
      on_event=fn(id, ev) { host.on_event(id, ev) },
      destroy=fn(id) { host.destroy(id) },
    ),
  )
  host
}

///|
/// Overrides what the system says: `Some(true)` is Reduce Motion on.
/// Screenshots and tests use it; `None` follows System Settings.
pub fn MotionHost::override_reduce_motion(
  self : MotionHost,
  reduce : Bool?,
) -> Unit {
  self.reduce_override = reduce
}

///|
/// Treats every view as visible (`Some(true)`), for windows that are never
/// ordered on screen; `None` checks window and view.
pub fn MotionHost::override_visibility(
  self : MotionHost,
  visible : Bool?,
) -> Unit {
  self.visible_override = visible
}

///|
fn MotionHost::create(self : MotionHost) -> Int32 {
  let (id, view) = self.surface.create_custom_view(name=view_name)
  view.set_wants_layer(true)
  self.views[id] = {
    view,
    props: Map([]),
    dirty: false,
    ctl: None,
    stage: None,
    bounds: (-1.0, -1.0),
  }
  id
}

///|
fn MotionHost::on_frame(
  self : MotionHost,
  id : Int32,
  w : Double,
  h : Double,
) -> Unit {
  guard self.views.get(id) is Some(live) else { return }
  if live.bounds != (w, h) {
    live.bounds = (w, h)
    live.dirty = true
  }
}

///|
fn MotionHost::on_event(
  self : MotionHost,
  id : Int32,
  ev : @UiNativeReconciler.NativeEvent,
) -> Unit {
  guard self.views.get(id) is Some(live) else { return }
  match ev {
    PointerDown(_, _, _) | PointerMove(_, _, _) | PointerUp(_, _, _) | Hover(_) =>
      live.dirty = true
    _ => ()
  }
}

///|
fn MotionHost::set_prop(
  self : MotionHost,
  id : Int32,
  prop : @UiNativeReconciler.NativeProp,
) -> Unit {
  guard prop is CustomProp(key, value) else { return }
  guard self.views.get(id) is Some(live) else { return }
  live.props[key] = value
  live.dirty = true
}

///|
fn MotionHost::measure(self : MotionHost, id : Int32) -> (Double, Double) {
  match self.views.get(id) {
    Some({ props, .. }) =>
      match props.get("controller") {
        Some(Str(cid)) =>
          match registry.get(cid) {
            Some(ctl) => ctl.scene.size
            None => (0.0, 0.0)
          }
        _ => (0.0, 0.0)
      }
    None => (0.0, 0.0)
  }
}

///|
fn MotionHost::destroy(self : MotionHost, id : Int32) -> Unit {
  if self.views.get(id) is Some(live) {
    live.release()
    self.views.remove(id)
  }
}

///|
fn Live::release(self : Live) -> Unit {
  if self.stage is Some(stage) {
    stage.container.remove_from_superlayer()
  }
  self.stage = None
  self.ctl = None
}

///|
fn Live::str(self : Live, key : String) -> String? {
  match self.props.get(key) {
    Some(Str(s)) => Some(s)
    _ => None
  }
}

///|
fn Live::flag(self : Live, key : String, default : Bool) -> Bool {
  match self.props.get(key) {
    Some(Bool(b)) => b
    _ => default
  }
}

///|
fn Live::num(self : Live, key : String, default : Double) -> Double {
  match self.props.get(key) {
    Some(Num(n)) => n
    _ => default
  }
}

///|
fn Live::view_props(self : Live) -> @widget.Props {
  let rest = self.num("rest_at", -1.0)
  @widget.Props::new(
    fit=self.str("fit").bind(@widget.Fit::parse).unwrap_or(Contain),
    alignment=self.str("align").bind(@widget.Alignment::parse).unwrap_or(Center),
    autoplay=self.flag("autoplay", true),
    loop_=self.str("loop").bind(@widget.LoopMode::parse).unwrap_or(Authored),
    paused=self.flag("paused", false),
    rate=self.num("rate", 1.0),
    essential=self.flag("essential", false),
    rest_at?=if rest >= 0.0 { Some(rest) } else { None },
  )
}

///|
/// Takes the props ui-native delivered: binds the controller, builds its
/// layer tree on first sight, applies playback props and input bindings.
fn MotionHost::apply(self : MotionHost, live : Live) -> Unit {
  live.dirty = false
  guard live.str("controller") is Some(cid) else { return }
  guard registry.get(cid) is Some(ctl) else { return }
  let changed = match live.ctl {
    Some(old) => old.id != ctl.id
    None => true
  }
  if changed {
    live.release()
    live.ctl = Some(ctl)
    let scale = self.surface.window().backing_scale_factor()
    let stage = @ca.Stage::new(
      ctl.scene,
      scale=if scale > 0.0 { scale } else { 2.0 },
    )
    match live.view.layer() {
      Some(layer) => {
        // The container is y-down on its own; inside a flipped backing layer
        // (ui-native's flipped views) flipping again would mirror it.
        if layer.is_geometry_flipped() {
          stage.container.set_geometry_flipped(false)
        }
        layer.add_sublayer(stage.container)
      }
      None => ()
    }
    live.stage = Some(stage)
    live.bounds = (-1.0, -1.0)
  }
  let props = live.view_props()
  ctl.configure(props)
  for key, value in live.props {
    if key.has_prefix("bool:") {
      if value is Bool(b) {
        ctl.bind_bool(key[5:].to_owned(), b)
      }
    } else if key.has_prefix("number:") {
      if value is Num(n) {
        ctl.bind_number(key[7:].to_owned(), n)
      }
    } else if key.has_prefix("choice:") {
      if value is Str(s) {
        ctl.bind_choice(key[7:].to_owned(), s)
      }
    } else if key.has_prefix("fire:") {
      if value is Num(n) {
        ctl.bind_fire(key[5:].to_owned(), n)
      }
    } else if key == "restart" {
      if value is Num(n) {
        ctl.bind_restart(n)
      }
    }
  }
  if live.view.layer() is Some(layer) {
    let radius = live.num("radius", 0.0)
    layer.set_corner_radius(radius)
    layer.set_masks_to_bounds(true)
  }
}

///|
fn MotionHost::reduce_motion(self : MotionHost) -> Bool {
  match self.reduce_override {
    Some(r) => r
    None =>
      @AppKit.NSWorkspace::shared_workspace().accessibility_display_should_reduce_motion()
  }
}

///|
/// Visible means on screen: in a window that is not minimised or occluded,
/// with no hidden ancestor and a size.
fn MotionHost::is_visible(self : MotionHost, live : Live) -> Bool {
  if self.visible_override is Some(v) {
    return v
  }
  let b = live.view.bounds()
  if b.size.width <= 0.0 || b.size.height <= 0.0 {
    return false
  }
  if live.view.is_hidden_or_has_hidden_ancestor() {
    return false
  }
  match live.view.window() {
    Some(w) =>
      w.is_visible() &&
      !w.is_miniaturized() &&
      w.occlusion_state().contains(@AppKit.NSWindowOcclusionState::visible())
    None => false
  }
}

///|
/// Advances every view by `dt` seconds and draws what changed. The timer
/// calls it; call it directly to step a headless host.
pub fn MotionHost::step(self : MotionHost, dt : Double) -> Unit {
  let reduce = self.reduce_motion()
  @QuartzCore.CATransaction::begin()
  @QuartzCore.CATransaction::set_disable_actions(true)
  for _, live in self.views {
    if live.dirty {
      self.apply(live)
    }
    guard live.ctl is Some(ctl) && live.stage is Some(stage) else { continue }
    ctl.set_motion(if reduce { Reduced } else { Full })
    ctl.set_visible(self.is_visible(live))
    ctl.advance(dt)
    let b = live.view.bounds()
    let size = (b.size.width, b.size.height)
    let moved = size != live.bounds
    if moved {
      live.bounds = size
      let props = live.view_props()
      let p = @widget.placement(
        props.fit,
        props.alignment,
        content=ctl.scene.size,
        bounds=size,
      )
      stage.container.set_position(@CoreFoundation.CGPoint::new(p.x, p.y))
      stage.container.set_transform({
        ..@QuartzCore.CATransform3D::identity(),
        m11: p.scale_x,
        m22: p.scale_y,
      })
    }
    if ctl.needs_frame() || moved {
      stage.show(ctl.frame())
      ctl.mark_drawn()
    }
  }
  @QuartzCore.CATransaction::commit()
}

///|
/// Starts the 60 Hz tick on the main run loop.
pub fn MotionHost::start(self : MotionHost) -> Unit {
  if self.timer is Some(_) {
    return
  }
  self.last_tick = @QuartzCore.ca_current_media_time()
  let timer = @Foundation.NSTimer::scheduled_timer_with_time_interval_repeats(
    1.0 / 60.0,
    true,
    block=fn(_t) {
      let now = @QuartzCore.ca_current_media_time()
      let dt = (now - self.last_tick).min(0.1)
      self.last_tick = now
      self.step(dt)
    },
  )
  @Foundation.NSRunLoop::main_run_loop().add_timer(
    timer,
    for_mode="kCFRunLoopCommonModes",
  )
  self.timer = Some(timer)
}

///|
pub fn MotionHost::stop(self : MotionHost) -> Unit {
  if self.timer is Some(t) {
    t.invalidate()
  }
  self.timer = None
}
