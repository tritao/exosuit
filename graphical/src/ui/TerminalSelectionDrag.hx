package ui;

import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.animation.Animation;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.animation.AnimationScheduler.AnimationHandle;

/**
 * Keeps a terminal selection scrolling while the captured pointer stays near the top or bottom edge. A copy of the
 * adapter half of haxeon's text SelectionDragController, which haxeon keeps internal.
 */
class TerminalSelectionDrag implements Animation {
	var scheduler:Null<AnimationScheduler>;
	var active:Void->Bool = inactive;
	var geometry:Void->Null<ResolvedLayoutItem> = noGeometry;
	var selectAt:(Float, Float)->Void = noSelection;
	var scroll:Float->Bool = noScroll;
	var handle:Null<AnimationHandle>;
	var selectionPending = false;
	var x = 0.0;
	var y = 0.0;

	public function new() {}

	/** Sets what the drag scrolls and selects; each build configures it again. */
	public function configureAdapter(scheduler:AnimationScheduler, active:Void->Bool, geometry:Void->Null<ResolvedLayoutItem>,
			selectAt:(Float, Float)->Void, scroll:Float->Bool):Void {
		this.scheduler = scheduler;
		this.active = active;
		this.geometry = geometry;
		this.selectAt = selectAt;
		this.scroll = scroll;
	}

	/** Follows the pointer; scrolling starts near an edge and stops away from it. */
	public function update(x:Float, y:Float):Void {
		this.x = x;
		this.y = y;
		if (velocity() == 0.0) stop();
		else if ((handle == null || !handle.active) && scheduler != null) handle = scheduler.track(this);
	}

	function velocity():Float {
		var bounds = geometry();
		if (bounds == null || bounds.clipBounds.height <= 0.0) return 0.0;
		var clip = bounds.clipBounds;
		var margin = Math.min(clip.height / 4.0, 16.0);
		var distance = y < clip.y + margin ? y - clip.y - margin : y > clip.y + clip.height - margin
			? y - clip.y - clip.height + margin : 0.0;
		return Math.max(-600.0, Math.min(600.0, distance * 12.0));
	}

	public function advance(deltaSeconds:Float):Bool {
		if (!active()) return false;
		var speed = velocity();
		if (speed == 0.0) return false;
		if (deltaSeconds <= 0.0) return true;
		if (!scroll(speed * Math.min(deltaSeconds, 0.1))) {
			// Re-hit-test even at the scroll limit: the previous frame may have moved the rows under a still pointer.
			selectAt(x, y);
			return false;
		}
		selectionPending = true;
		return true;
	}

	/** Selects under the pointer once layout has resolved the scroll it made. */
	public function layoutResolved():Void {
		if (!selectionPending) return;
		selectionPending = false;
		if (active()) selectAt(x, y);
	}

	public function stop():Void {
		selectionPending = false;
		if (handle != null) handle.cancel();
		handle = null;
	}

	public function dispose():Void {
		stop();
		active = inactive;
		geometry = noGeometry;
		selectAt = noSelection;
		scroll = noScroll;
	}

	static function inactive():Bool return false;
	static function noGeometry():Null<ResolvedLayoutItem> return null;
	static function noSelection(_:Float, _:Float):Void {}
	static function noScroll(_:Float):Bool return false;
}
