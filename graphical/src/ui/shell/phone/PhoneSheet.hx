package ui.shell.phone;

import haxeon.platform.app.PlatformClock;
import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentX;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.LayoutStyle.LayoutDistribution;
import haxeon.ui.Length;
import haxeon.ui.Transform2D;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Key;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.gestures.GestureRecognizer.VelocityTracker;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityAction;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics.AccessibilityState;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.controls.SearchField;
import haxeon.ui.widgets.layout.Stack;
import haxeon.ui.widgets.layout.Stack.StackChild;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import std.reactive.Signal;

/** One item (or non-interactive section header) inside a `PhoneChoiceList` bottom sheet. */
typedef PhoneChoiceItem = {
	id:String,
	label:String,
	?detail:String,
	?depth:Int,
	?icon:IconName,
	?destructive:Bool,
	?header:Bool,
	?badge:String,
	?badgeTone:String
}

/** Optional action placed in a sheet's header (e.g. "Clear") or footer (e.g. "Done"). */
typedef PhoneSheetAction = {
	label:String,
	onTap:Void->Void
}

private class PhoneSheetDrag {
	public final dragY = new Signal<Float>(0.0);
	public final velocity = new VelocityTracker();
	public var dragStartY:Float = 0.0;
	public var dragging:Bool = false;
	public var pointerId:Int = -1;
	public function new() {}
}

/**
	Keyboard-safe, theme-aware bottom sheet for PhoneShell:
	- Elevated `SURFACE_RAISED` surface with 1dp `CARD_BORDER` top contour.
	- Combined handle + title drag zone with `VelocityTracker` dismiss (`dragY >= 80 || velocityY > 500`).
	- Drag transform isolated inside a `TrackedScope` so dragging never rebuilds choice rows at 60fps.
	- Optional header action ("Clear") and footer CTA ("Done") for multi-select sheets.
**/
class PhoneSheet implements View {
	static inline final MAX_HEIGHT_FRACTION:Float = 0.85;
	static inline final DISMISS_DRAG:Float = 80.0;
	static inline final DISMISS_VELOCITY:Float = 500.0;

	final key:String;
	final title:String;
	final content:View;
	final onDismiss:Void->Void;
	final safeHeight:Float;
	final headerAction:Null<PhoneSheetAction>;
	final footerAction:Null<PhoneSheetAction>;

	public function new(key:String, title:String, content:View, onDismiss:Void->Void, safeHeight:Float,
			?headerAction:PhoneSheetAction, ?footerAction:PhoneSheetAction) {
		this.key = key;
		this.title = title == null ? "" : title;
		this.content = content;
		this.onDismiss = onDismiss;
		this.safeHeight = safeHeight;
		this.headerAction = headerAction;
		this.footerAction = footerAction;
	}

	public function build(context:BuildContext):ViewRoot
		return context.buildKeyed(new Key("phone-sheet-" + key), new PhoneSheetBody(this));

	function makeDragModifier(drag:PhoneSheetDrag, focusable:Bool):RootModifier {
		var mod = new RootModifier();
		if (focusable) mod.focusable = true;
		mod.on(UiEventKind.PointerDown, function(event:UiEvent) {
			if (event.button != 0 || drag.dragging) return;
			drag.dragging = true;
			drag.pointerId = event.pointerId;
			drag.dragStartY = event.y;
			drag.velocity.reset();
			drag.velocity.add(PlatformClock.now(), event.x, event.y);
			event.capturePointer();
		});
		mod.on(UiEventKind.PointerMove, function(event:UiEvent) {
			if (!drag.dragging || event.pointerId != drag.pointerId) return;
			drag.velocity.add(PlatformClock.now(), event.x, event.y);
			drag.dragY.value = Math.max(0.0, event.y - drag.dragStartY);
		});
		mod.on(UiEventKind.PointerUp, function(event:UiEvent) {
			if (!drag.dragging || event.pointerId != drag.pointerId) return;
			drag.dragging = false;
			drag.pointerId = -1;
			event.releasePointer();
			drag.velocity.compute(PlatformClock.now());
			var dismiss = drag.dragY.value >= DISMISS_DRAG || drag.velocity.velocityY > DISMISS_VELOCITY;
			drag.dragY.value = 0.0;
			if (dismiss) {
				PhoneUi.triggerHaptic(0);
				onDismiss();
			}
		});
		mod.on(UiEventKind.PointerCancel, function(event:UiEvent) {
			if (!drag.dragging || event.pointerId != drag.pointerId) return;
			drag.dragging = false;
			drag.pointerId = -1;
			drag.dragY.value = 0.0;
			event.releasePointer();
		});
		return mod;
	}

	function buildBody(context:BuildContext, drag:PhoneSheetDrag):ViewRoot {
		var available = safeHeight > 0 ? safeHeight : context.viewportHeight;
		var maxHeight = Math.max(160.0, available * MAX_HEIGHT_FRACTION);

		var scrimMod = new RootModifier();
		scrimMod.semantics = new Semantics(AccessibilityRole.Button, "Dismiss", actions: AccessibilityAction.Activate);
		scrimMod.on(UiEventKind.Click, function(event:UiEvent) {
			onDismiss();
			event.stopPropagation();
		});
		scrimMod.on(UiEventKind.Activate, function(event:UiEvent) {
			onDismiss();
			event.stopPropagation();
		});
		var scrim = scrimMod.modify(PhoneUi.column("scrim", [], function(s) {
			s.width = LayoutAxis.grow();
			s.height = LayoutAxis.grow();
			s.background = Color.rgba(0.0, 0.0, 0.0, PhoneUi.DARK ? 0.58 : 0.44);
			return s;
		}));

		var handleBar = PhoneUi.column("bar", [], function(s) {
			s.width = LayoutAxis.fixed(36.0);
			s.height = LayoutAxis.fixed(4.0);
			s.background = PhoneUi.KEY_BORDER;
			s = PhoneUi.radius(s, 2.0);
			return s;
		});
		// First focusable in the sheet's focus trap so opening a sheet doesn't auto-pop the keyboard on a search field.
		var handle = makeDragModifier(drag, true).modify(PhoneUi.column("handle-area", [PhoneUi.kv("bar", handleBar)], function(s) {
			s.width = LayoutAxis.stretch();
			s.height = LayoutAxis.fixed(title.length > 0 ? 24.0 : 44.0);
			s.padding = new Insets(0.0, title.length > 0 ? 10.0 : 0.0, 0.0, 0.0);
			s.childAlignX = LayoutAlignmentX.Center;
			s.childDistribution = LayoutDistribution.Center;
			return s;
		}));

		var panelChildren:Array<Keyed> = [PhoneUi.kv("handle", handle)];
		if (title.length > 0 || headerAction != null) {
			var titleText = makeDragModifier(drag, false).modify(PhoneUi.row("title-drag", [
				PhoneUi.kv("t", PhoneUi.text(title, 17.0, PhoneUi.TEXT, true))
			], function(s) {
				s.width = LayoutAxis.grow();
				s.height = LayoutAxis.fit(44.0);
				s.padding = new Insets(16.0, 4.0, 8.0, 8.0);
				return s;
			}));
			var titleParts:Array<Keyed> = [PhoneUi.kv("title", titleText)];
			var hAction = headerAction;
			if (hAction != null) {
				var clearBtn = PhoneUi.row("header-act-row", [
					PhoneUi.kv("t", PhoneUi.text(hAction.label, 14.0, PhoneUi.ACCENT))
				], function(s) {
					s.height = LayoutAxis.fixed(44.0);
					s.padding = new Insets(12.0, 0.0, 16.0, 0.0);
					return s;
				});
				titleParts.push(PhoneUi.kv("header-act", PhoneUi.tappableFit("sheet-hdr-act", clearBtn, hAction.onTap, hAction.label, 8.0)));
			}
			panelChildren.push(PhoneUi.kv("title-row", PhoneUi.row("title-row", titleParts, function(s) {
				s.width = LayoutAxis.stretch();
				return s;
			})));
		}
		panelChildren.push(PhoneUi.kv("content", content));

		var fAction = footerAction;
		if (fAction != null) {
			var doneStyle = new LayoutStyle();
			doneStyle.width = LayoutAxis.stretch();
			doneStyle.height = LayoutAxis.fixed(44.0);
			doneStyle = PhoneUi.radius(doneStyle, 10.0);
			doneStyle.childDistribution = LayoutDistribution.Center;
			panelChildren.push(PhoneUi.kv("footer-rule", PhoneUi.rule("footer-rule", PhoneUi.RULE)));
			panelChildren.push(PhoneUi.kv("footer", PhoneUi.column("footer", [
				PhoneUi.kv("done", new Button(fAction.label, doneStyle, fAction.onTap, enabled: true, variant: ButtonVariant.Primary))
			], function(s) {
				s.width = LayoutAxis.stretch();
				s.padding = new Insets(16.0, 10.0, 16.0, 14.0);
				return s;
			})));
		}

		// Isolate drag translation inside a TrackedScope so dragging at 60fps never rebuilds PhoneSheet or choice rows.
		var dragPanel = new TrackedScope("sheet-drag-scope-" + key, function() {
			var dragOffset = drag.dragY.value;
			return PhoneUi.borderedColumn("panel", panelChildren, PhoneUi.CARD_BORDER, 1.0, function(s) {
				s.width = LayoutAxis.stretch();
				s.height = LayoutAxis.fit(0.0, maxHeight);
				s.background = PhoneUi.SURFACE_RAISED;
				s.radius = CornerRadii.top(16.0);
				s.clipVertical = true;
				s.clipHorizontal = true;
				if (dragOffset > 0.0) s.transform = Transform2D.translation(0.0, dragOffset);
				return s;
			});
		});

		var holderMod = new RootModifier();
		holderMod.hitTestSelf = false;
		var holder = holderMod.modify(PhoneUi.column("holder", [PhoneUi.kv("panel", dragPanel)], function(s) {
			s.width = LayoutAxis.grow();
			s.height = LayoutAxis.grow();
			s.childDistribution = LayoutDistribution.End;
			return s;
		}));

		var rootStyle = new LayoutStyle();
		rootStyle.width = LayoutAxis.grow();
		rootStyle.height = LayoutAxis.grow();
		var rootMod = new RootModifier();
		rootMod.hitTestSelf = false;
		rootMod.focusTrap = true;
		rootMod.semantics = new Semantics(AccessibilityRole.Dialog, title, states: AccessibilityState.Modal, actions: AccessibilityAction.Dismiss);
		rootMod.on(UiEventKind.KeyDown, function(event:UiEvent) {
			if (event.key == UiKey.Escape) {
				event.preventDefault();
				onDismiss();
			}
		});
		var stack = new Stack([
			new StackChild("scrim", scrim, 0.0, 0.0, 0, LayoutAxis.grow(), LayoutAxis.grow()),
			new StackChild("holder", holder, 0.0, 0.0, 1, LayoutAxis.grow(), LayoutAxis.grow())
		], rootStyle);
		return context.build(stack, rootMod);
	}
}

@:access(ui.shell.phone.PhoneSheet)
private struct PhoneSheetBody implements Stateful<PhoneSheetDrag> {
	public static final Kind = new StyleType("phone-sheet");
	final sheet:PhoneSheet;
	public function new(sheet:PhoneSheet) this.sheet = sheet;
	public function kind():StyleType return Kind;
	public function createState(context:BuildContext):PhoneSheetDrag return new PhoneSheetDrag();
	public function body(context:BuildContext, drag:PhoneSheetDrag):ViewRoot return sheet.buildBody(context, drag);
}

/**
	Theme-aware, keyboard-safe ChoiceList for PhoneShell:
	- Supports leading icons, destructive tint, non-interactive section headers, and trailing state badges.
**/
class PhoneChoiceList implements View {
	static inline final ROW_HEIGHT:Float = 52.0;
	static inline final INDENT_PER_DEPTH:Float = 16.0;

	final key:String;
	final items:Array<PhoneChoiceItem>;
	final selected:Array<String>;
	final multi:Bool;
	final onChange:Array<String>->Void;
	final searchPlaceholder:Null<String>;
	final safeHeight:Float;
	final hasFooter:Bool;

	public function new(key:String, items:Array<PhoneChoiceItem>, selected:Array<String>, multi:Bool,
			onChange:Array<String>->Void, ?searchPlaceholder:String, safeHeight:Float = 0.0, hasFooter:Bool = false) {
		this.key = key;
		this.items = items == null ? [] : items.copy();
		this.selected = selected == null ? [] : selected.copy();
		this.multi = multi;
		this.onChange = onChange;
		this.searchPlaceholder = searchPlaceholder;
		this.safeHeight = safeHeight;
		this.hasFooter = hasFooter;
	}

	public function build(context:BuildContext):ViewRoot
		return context.buildKeyed(new Key("phone-choices-" + key), new PhoneChoiceListBody(this));

	function isSelected(id:String):Bool return selected.indexOf(id) >= 0;

	function choose(id:String):Void {
		if (onChange == null) return;
		if (!multi) {
			onChange([id]);
			return;
		}
		var next = selected.copy();
		if (!next.remove(id)) next.push(id);
		onChange(next);
	}

	function buildBody(context:BuildContext, query:Signal<String>):ViewRoot {
		var searchable = searchPlaceholder != null && searchPlaceholder.length > 0;
		var needle = searchable ? query.value.toLowerCase() : "";

		var children:Array<Keyed> = [];
		if (searchable) {
			var fieldStyle = new LayoutStyle();
			fieldStyle.width = LayoutAxis.stretch();
			fieldStyle.height = LayoutAxis.fixed(44.0);
			fieldStyle.padding = new Insets(12.0, 0.0, 8.0, 0.0);
			fieldStyle.childGap = 8.0;
			fieldStyle.background = PhoneUi.CHIP;
			fieldStyle = PhoneUi.radius(fieldStyle, 10.0);
			var field = new SearchField(query.value, function(next:String) {
				query.value = next;
			}, fieldStyle, searchPlaceholder);
			children.push(PhoneUi.kv("search-wrap", PhoneUi.column("search-wrap", [PhoneUi.kv("field", field)], function(s) {
				s.width = LayoutAxis.stretch();
				s.padding = new Insets(16.0, 2.0, 16.0, 8.0);
				return s;
			})));
		}

		var rowViews:Array<Keyed> = [];
		var selectableCount = 0;
		for (item in items) {
			if (item.header == true) {
				if (needle.length > 0) continue;
				rowViews.push(PhoneUi.kv("hdr:" + item.id, buildHeader(item)));
				continue;
			}
			var matches = needle.length == 0
				|| item.label.toLowerCase().indexOf(needle) >= 0
				|| (item.detail != null && item.detail.toLowerCase().indexOf(needle) >= 0);
			if (!matches) continue;
			selectableCount++;
			rowViews.push(PhoneUi.kv("item:" + item.id, buildRow(item)));
		}
		if (selectableCount == 0) {
			rowViews.push(PhoneUi.kv("empty", PhoneUi.column("empty", [
				PhoneUi.kv("t", PhoneUi.text("No matches", 14.0, PhoneUi.SECONDARY))
			], function(s) {
				s.width = LayoutAxis.stretch();
				s.padding = new Insets(16.0, 16.0, 16.0, 16.0);
				return s;
			})));
		}
		rowViews.push(PhoneUi.kv("bottom-pad", PhoneUi.filler("bottom-pad", hasFooter ? 6.0 : 14.0)));

		var available = safeHeight > 0 ? safeHeight : context.viewportHeight;
		var chrome = 100.0 + (searchable ? 56.0 : 0.0) + (hasFooter ? 68.0 : 0.0);
		var maxListHeight = Math.max(120.0, Math.min(available * 0.65, available * 0.85 - chrome));

		var scrollStyle = new LayoutStyle();
		scrollStyle.width = LayoutAxis.stretch();
		scrollStyle.height = LayoutAxis.fit(0.0, maxListHeight);
		var list = PhoneUi.column("rows", rowViews, function(s) {
			s.width = LayoutAxis.stretch();
			return s;
		});
		children.push(PhoneUi.kv("scroll", new ScrollView(list, scrollStyle, ScrollAxis.Vertical)));

		return context.build(PhoneUi.column("choice-list", children, function(s) {
			s.width = LayoutAxis.stretch();
			return s;
		}));
	}

	function buildHeader(item:PhoneChoiceItem):View {
		var parts:Array<Keyed> = [
			PhoneUi.kv("label", PhoneUi.text(item.label.toUpperCase(), 11.5, PhoneUi.SECTION, true, 0.7))
		];
		if (item.detail != null && item.detail.length > 0) {
			var online = item.detail == "online";
			parts.push(PhoneUi.kv("detail", PhoneUi.text(item.detail, 11.5, online ? PhoneUi.ONLINE_TEXT : PhoneUi.MUTED)));
		}
		return PhoneUi.row("hdr-" + item.id, parts, function(s) {
			s.width = LayoutAxis.stretch();
			s.padding = new Insets(16.0, 12.0, 16.0, 4.0);
			s.childGap = 8.0;
			return s;
		});
	}

	function buildRow(item:PhoneChoiceItem):View {
		var chosen = isSelected(item.id);
		var danger = item.destructive == true;
		var depth = item.depth == null || item.depth < 0 ? 0 : item.depth;
		var parts:Array<Keyed> = [];
		if (multi) {
			var box = PhoneUi.column("box", chosen ? [PhoneUi.kv("tick", new Icon(IconName.Check, Length.px(14.0), PhoneUi.WHITE))] : [], function(s) {
				s.width = LayoutAxis.fixed(20.0);
				s.height = LayoutAxis.fixed(20.0);
				s.childAlignX = LayoutAlignmentX.Center;
				s.childAlignY = LayoutAlignmentY.Center;
				s.childDistribution = LayoutDistribution.Center;
				s.background = chosen ? PhoneUi.ACCENT : PhoneUi.CHIP;
				s = PhoneUi.radius(s, 5.0);
				return s;
			});
			parts.push(PhoneUi.kv("check", box));
		} else if (item.icon != null) {
			var iconColor = danger ? PhoneUi.DANGER : (chosen ? PhoneUi.ACCENT : PhoneUi.SECONDARY);
			parts.push(PhoneUi.kv("icon", new Icon(item.icon, Length.px(18.0), iconColor)));
		}
		var labelColor = danger ? PhoneUi.DANGER : (chosen && !multi ? PhoneUi.ACCENT : PhoneUi.TEXT);
		var textLines:Array<Keyed> = [
			PhoneUi.kv("label", PhoneUi.text(item.label, 15.5, labelColor, true))
		];
		if (item.detail != null && item.detail.length > 0)
			textLines.push(PhoneUi.kv("detail", PhoneUi.text(item.detail, 12.5, PhoneUi.SECONDARY, true)));
		parts.push(PhoneUi.kv("texts", PhoneUi.column("texts", textLines, function(s) {
			s.width = LayoutAxis.grow();
			s.childGap = 2.0;
			s.clipHorizontal = true;
			return s;
		})));
		if (item.badge != null && item.badge.length > 0) {
			var fill = item.badgeTone == "attention" ? PhoneUi.ATTENTION_TINT : item.badgeTone == "working" ? PhoneUi.ACCENT_TINT : PhoneUi.CHIP;
			var ink = item.badgeTone == "attention" ? PhoneUi.ATTENTION_TEXT : item.badgeTone == "working" ? PhoneUi.ACCENT_DARK : PhoneUi.SECONDARY;
			parts.push(PhoneUi.kv("badge", PhoneUi.badge("b", item.badge, fill, ink)));
		}
		if (!multi && chosen)
			parts.push(PhoneUi.kv("selected", new Icon(IconName.Check, Length.px(18.0), PhoneUi.ACCENT)));
		var row = PhoneUi.row("row", parts, function(s) {
			s.width = LayoutAxis.stretch();
			s.height = LayoutAxis.fit(ROW_HEIGHT);
			s.childGap = 12.0;
			s.padding = new Insets(16.0 + INDENT_PER_DEPTH * depth, 8.0, 16.0, 8.0);
			return s;
		});
		var itemId = item.id;
		return PhoneUi.tappable("tap-" + itemId, row, function() choose(itemId), null, item.label);
	}
}

@:access(ui.shell.phone.PhoneChoiceList)
private struct PhoneChoiceListBody implements Stateful<Signal<String>> {
	public static final Kind = new StyleType("phone-choices");
	final list:PhoneChoiceList;
	public function new(list:PhoneChoiceList) this.list = list;
	public function kind():StyleType return Kind;
	public function createState(context:BuildContext):Signal<String> return new Signal<String>("");
	public function body(context:BuildContext, query:Signal<String>):ViewRoot return list.buildBody(context, query);
}

/**
	Sleek filter chip: 34dp visual pill centered inside a 44dp hit target, with a tight 32x44 clear button when active.
**/
class PhoneChip implements View {
	final key:String;
	final label:String;
	final onClick:Void->Void;
	final active:Bool;
	final chevron:Bool;
	final onClear:Null<Void->Void>;

	public function new(key:String, label:String, onClick:Void->Void, active:Bool = false, chevron:Bool = false, ?onClear:Void->Void) {
		this.key = key;
		this.label = label;
		this.onClick = onClick;
		this.active = active;
		this.chevron = chevron;
		this.onClear = onClear;
	}

	public function build(context:BuildContext):ViewRoot
		return context.buildKeyed(new Key("phone-chip-" + key), new PhoneChipBody(this));

	function buildBody(context:BuildContext):ViewRoot {
		var fg = active ? PhoneUi.CHIP_ACTIVE_TEXT : PhoneUi.TEXT;
		var parts:Array<Keyed> = [PhoneUi.kv("label", PhoneUi.text(label, 13.5, fg))];
		var clearAction = onClear;
		if (clearAction != null) {
			var clearTint = active
				? (PhoneUi.DARK ? Color.rgba(0.0, 0.0, 0.0, 0.14) : Color.rgba(1.0, 1.0, 1.0, 0.18))
				: (PhoneUi.DARK ? Color.rgba(1.0, 1.0, 1.0, 0.10) : Color.rgba(0.0, 0.0, 0.0, 0.08));
			var circle = PhoneUi.tile("clear-circle", 22.0, 11.0, clearTint, new Icon(IconName.Close, Length.px(12.0), fg));
			var clearBox = PhoneUi.column("clear-box", [PhoneUi.kv("c", circle)], function(s) {
				s.width = LayoutAxis.fixed(32.0);
				s.height = LayoutAxis.fixed(44.0);
				s.childAlignX = LayoutAlignmentX.Center;
				s.childAlignY = LayoutAlignmentY.Center;
				s.childDistribution = LayoutDistribution.Center;
				return s;
			});
			var clearMod = new RootModifier();
			clearMod.focusable = true;
			clearMod.semantics = new Semantics(AccessibilityRole.Button, "Clear " + label, actions: AccessibilityAction.Activate);
			clearMod.on(UiEventKind.Click, function(event:UiEvent) {
				event.stopPropagation();
				clearAction();
			});
			clearMod.on(UiEventKind.Activate, function(event:UiEvent) {
				event.stopPropagation();
				clearAction();
			});
			parts.push(PhoneUi.kv("clear", clearMod.modify(clearBox)));
		} else if (chevron) {
			parts.push(PhoneUi.kv("chev", new Icon(IconName.ChevronDown, Length.px(13.0), active ? fg : PhoneUi.SECONDARY)));
		}
		var pill = PhoneUi.row("pill-" + key, parts, function(s) {
			s.height = LayoutAxis.fixed(34.0);
			s.padding = new Insets(12.0, 0.0, clearAction != null ? 2.0 : 10.0, 0.0);
			s.childGap = 5.0;
			s.background = active ? PhoneUi.CHIP_ACTIVE : PhoneUi.CHIP;
			s = PhoneUi.radius(s, 17.0);
			return s;
		});
		var hitTarget = PhoneUi.row("hit-" + key, [PhoneUi.kv("pill", pill)], function(s) {
			s.height = LayoutAxis.fixed(44.0);
			return s;
		});
		var mod = new RootModifier();
		mod.focusable = true;
		mod.semantics = new Semantics(AccessibilityRole.Button, label,
			states: active ? AccessibilityState.Selected : AccessibilityState.empty(),
			actions: AccessibilityAction.Activate);
		mod.on(UiEventKind.Click, function(_:UiEvent) onClick());
		mod.on(UiEventKind.Activate, function(_:UiEvent) onClick());
		return context.build(hitTarget, mod);
	}
}

@:access(ui.shell.phone.PhoneChip)
private struct PhoneChipBody implements Component {
	public static final Kind = new StyleType("phone-chip");
	final chip:PhoneChip;
	public function new(chip:PhoneChip) this.chip = chip;
	public function kind():StyleType return Kind;
	public function body(context:BuildContext):ViewRoot return chip.buildBody(context);
}
