import haxeon.platform.event.EventPump;
import haxeon.platform.event.EventSubscription;
import haxeon.platform.event.PlatformEvent;
import haxeon.ui.FontCollection;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.host.EmbeddedUiHost;
import nativekit.ffi.NativeKitTypes;

/**
	Runs ExosuitApp on a NativeKit surface that the Activity created. Every method runs on the Activity's UI thread,
	which owns NativeKit event polling; the GPU render thread presents the frame. The surface's readiness, size and
	input reach the host through `events`, which `frame` polls.
**/
class AndroidUiHost {
	static var collectorConfigured = false;
	final surface:SurfaceHandle;
	final events:EventPump;
	final fonts:FontCollection;
	final host:EmbeddedUiHost;
	final subscription:EventSubscription;
	var closed = false;
	var frameRequested = true;
	var renderedOnce = false;
	/** Fingers currently down. A tap acts on what was under the finger at touch-down, so the layout does not move meanwhile. */
	var touchesDown = 0;
	var hasPendingSafeArea = false;
	var pendingLeft = 0.0;
	var pendingTop = 0.0;
	var pendingRight = 0.0;
	var pendingBottom = 0.0;
	var pendingKeyboard = 0.0;
	var pendingSince = 0.0;
	var now = 0.0;

	public function new(surfaceId:Int, width:Int, height:Int, framebufferWidth:Int, framebufferHeight:Int, scale:Float, regular:String,
			mono:String, appFilesRoot:String, credentials:Null<haxe.io.Bytes>, credentialsUnreadable:Bool) {
		configureCollector();
		surface = new SurfaceHandle(surfaceId);
		if (!surface.isValid()) throw "invalid surface";
		// The Activity's NativeKitHost already started NativeKit, so Runtime.start (the only public way to a pump) would
		// fail as already initialized. Stopgap until haxeon offers a pump for an embedder-started NativeKit (HAXEON-REQUESTS E1).
		events = @:privateAccess new EventPump();
		fonts = FontCollection.create();
		try {
			fonts.add(regular, FontFamily.Default);
			if (mono != "") fonts.add(mono, FontFamily.Monospace);
			// The bundled faces lack symbols the UI draws (chevrons, arrows); the desktop gets them from the system fonts too.
			fonts.addDefaultFonts();
		} catch (error:Dynamic) {
			fonts.dispose();
			throw error;
		}
		// A phone has no hovering pointer: tooltips would only appear after a tap and cover what was tapped.
		haxeon.ui.widgets.overlays.Tooltip.hoverEnabled = false;
		subscription = events.listen(observeEvent);
		var attached = false;
		defer if (!attached) {
			subscription.dispose();
			fonts.dispose();
		}
		// Touch is the primary input; wire requestFrame so the Activity only runs Choreographer when dirty or animating.
		host = EmbeddedUiHost.attach(created -> AndroidExosuitFactory.create(created, appFilesRoot, credentials,
			credentialsUnreadable), surface, events, fonts, width, height, scale, true, () -> frameRequested = true, () -> {});
		defer if (!attached) host.dispose();
		host.resize(width, height, framebufferWidth, framebufferHeight, scale);
		attached = true;
	}

	static function configureCollector():Void {
		if (collectorConfigured) return;
		collectorConfigured = true;
		#if hl
		// EmbeddedUiHost bypasses UiHost / FrameGcScheduler, so configure the collector once here.
		// Interactive (concurrent marking on, 32 MiB floor, 0.75 live ratio) avoids stop-the-world
		// pauses during 60-120fps touch scrolling while still bounding mobile heap growth against live data.
		var keepMinTrigger = Sys.getEnv("HL_GC_MIN_TRIGGER") != null;
		var keepLiveRatio = Sys.getEnv("HL_GC_LIVE_RATIO") != null || Sys.getEnv("HL_GC_MARK_THRESHOLD") != null;
		var savedMinTrigger = keepMinTrigger ? std.memory.Collector.minimumTriggerBytes() : haxe.Int64.ofInt(0);
		var savedLiveRatio = keepLiveRatio ? std.memory.Collector.liveTriggerRatio() : 0.0;
		std.memory.Collector.setMode(std.memory.CollectorMode.Interactive);
		if (keepMinTrigger)
			std.memory.Collector.setMinimumTriggerBytes(savedMinTrigger);
		if (keepLiveRatio)
			std.memory.Collector.setLiveTriggerRatio(savedLiveRatio);
		#end
	}

	function observeEvent(value:PlatformEvent):Void {
		switch value {
			case PlatformEvent.Touch(source, _, action, _, _, _, _, _, _, _) if (source.rawValue == surface.rawValue):
				if (action == TouchAction.Begin) touchesDown++;
				else if ((action == TouchAction.End || action == TouchAction.Cancel) && touchesDown > 0) touchesDown--;
				frameRequested = true;
			case PlatformEvent.Key(_, _, _, _, _) | PlatformEvent.TextInput(_, _) | PlatformEvent.TextEdit(_, _)
				| PlatformEvent.PointerMove(_, _, _) | PlatformEvent.PointerButton(_, _, _, _, _, _)
				| PlatformEvent.PointerScroll(_, _, _) | PlatformEvent.PointerEnter(_, _)
				| PlatformEvent.WindowStateChanged(_, _) | PlatformEvent.SurfaceReady(_)
				| PlatformEvent.SurfaceResize(_, _, _, _, _) | PlatformEvent.AccessibilityAction(_, _, _, _, _, _, _):
				frameRequested = true;
			case _:
		}
	}

	public function requestFrame():Void {
		frameRequested = true;
	}

	public function resize(width:Int, height:Int, framebufferWidth:Int, framebufferHeight:Int, scale:Float):Void {
		frameRequested = true;
		host.resize(width, height, framebufferWidth, framebufferHeight, scale);
	}

	/** Distances in logical pixels the system bars, cutout and keyboard cover; `bottom` already includes the keyboard. */
	public function setSafeArea(left:Float, top:Float, right:Float, bottom:Float, keyboard:Float):Void {
		// Touching a button while the keyboard is up takes focus off the field and hides the keyboard, which changes the
		// safe area and moves everything under the finger before it lifts. The click would then miss its button, so a
		// change that arrives mid-touch waits for the release (at most a second: a lost release must not freeze layout).
		if (touchesDown > 0) {
			if (!hasPendingSafeArea) pendingSince = now;
			hasPendingSafeArea = true;
			pendingLeft = left;
			pendingTop = top;
			pendingRight = right;
			pendingBottom = bottom;
			pendingKeyboard = keyboard;
			return;
		}
		hasPendingSafeArea = false;
		frameRequested = true;
		host.setSafeArea(left, top, right, bottom, keyboard);
	}

	function applyPendingSafeArea():Bool {
		if (!hasPendingSafeArea || (touchesDown > 0 && now - pendingSince < 1.0)) return false;
		hasPendingSafeArea = false;
		touchesDown = 0;
		host.setSafeArea(pendingLeft, pendingTop, pendingRight, pendingBottom, pendingKeyboard);
		return true;
	}

	/** Whether a text field of the UI wants the soft keyboard right now (the host hides a keyboard Android brought back on its own). */
	public function keyboardWanted():Bool {
		var app = host.app();
		return app != null && app.context().textInput.platformActive;
	}

	/** System Back: true when the application consumed it, false when the Activity should finish. */
	public function back():Bool {
		frameRequested = true;
		return host.back();
	}

	/**
		Polls the Activity's events, renders a frame only when dirty/animating, and returns the next wake delay in ms:
		0 = next vsync, > 0 = wake after that many ms, -1 = idle until external event. Throws UiHostError on failure.
	**/
	public function frame(timeMs:Float):Int {
		if (closed) return -1;
		now = timeMs / 1000.0;
		while (events.poll()) {}
		if (applyPendingSafeArea()) frameRequested = true;

		// Measure animation/caret render urgency independently of pollIntervalSeconds.
		var savedPoll = host.context.onPoll;
		host.context.onPoll = null;
		var renderWake = host.nextWakeSeconds(now);
		host.context.onPoll = savedPoll;

		var needRender = !renderedOnce || frameRequested || (Math.isFinite(renderWake) && renderWake <= 0.0);
		frameRequested = false;

		if (needRender) {
			if (host.frame(now)) renderedOnce = true;
		} else if (savedPoll != null && host.isActive()) {
			savedPoll();
			if (closed) return -1;
			if (frameRequested) {
				frameRequested = false;
				host.context.onPoll = null;
				var rendered = false;
				try {
					rendered = host.frame(now);
				} catch (error:Dynamic) {
					host.context.onPoll = savedPoll;
					throw error;
				}
				host.context.onPoll = savedPoll;
				if (rendered) renderedOnce = true;
			}
		}
		if (closed) return -1;
		if (frameRequested) return 0;
		var wakeSeconds = host.nextWakeSeconds(now);
		if (hasPendingSafeArea) {
			var pendingWait = touchesDown > 0 ? Math.max(0.0, 1.0 - (now - pendingSince)) : 0.0;
			if (!Math.isFinite(wakeSeconds) || pendingWait < wakeSeconds) wakeSeconds = pendingWait;
		}
		// Keep IME commit latency low while a text input is active, without GPU rendering while idle.
		if (keyboardWanted() && (!Math.isFinite(wakeSeconds) || wakeSeconds > 0.033)) wakeSeconds = 0.033;
		if (!Math.isFinite(wakeSeconds)) return -1;
		if (wakeSeconds <= 0.0) return 0;
		var wakeMs = Math.ceil(wakeSeconds * 1000.0);
		if (wakeMs < 1) return 0;
		if (wakeMs > 60000) return 60000;
		return wakeMs;
	}

	public function close():Void {
		if (closed) return;
		closed = true;
		host.dispose();
		subscription.dispose();
		fonts.dispose();
	}
}
