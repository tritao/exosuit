package ui;

import haxeon.ui.Canvas;
import haxeon.ui.Canvas.LineCap;
import haxeon.ui.Canvas.LineJoin;
import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Paint.SolidPaint;
import haxeon.ui.Path;
import haxeon.ui.Path.PathBuilder;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.animation.Animation;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.animation.AnimationScheduler.AnimationHandle;
import haxeon.ui.core.BuildCallbacks;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.State;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics.AccessibilityState;
import haxeon.ui.theme.ThemeTokens;

/** Visual state of an agent session or terminal activity indicator. */
enum ActivityKind {
	/** Actively working, thinking, starting, or streaming output (animated 30 Hz arc unless reduced motion is set). */
	Active;
	/** Waiting for user input or approval (static frame-0 arc in warning amber, 0 animation frames). */
	Paused;
	/** Ready and quiet (static subtle ring, 0 animation frames). */
	Idle;
	/** Finished cleanly (static checkmark ring in success green, 0 animation frames). */
	Completed;
	/** Ended, interrupted, or lost (static muted stop square, 0 animation frames). */
	Stopped;
	/** Failed or unavailable (static alert mark in danger red, 0 animation frames). */
	Failed;
}

/**
	Dedicated vector status & activity indicator for Workbench rows and editor tabs.

	Uses pre-built `Path` and `SolidPaint` native resources retained via `context.resourceState` so painting allocates
	nothing per frame. Only `ActivityKind.Active` (when `reducedMotion` is false) schedules a ~30 Hz `DelayedAnimation`;
	all other states cancel their animation handle and paint with a static `cacheKey` so their `DisplayList` is reused
	with zero idle CPU and zero scheduled frames.
**/
class ActivityIndicator implements View {
	public final key:String;
	public final kind:ActivityKind;
	public final size:Float;
	public final label:Null<String>;
	public final color:Null<Color>;

	public function new(key:String, kind:ActivityKind, size:Float = 14.0, ?label:String, ?color:Color) {
		if (key == null || key.length == 0) throw "ActivityIndicator requires a stable key";
		this.key = key;
		this.kind = kind;
		this.size = size > 0.0 ? size : 14.0;
		this.label = label;
		this.color = color;
	}

	/** Maps an agent session's state string to an ActivityKind. */
	public static function forAgentState(state:Null<String>):ActivityKind {
		return switch (state) {
			case "working", "creating", "reconnecting": ActivityKind.Active;
			case "needs-attention", "uncertain": ActivityKind.Paused;
			case "completed": ActivityKind.Completed;
			case "idle", "disconnected": ActivityKind.Idle;
			case "interrupted": ActivityKind.Stopped;
			case "failed", "reconnect-failed": ActivityKind.Failed;
			default: ActivityKind.Idle;
		};
	}

	/** Maps a terminal's lifecycle state and ephemeral activity ("busy", "attention", "idle") to an ActivityKind. */
	public static function forTerminalState(state:Null<String>, ?activity:Null<String>):ActivityKind {
		return switch (state) {
			case "starting": ActivityKind.Active;
			case "running":
				if (activity == "busy") ActivityKind.Active;
				else if (activity == "attention") ActivityKind.Paused;
				else ActivityKind.Idle;
			case "exited", "lost": ActivityKind.Stopped;
			case "failed": ActivityKind.Failed;
			default: ActivityKind.Stopped;
		};
	}

	/** Short human-readable status word for an ActivityKind, suitable for tooltips and assistive text. */
	public static function statusWord(kind:ActivityKind):String {
		return switch (kind) {
			case ActivityKind.Active: "active";
			case ActivityKind.Paused: "waiting for input";
			case ActivityKind.Idle: "idle";
			case ActivityKind.Completed: "completed";
			case ActivityKind.Stopped: "stopped";
			case ActivityKind.Failed: "failed";
		};
	}

	/** Resolves the theme color for `kind`. */
	public static function resolveColor(kind:ActivityKind, tokens:ThemeTokens):Color {
		return switch (kind) {
			case ActivityKind.Active: tokens.accent;
			case ActivityKind.Paused: tokens.warning;
			case ActivityKind.Idle: tokens.textSecondary;
			case ActivityKind.Completed: tokens.success;
			case ActivityKind.Stopped: tokens.textSecondary;
			case ActivityKind.Failed: tokens.danger;
		};
	}

	public function build(context:BuildContext):ViewRoot {
		var animating = kind == ActivityKind.Active && !context.environment.reducedMotion;
		var resolvedColor = color != null ? color : resolveColor(kind, context.theme.tokens);
		return new ActivityIndicatorNode(key, kind, size, label, resolvedColor, animating).build(context);
	}
}

/** Retained component so unrelated parent rebuilds reuse the RenderNode and its cached DisplayList with zero repaint. */
private class ActivityIndicatorNode implements Component {
	final key:String;
	final kind:ActivityKind;
	final size:Float;
	final label:Null<String>;
	final color:Color;
	final animating:Bool;

	public function new(key:String, kind:ActivityKind, size:Float, label:Null<String>, color:Color, animating:Bool) {
		this.key = key;
		this.kind = kind;
		this.size = size;
		this.label = label;
		this.color = color;
		this.animating = animating;
	}

	public function scopeKey():String return key;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is ActivityIndicatorNode)) return false;
		var other:ActivityIndicatorNode = cast previous;
		return key == other.key && kind == other.kind && size == other.size && label == other.label
			&& animating == other.animating && color.red == other.color.red && color.green == other.color.green
			&& color.blue == other.color.blue && color.alpha == other.color.alpha;
	}

	public function body(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(size);
		style.height = LayoutAxis.fixed(size);
		var node = context.createNode(context.rootId("activity-indicator"), LayoutVisualKind.Custom, style);
		node.hitTestSelf = false;
		if (label != null && label.length > 0) {
			var semantics = new Semantics(
				kind == ActivityKind.Active ? AccessibilityRole.ProgressBar : AccessibilityRole.Status,
				label,
				ActivityIndicator.statusWord(kind)
			);
			if (kind == ActivityKind.Active) semantics.states = AccessibilityState.Busy;
			node.semantics = semantics;
		}
		var stored:State<ActivityIndicatorPainter> = context.resourceState(
			node.id,
			function() return new ActivityIndicatorPainter(context.animations, color, kind),
			function(painter:ActivityIndicatorPainter) painter.dispose()
		);
		var painter = stored.value;
		painter.configure(node, kind, color, animating);
		// Reused across non-step frames via Component retention; SharedActivityClock invalidates paintRevision on step.
		node.onPaint(painter.paintCallback);
		return node;
	}
}

/** Owns pre-built native paths, solid paint, and animation handle for one ActivityIndicator node. */
private class ActivityIndicatorPainter implements BuildCallbacks {
	static inline final TWO_PI:Float = 6.283185307179586;

	final scheduler:AnimationScheduler;
	var clock:Null<SharedActivityClock> = null;
	var node:Null<RenderNode> = null;
	public final paintCallback:(Canvas, ResolvedLayoutItem)->Void;

	final ringPath:Path;
	final arcPath:Path;
	final checkPath:Path;
	final stopPath:Path;
	final alertStemPath:Path;
	final alertDotPath:Path;
	var paintResource:SolidPaint;
	var color:Color;
	var kind:ActivityKind;
	var animating:Bool = false;

	public function new(scheduler:AnimationScheduler, color:Color, kind:ActivityKind) {
		this.scheduler = scheduler;
		this.color = color;
		this.kind = kind;
		this.paintCallback = paintFrame;

		var resources = buildResources(color);
		ringPath = resources.ring;
		arcPath = resources.arc;
		checkPath = resources.check;
		stopPath = resources.stop;
		alertStemPath = resources.stem;
		alertDotPath = resources.dot;
		paintResource = resources.paint;
	}

	static function buildResources(color:Color):{
		ring:Path,
		arc:Path,
		check:Path,
		stop:Path,
		stem:Path,
		dot:Path,
		paint:SolidPaint
	} {
		var cleanup:Array<Void->Void> = [];
		try {
			var ring = createCircle(0.0, 0.0, 1.0);
			cleanup.push(ring.dispose);
			var arc = createArc250();
			cleanup.push(arc.dispose);
			var check = createCheck();
			cleanup.push(check.dispose);
			var stop = createRoundedSquare(0.52, 0.16);
			cleanup.push(stop.dispose);
			var stem = createAlertStem();
			cleanup.push(stem.dispose);
			var dot = createCircle(0.0, 0.44, 0.14);
			cleanup.push(dot.dispose);
			var paint = SolidPaint.create(color);
			return {ring: ring, arc: arc, check: check, stop: stop, stem: stem, dot: dot, paint: paint};
		} catch (error:Dynamic) {
			var i = cleanup.length - 1;
			while (i >= 0) {
				cleanup[i]();
				i--;
			}
			throw error;
		}
	}

	public function configure(nextNode:RenderNode, nextKind:ActivityKind, nextColor:Color, nextAnimating:Bool):Void {
		node = nextNode;
		kind = nextKind;
		animating = nextAnimating;
		if (!sameColor(color, nextColor)) {
			var nextPaint = SolidPaint.create(nextColor);
			var previous = paintResource;
			paintResource = nextPaint;
			color = nextColor;
			previous.dispose();
		}
		setRunning(nextAnimating);
	}

	function setRunning(running:Bool):Void {
		if (running) {
			if (clock == null || !clock.isTracked()) {
				clock = SharedActivityClock.acquire(scheduler, this);
			}
		} else if (clock != null) {
			clock.release(this);
			clock = null;
		}
	}

	/** Drop the retained RenderNode and animation clock across `UiContext.releaseRetained()` (`liveRelease`/`liveRebuild`). */
	public function releaseBuild():Void {
		node = null;
		setRunning(false);
	}

	public function invalidateNode():Void {
		var current = node;
		if (current != null) RenderNode.latest(current).invalidatePaint();
	}

	public function paintFrame(canvas:Canvas, geometry:ResolvedLayoutItem):Void {
		if (canvas == null || geometry == null) return;
		var size = Math.min(geometry.width, geometry.height);
		if (size <= 0.0) return;

		canvas.withState(function(target) {
			target.translate(geometry.width * 0.5, geometry.height * 0.5);
			var radius = size * 0.40;
			target.scale(radius, radius);
			switch (kind) {
				case ActivityKind.Active, ActivityKind.Paused:
					// Faint track ring + ~250-degree rounded partial arc (rotating only when Active && animating; frame 0 when Paused or reduced motion).
					target.withState(function(track) {
						track.setAlpha(0.22);
						track.stroke(ringPath, paintResource, 0.22, LineCap.Round, LineJoin.Round);
					});
					if (kind == ActivityKind.Active && animating && clock != null) target.rotate(clock.phase * TWO_PI);
					target.stroke(arcPath, paintResource, 0.22, LineCap.Round, LineJoin.Round);
				case ActivityKind.Idle:
					// Calm static hollow ring.
					target.withState(function(ring) {
						ring.setAlpha(0.68);
						ring.stroke(ringPath, paintResource, 0.18, LineCap.Round, LineJoin.Round);
					});
				case ActivityKind.Completed:
					// Crisp static check over a subtle ring.
					target.withState(function(ring) {
						ring.setAlpha(0.28);
						ring.stroke(ringPath, paintResource, 0.16, LineCap.Round, LineJoin.Round);
					});
					target.stroke(checkPath, paintResource, 0.24, LineCap.Round, LineJoin.Round);
				case ActivityKind.Stopped:
					// Static muted rounded stop square.
					target.withState(function(stop) {
						stop.setAlpha(0.55);
						stop.fill(stopPath, paintResource);
					});
				case ActivityKind.Failed:
					// Static alert circle with exclamation mark.
					target.withState(function(ring) {
						ring.setAlpha(0.85);
						ring.stroke(ringPath, paintResource, 0.18, LineCap.Round, LineJoin.Round);
					});
					target.stroke(alertStemPath, paintResource, 0.24, LineCap.Round, LineJoin.Round);
					target.fill(alertDotPath, paintResource);
			}
		});
	}

	public function dispose():Void {
		setRunning(false);
		node = null;
		paintResource.dispose();
		alertDotPath.dispose();
		alertStemPath.dispose();
		stopPath.dispose();
		checkPath.dispose();
		arcPath.dispose();
		ringPath.dispose();
	}

	static function sameColor(left:Color, right:Color):Bool
		return haxeon.Equality.equals(left, right);

	static function createCircle(cx:Float, cy:Float, r:Float):Path {
		var k = 0.5522847498 * r;
		return new PathBuilder()
			.moveTo(cx + r, cy)
			.cubicTo(cx + r, cy + k, cx + k, cy + r, cx, cy + r)
			.cubicTo(cx - k, cy + r, cx - r, cy + k, cx - r, cy)
			.cubicTo(cx - r, cy - k, cx - k, cy - r, cx, cy - r)
			.cubicTo(cx + k, cy - r, cx + r, cy - k, cx + r, cy)
			.close()
			.build();
	}

	/** 250-degree clockwise circular arc starting at 12 o'clock (-PI/2), built from 3 exact cubic Bezier segments. */
	static function createArc250():Path {
		var start = -Math.PI * 0.5;
		var sweep = (250.0 * Math.PI) / 180.0;
		var segments = 3;
		var step = sweep / segments;
		var k = (4.0 / 3.0) * Math.tan(step * 0.25);

		var builder = new PathBuilder();
		builder.moveTo(Math.cos(start), Math.sin(start));
		for (i in 0...segments) {
			var a1 = start + i * step;
			var a2 = a1 + step;
			var x1 = Math.cos(a1), y1 = Math.sin(a1);
			var x2 = Math.cos(a2), y2 = Math.sin(a2);
			var cx1 = x1 - k * y1, cy1 = y1 + k * x1;
			var cx2 = x2 + k * y2, cy2 = y2 - k * x2;
			builder.cubicTo(cx1, cy1, cx2, cy2, x2, y2);
		}
		return builder.build();
	}

	static function createCheck():Path {
		return new PathBuilder()
			.moveTo(-0.44, 0.04)
			.lineTo(-0.12, 0.36)
			.lineTo(0.46, -0.30)
			.build();
	}

	static function createRoundedSquare(half:Float, r:Float):Path {
		var k = 0.5522847498 * r;
		var h = half;
		var inner = h - r;
		return new PathBuilder()
			.moveTo(-inner, -h)
			.lineTo(inner, -h)
			.cubicTo(inner + k, -h, h, -inner - k, h, -inner)
			.lineTo(h, inner)
			.cubicTo(h, inner + k, inner + k, h, inner, h)
			.lineTo(-inner, h)
			.cubicTo(-inner - k, h, -h, inner + k, -h, inner)
			.lineTo(-h, -inner)
			.cubicTo(-h, -inner - k, -inner - k, -h, -inner, -h)
			.close()
			.build();
	}

	static function createAlertStem():Path {
		return new PathBuilder()
			.moveTo(0.0, -0.46)
			.lineTo(0.0, 0.08)
			.build();
	}
}

/**
	Shared ~30 Hz stepped animation clock per `AnimationScheduler`.

	All active `ActivityIndicator` nodes on a window step in phase on one `DelayedAnimation` registration instead of
	running out-of-phase 30 Hz clocks (which otherwise woke the host at 60-80 Hz), and each node's `DisplayList` is
	only invalidated on frames where the clock actually advances a step.
**/
private class SharedActivityClock implements DelayedAnimation {
	public static inline final STEPS_PER_SECOND:Float = 30.0;
	static inline final ROTATIONS_PER_SECOND:Float = 0.9;
	static inline final TOLERANCE:Float = 0.002;

	static final registry:Array<SharedActivityClock> = [];

	final scheduler:AnimationScheduler;
	final painters:Array<ActivityIndicatorPainter> = [];
	var registration:Null<AnimationHandle> = null;

	public var phase(default, null):Float = 0.0;
	var pending:Float = 0.0;

	function new(scheduler:AnimationScheduler) {
		this.scheduler = scheduler;
	}

	public static function acquire(scheduler:AnimationScheduler, painter:ActivityIndicatorPainter):SharedActivityClock {
		var clock:Null<SharedActivityClock> = null;
		for (entry in registry) {
			if (entry.scheduler == scheduler) {
				clock = entry;
				break;
			}
		}
		if (clock == null) {
			clock = new SharedActivityClock(scheduler);
			registry.push(clock);
		}
		if (clock.painters.indexOf(painter) < 0) clock.painters.push(painter);
		if (clock.registration == null || !clock.registration.active)
			clock.registration = scheduler.track(clock);
		return clock;
	}

	public function isTracked():Bool
		return registration != null && registration.active;

	public function release(painter:ActivityIndicatorPainter):Void {
		painters.remove(painter);
		if (painters.length == 0) {
			if (registration != null) registration.cancel();
			registration = null;
			phase = 0.0;
			pending = 0.0;
			registry.remove(this);
		}
	}

	public function advance(deltaSeconds:Float):Bool {
		if (!(deltaSeconds == deltaSeconds && deltaSeconds - deltaSeconds == 0.0) || deltaSeconds < 0.0)
			return true;
		pending += deltaSeconds;
		var step = 1.0 / STEPS_PER_SECOND;
		if (pending + TOLERANCE < step) return true;
		var count = Std.int((pending + TOLERANCE) / step);
		var elapsed = count * step;
		pending -= elapsed;
		if (elapsed == 0.0) return true;
		phase += elapsed * ROTATIONS_PER_SECOND;
		phase -= Std.int(phase);
		for (painter in painters) painter.invalidateNode();
		return true;
	}

	public function delaySeconds():Float {
		var remaining = (1.0 / STEPS_PER_SECOND) - pending;
		// Always > 0 so AnimationScheduler schedules a timed wake instead of continuous every-refresh frames.
		return remaining > 0.001 ? remaining : 0.001;
	}
}
