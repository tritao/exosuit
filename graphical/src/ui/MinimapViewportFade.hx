package ui;

import haxeon.ui.animation.Animation.DelayedAnimation;
import haxeon.ui.animation.AnimationScheduler;

/**
	The fade of the minimap's viewport overlay: it fades in while the minimap is hovered, focused or dragged, and out
	half a second after the last of them ends. It is the Auto policy of haxeon's ScrollbarVisibilityController, which the
	minimap used until haxeon main made it internal to its scroll view; it calls `changed` instead of restyling a
	scrollbar.
**/
class MinimapViewportFade implements DelayedAnimation {
	static inline var FadeInSeconds:Float = 0.3;
	static inline var IdleSeconds:Float = 0.5;
	static inline var FadeOutSeconds:Float = 0.2;

	public var opacity(default, null):Float = 0.0;
	var hovered:Bool = false;
	var dragging:Bool = false;
	var focused:Bool = false;
	var reducedMotion:Bool = false;
	var targetOpacity:Float = 0.0;
	var idleRemaining:Float = 0.0;
	var scheduler:Null<AnimationScheduler>;
	var changed:Null<Void->Void>;

	public function new() {}

	/** Advances on `clock`, calling `notify` when the opacity changes. */
	public function attach(clock:AnimationScheduler, notify:Void->Void):Void {
		if (scheduler != null && scheduler != clock) scheduler.remove(this);
		scheduler = clock;
		changed = notify;
		updateAnimation();
	}

	/** With reduced motion the overlay shows and hides at once. */
	public function configure(reduceMotion:Bool):Void {
		if (reducedMotion == reduceMotion) return;
		reducedMotion = reduceMotion;
		if (held()) reveal();
		else {
			if (reducedMotion) setOpacity(targetOpacity);
			updateAnimation();
		}
	}

	public function setHovered(value:Bool):Void {
		if (hovered == value) return;
		hovered = value;
		interactionChanged();
	}

	public function setDragging(value:Bool):Void {
		if (dragging == value) return;
		dragging = value;
		interactionChanged();
	}

	public function setFocused(value:Bool):Void {
		if (focused == value) return;
		focused = value;
		interactionChanged();
	}

	/** Reveals from the current opacity; repeated activity never restarts the fade. */
	function reveal():Void {
		targetOpacity = 1.0;
		idleRemaining = IdleSeconds;
		if (reducedMotion) setOpacity(1.0);
		updateAnimation();
	}

	function interactionChanged():Void {
		if (held()) reveal();
		else {
			// Leaving the minimap or releasing the last interaction starts fading at once.
			idleRemaining = 0.0;
			targetOpacity = 0.0;
			if (reducedMotion) setOpacity(0.0);
			updateAnimation();
		}
	}

	function held():Bool return hovered || dragging || focused;

	function animating():Bool return opacity != targetOpacity || (!held() && targetOpacity > 0);

	/** The idle grace after a fade-in changes nothing on screen, so it needs a wake, not frames. */
	public function delaySeconds():Float {
		if (!animating() || held() || targetOpacity <= 0.0 || opacity != 1.0) return 0.0;
		return idleRemaining;
	}

	function updateAnimation():Void {
		if (scheduler == null) return;
		if (animating()) scheduler.track(this);
		else scheduler.remove(this);
	}

	public function advance(deltaSeconds:Float):Bool {
		// Each phase in order, so a long frame ends where several short ones would. The idle delay starts after the fade-in.
		if (targetOpacity > 0 && opacity < 1.0) {
			var duration = (1.0 - opacity) * FadeInSeconds;
			var elapsed = Math.min(deltaSeconds, duration);
			setOpacity(elapsed >= duration ? 1.0 : opacity + elapsed / FadeInSeconds);
			deltaSeconds -= elapsed;
		}
		if (targetOpacity > 0 && opacity == 1.0 && !held()) {
			var elapsed = Math.min(deltaSeconds, idleRemaining);
			idleRemaining = Math.max(0.0, idleRemaining - elapsed);
			deltaSeconds -= elapsed;
			if (idleRemaining == 0.0) targetOpacity = 0.0;
		}
		if (targetOpacity == 0.0)
			setOpacity(reducedMotion ? 0.0 : Math.max(0.0, opacity - deltaSeconds / FadeOutSeconds));
		return animating();
	}

	function setOpacity(value:Float):Void {
		if (value == opacity) return;
		opacity = value;
		if (changed != null) changed();
	}

	public function dispose():Void {
		if (scheduler != null) scheduler.remove(this);
		scheduler = null;
		changed = null;
	}
}
