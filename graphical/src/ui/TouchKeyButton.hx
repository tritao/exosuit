package ui;

import haxeon.ui.LayoutStyle;
import haxeon.ui.animation.Animation.DelayedAnimation;
import haxeon.ui.animation.AnimationScheduler.AnimationHandle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;

/**
	A button that never takes keyboard focus, so pressing it leaves the terminal focused and the on-screen keyboard
	up. Supports optional repeat-on-hold (for arrow keys) and long-press alternate action (e.g. Tab -> Shift-Tab),
	driven by Haxeon's AnimationScheduler (DelayedAnimation) and cancelled cleanly on PointerUp/PointerCancel or
	when the pointer drifts outside bounds + 16dp slop.
**/
class TouchKeyButton implements View {
	static inline final REPEAT_INITIAL_DELAY:Float = 0.38;
	static inline final REPEAT_INTERVAL:Float = 0.065;
	static inline final LONG_PRESS_DELAY:Float = 0.45;
	static inline final POINTER_SLOP:Float = 16.0;

	final key:String;
	final label:String;
	final style:LayoutStyle;
	final onClick:Void->Void;
	final selected:Bool;
	final labelView:Null<View>;
	final accessibilityLabel:String;
	final repeatable:Bool;
	final onLongPress:Null<Void->Void>;
	final variant:ButtonVariant;
	final enabled:Bool;

	public function new(label:String, style:LayoutStyle, @:escaping onClick:Void->Void, key:String, selected:Bool,
			labelView:Null<View>, accessibilityLabel:String, repeatable:Bool = false, ?onLongPress:Void->Void,
			?variant:ButtonVariant, enabled:Bool = true) {
		this.key = key;
		this.label = label;
		this.style = style;
		this.onClick = onClick;
		this.selected = selected;
		this.labelView = labelView;
		this.accessibilityLabel = accessibilityLabel;
		this.repeatable = repeatable;
		this.onLongPress = onLongPress;
		this.variant = variant == null ? ButtonVariant.Secondary : variant;
		this.enabled = enabled;
	}

	public function build(context:BuildContext):ViewRoot {
		var needsHold = repeatable || onLongPress != null;
		if (!needsHold) return buildButton(context, null);
		return context.buildKeyed(Key("touch-key-hold-" + key), new TouchKeyHoldNode(this));
	}

	internal function buildButton(context:BuildContext, state:Null<TouchKeyHoldState>):ViewRoot {
		var needsHold = repeatable || onLongPress != null;
		if (state != null) {
			state.onTap = onClick;
			state.onLongPress = onLongPress;
			state.repeatable = repeatable;
		}
		var clickHandler:Void->Void = !needsHold ? onClick : function() {
			if (state != null && state.suppressNextClick) {
				state.suppressNextClick = false;
				return;
			}
			onClick();
		};
		var button = new Button(label, style, clickHandler, enabled: enabled, variant: variant, selected: selected,
			labelView: labelView, accessibilityLabel: accessibilityLabel, styleId: key);
		var modifier = new RootModifier();
		modifier.focusable = false;
		if (needsHold && enabled && state != null) {
			var builtRoot:Null<ViewRoot> = null;
			modifier.onRoot(function(root) builtRoot = root);
			modifier.on(UiEventKind.PointerDown, function(event) {
				if (event.button != 0) return;
				state.cancel();
				state.activePointer = event.pointerId;
				event.capturePointer();
				if (state.repeatable) {
					// Let Click handle a single tap; suppress Click only once key repeat actually begins.
					state.timer.startRepeat(REPEAT_INITIAL_DELAY, REPEAT_INTERVAL, function() {
						state.suppressNextClick = true;
						state.onTap();
					});
					state.handle = context.animations.track(state.timer);
				} else if (state.onLongPress != null) {
					state.timer.startOneShot(LONG_PRESS_DELAY, function() {
						state.suppressNextClick = true;
						var lp = state.onLongPress;
						if (lp != null) lp();
					});
					state.handle = context.animations.track(state.timer);
				}
			});
			modifier.on(UiEventKind.PointerMove, function(event) {
				if (state.handle == null || state.activePointer != event.pointerId) return;
				var root = builtRoot;
				if (root == null || root.resolved == null) return;
				var b = root.globalBounds();
				if (event.x < b.x - POINTER_SLOP || event.x > b.x + b.width + POINTER_SLOP
						|| event.y < b.y - POINTER_SLOP || event.y > b.y + b.height + POINTER_SLOP) {
					if (state.suppressNextClick) event.preventDefault();
					state.cancel();
					event.releasePointer();
				}
			});
			modifier.on(UiEventKind.PointerUp, function(event:haxeon.ui.core.UiEvent) {
				if (state.activePointer != event.pointerId) return;
				var root = builtRoot;
				var inside = false;
				if (root != null && root.resolved != null) {
					var b = root.globalBounds();
					inside = event.x >= b.x && event.x <= b.x + b.width && event.y >= b.y && event.y <= b.y + b.height;
				}
				if (inside) state.stopHold() else state.cancel();
				event.releasePointer();
			});
			modifier.on(UiEventKind.PointerCancel, function(event:haxeon.ui.core.UiEvent) {
				if (state.activePointer != event.pointerId) return;
				state.cancel();
				event.releasePointer();
			});
		}
		return context.build(button, modifier);
	}
}

private class TouchKeyHoldNode implements Stateful<TouchKeyHoldState> {
	public static final Kind = StyleType("touch-key-hold");
	final owner:TouchKeyButton;

	public function new(owner:TouchKeyButton) this.owner = owner;
	public function kind():StyleType return Kind;
	public function createState(context:BuildContext):TouchKeyHoldState return new TouchKeyHoldState();
	public function body(context:BuildContext, state:TouchKeyHoldState):ViewRoot
		return owner.buildButton(context, state);
}

private class TouchKeyHoldState implements Disposable {
	public var onTap:Void->Void = function() {};
	public var onLongPress:Null<Void->Void> = null;
	public var repeatable:Bool = false;
	public var activePointer:Int = -1;
	public var suppressNextClick:Bool = false;
	public var handle:Null<AnimationHandle> = null;
	public final timer = new TouchKeyTimerAnimation();

	public function new() {}

	public function stopHold():Void {
		activePointer = -1;
		timer.stop();
		if (handle != null) {
			handle.cancel();
			handle = null;
		}
	}

	public function cancel():Void {
		suppressNextClick = false;
		stopHold();
	}

	public function dispose():Void cancel();
}

private class TouchKeyTimerAnimation implements DelayedAnimation {
	var remaining:Float = 0.0;
	var interval:Float = 0.0;
	var active:Bool = false;
	var onFire:Null<Void->Void> = null;

	public function new() {}

	public function startRepeat(initialDelay:Float, repeatInterval:Float, callback:Void->Void):Void {
		remaining = initialDelay;
		interval = repeatInterval;
		onFire = callback;
		active = true;
	}

	public function startOneShot(delay:Float, callback:Void->Void):Void {
		remaining = delay;
		interval = 0.0;
		onFire = callback;
		active = true;
	}

	public function stop():Void {
		active = false;
		remaining = 0.0;
		interval = 0.0;
		onFire = null;
	}

	public function delaySeconds():Float
		return active && remaining > 0.0 ? remaining : 0.0;

	public function advance(deltaSeconds:Float):Bool {
		if (!active) return false;
		remaining -= deltaSeconds;
		if (remaining > 0.0) return true;
		var cb = onFire;
		if (interval > 0.0) {
			// Guard against huge frame jumps firing an unbounded burst.
			var fires = 0;
			while (active && remaining <= 0.0 && fires < 4) {
				remaining += interval;
				fires++;
				if (cb != null) cb();
			}
			if (remaining < 0.0) remaining = interval;
			return active;
		}
		active = false;
		onFire = null;
		if (cb != null) cb();
		return false;
	}
}
