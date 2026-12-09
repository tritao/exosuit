package ui;

import haxeon.ui.animation.Animation.DelayedAnimation;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.animation.AnimationScheduler.AnimationHandle;

/** One-shot timer driven by Haxeon's AnimationScheduler (e.g., resetting temporary UI feedback). */
class OneShotUiTimer implements DelayedAnimation {
	var handle:Null<AnimationHandle> = null;
	var remaining:Float = 0.0;
	var active:Bool = false;
	var onDone:Null<Void->Void> = null;

	public function new() {}

	public function schedule(scheduler:AnimationScheduler, seconds:Float, done:Void->Void):Void {
		cancel();
		remaining = seconds;
		onDone = done;
		active = true;
		handle = scheduler.track(this);
	}

	public function cancel():Void {
		active = false;
		remaining = 0.0;
		onDone = null;
		if (handle != null) { handle.cancel(); handle = null; }
	}

	public function delaySeconds():Float return active && remaining > 0.0 ? remaining : 0.0;

	public function advance(deltaSeconds:Float):Bool {
		if (!active) return false;
		remaining -= deltaSeconds;
		if (remaining > 0.0) return true;
		var done = onDone;
		active = false;
		remaining = 0.0;
		onDone = null;
		handle = null;
		if (done != null) done();
		return false;
	}
}
