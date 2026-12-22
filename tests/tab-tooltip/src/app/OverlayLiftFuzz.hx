package app;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.Rect;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Shared;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Stack;
import haxeon.ui.widgets.layout.Stack.StackChild;
import haxeon.ui.widgets.overlays.Tooltip;
import haxeon.ui.widgets.overlays.Tooltip.TooltipHoverGroup;
import haxeon.ui.widgets.overlays.Tooltip.TooltipOverlayHost;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;
import ui.TabTooltip;

/**
	The window's shape for tooltips: ExosuitApp hosts everything in a LiftedTooltipHost (haxeon's TooltipOverlayHost), which lifts every tooltip out of
	its anchor to the end of the window's tree, and the panels are component scopes that run again alone (status bar, tabs,
	workbench). A tooltip's layout anchor must name a node before it; this drives random full builds, scopes running alone,
	shown tooltips and changing item lists, and fails on the first frame the layout refuses.
**/
class OverlayLiftFuzz {
	public static function run(fonts:haxeon.ui.FontCollection, frames:Int, seed:Int, haxeonHost:Bool = false):Null<String> {
		var session = haxeon.ui.LayoutSession.create();
		var light = ui.ExosuitPalette.theme(false);
		var context = new haxeon.ui.core.UiContext(session, fonts, light);
		context.setStyleSheet(ui.ExosuitPalette.styleSheet(light, false));
		var state = new FuzzState(4);
		var random = new Random(seed);
		var root = new FuzzRoot(state, 0, haxeonHost);
		var failure:Null<String> = null;
		for (frame in 0...frames) {
			var op = random.next(10);
			var panel = random.next(state.panels.length);
			switch op {
				case 0, 1: state.panels[panel].revision.value++; // the panel's scope runs again alone
				case 2: state.panels[panel].count.value = 1 + random.next(6);
				case 3: state.panels[panel].shown.value = random.next(3) == 0 ? null : "tip-" + random.next(6);
				case 4: root = new FuzzRoot(state, root.revision + 1, haxeonHost); // a full window build
				case 5: state.panels[panel].message.value = random.next(2) == 0;
				default:
			}
			var layout = new LayoutFrame(900, 600);
			layout.deltaSeconds = 1 / 60;
			try {
				context.submit(root, layout);
			} catch (error:Dynamic) {
				failure = 'frame $frame (op $op, panel $panel): ' + Std.string(error);
				break;
			}
		}
		context.dispose();
		session.dispose();
		return failure;
	}
}

private class Random {
	var state:Int;
	public function new(seed:Int) state = seed == 0 ? 1 : seed;
	public function next(bound:Int):Int {
		state ^= state << 13;
		state ^= state >>> 17;
		state ^= state << 5;
		return ((state & 0x7fffffff) % bound);
	}
}

private class PanelState {
	public final revision = new Signal<Int>(0);
	public final count = new Signal<Int>(3);
	public final shown = new Signal<Null<String>>(null);
	public final message = new Signal<Bool>(false);
	public function new() {}
}

private class FuzzState {
	public final panels:Array<PanelState> = [];
	public function new(count:Int) for (_ in 0...count) panels.push(new PanelState());
}

/** The window root: a component, equal to the last while its revision is (ExosuitRoot). */
private struct FuzzRoot implements Component implements Equatable {
	public static final Kind = StyleType("fuzz-root");
	final state:Shared<FuzzState>;
	public final revision:Int;
	final haxeonHost:Bool;
	public function new(state:FuzzState, revision:Int, haxeonHost:Bool) {
		this.state = new Shared(state);
		this.revision = revision;
		this.haxeonHost = haxeonHost;
	}
	public function kind():StyleType return Kind;
	public function body(context:BuildContext):ViewRoot {
		var rows:Array<Keyed> = [];
		for (index in 0...state.value.panels.length) rows.push(new Keyed("panel-" + index, new FuzzPanel(state.value.panels[index], index)));
		var main = new Column(rows);
		var layers = [new StackChild("main", main, 0, 0, 0, LayoutAxis.grow(), LayoutAxis.grow())];
		var stack = new Stack(layers);
		var host:View = haxeonHost ? new TooltipOverlayHost(stack) : new ui.LiftedTooltipHost(stack);
		return host.build(context);
	}
}

/** A panel in its own scope, which runs again alone when a signal it reads moves. */
private class FuzzPanel implements View {
	final state:PanelState;
	final index:Int;
	public function new(state:PanelState, index:Int) {
		this.state = state;
		this.index = index;
	}
	public function build(context:BuildContext):ViewRoot {
		var state = this.state, index = this.index;
		return new TrackedScope("fuzz-panel-scope", function():View return new FuzzPanelBody(state, index)).build(context);
	}
}

private class FuzzHoverState implements Disposable {
	public final hover:TooltipHoverGroup;
	public function new(hover:TooltipHoverGroup) this.hover = hover;
	public function dispose():Void hover.dispose();
}

private struct FuzzPanelBody implements Stateful<FuzzHoverState> implements Equatable {
	public static final Kind = StyleType("fuzz-panel-body");
	final state:Shared<PanelState>;
	final index:Int;
	public function new(state:PanelState, index:Int) {
		this.state = new Shared(state);
		this.index = index;
	}
	public function kind():StyleType return Kind;
	public function createState(context:BuildContext):FuzzHoverState
		return new FuzzHoverState(new TooltipHoverGroup(context.animations, function(_) {}, 0.0));
	public function body(context:BuildContext, hoverState:FuzzHoverState):ViewRoot {
		var panelState = state.value;
		panelState.revision.value;
		var count = panelState.count.value, shown = panelState.shown.value, message = panelState.message.value;
		var hover = hoverState.hover;
		var bounds = function() return new Rect(0, 0, context.viewportWidth, context.viewportHeight);
		var items:Array<Keyed> = [];
		for (item in 0...count) {
			var key = "tip-" + item;
			items.push(new Keyed(key, new TabTooltip(key, new Text("item " + item), new Text("tooltip " + item), bounds, 0.0,
				Below, hover, shown == key)));
		}
		// As the status bar's message slot: one key or another in the same place.
		var slot = message ? new TabTooltip("notification", new Text("note"), new Text("a notification"), bounds, 0.0, Above,
			fillAnchor: true) : new TabTooltip("language", new Text("lang"), new Text("the language"), bounds, 0.0, Above,
			fillAnchor: true);
		items.push(new Keyed("slot", slot));
		items.push(new Keyed("plain", new Tooltip(new Text("plain"), new Text("plain tooltip"), 0.0, 28.0)));
		return new Row(items).build(context);
	}
}
