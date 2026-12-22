package ui.shell.phone;

import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.Length;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentX;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.LayoutStyle.LayoutDistribution;
import haxeon.ui.LayoutStyle.LayoutPositioning;
import haxeon.ui.TextStyle.TextAlignment;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.gestures.GestureRecognizer;
import haxeon.ui.widgets.GestureDetector;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityAction;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.style.Decoration.BorderDecoration;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;

/** The phone design tokens (docs/phone-ui/CONTRACTS.md) and the shared view builders every phone screen uses. */
class PhoneUi {
	public static var DARK:Bool = false;

	public static var GROUND = Color.fromBytes(0xf4, 0xf5, 0xf7);
	public static var SURFACE = Color.fromBytes(0xff, 0xff, 0xff);
	public static var SURFACE_RAISED = Color.fromBytes(0xff, 0xff, 0xff);
	public static var SURFACE_PRESSED = Color.fromBytes(0xee, 0xf0, 0xf4);
	public static var TEXT = Color.fromBytes(0x16, 0x18, 0x1d);
	public static var SECONDARY = Color.fromBytes(0x55, 0x5b, 0x66);
	public static var MUTED = Color.fromBytes(0x8a, 0x90, 0x9b);
	public static var SECTION = Color.fromBytes(0x3d, 0x42, 0x4b);
	public static var RULE = Color.fromBytes(0xe2, 0xe4, 0xe9);
	public static var RULE_SOFT = Color.fromBytes(0xec, 0xee, 0xf2);
	public static var CARD_BORDER = Color.fromBytes(0xe2, 0xe4, 0xe9);
	public static var ACCENT = Color.fromBytes(0x2f, 0x55, 0xc7);
	public static var ACCENT_TINT = Color.fromBytes(0xe8, 0xed, 0xfb);
	public static var ACCENT_DARK = Color.fromBytes(0x1f, 0x3f, 0x9e);
	public static var ATTENTION = Color.fromBytes(0xd9, 0x77, 0x06);
	public static var ATTENTION_TEXT = Color.fromBytes(0x8a, 0x4b, 0x00);
	public static var ATTENTION_TINT = Color.fromBytes(0xff, 0xf1, 0xdc);
	public static var IDLE = Color.fromBytes(0x9a, 0xa0, 0xaa);
	public static var ONLINE = Color.fromBytes(0x1a, 0x7f, 0x4b);
	public static var ONLINE_TEXT = Color.fromBytes(0x1a, 0x6b, 0x41);
	public static var ONLINE_TINT = Color.fromBytes(0xe7, 0xf6, 0xee);
	public static var DANGER = Color.fromBytes(0xb4, 0x23, 0x18);
	public static var DANGER_TINT = Color.fromBytes(0xfe, 0xe4, 0xe2);
	public static var CHIP = Color.fromBytes(0xec, 0xee, 0xf2);
	public static var CHIP_ACTIVE = Color.fromBytes(0x16, 0x18, 0x1d);
	public static var CHIP_ACTIVE_TEXT = Color.fromBytes(0xff, 0xff, 0xff);
	public static var KEY_BG = Color.fromBytes(0xff, 0xff, 0xff);
	public static var KEY_BORDER = Color.fromBytes(0xd5, 0xd8, 0xde);
	public static var WHITE = Color.fromBytes(0xff, 0xff, 0xff);
	public static var SNACK_BG = Color.fromBytes(0x16, 0x18, 0x1d);
	public static var SNACK_TEXT = Color.fromBytes(0xff, 0xff, 0xff);
	public static var SNACK_ACTION = Color.fromBytes(0x9d, 0xb4, 0xff);

	public static inline final HAPTIC_TAP:Int = 0;
	public static inline final HAPTIC_TICK:Int = 1;
	public static inline final HAPTIC_LONG_PRESS:Int = 2;
	public static inline final HAPTIC_CONFIRM:Int = 3;
	public static inline final HAPTIC_REJECT:Int = 4;

	/** Optional host haptic callback (see HAPTIC_* constants matching ExosuitActivity.kt). Wired by Android host without importing Android code here. */
	public static var haptic:Null<Int->Void> = null;

	public static inline function triggerHaptic(kind:Int = HAPTIC_TAP):Void {
		var fn = haptic;
		if (fn != null) fn(kind);
	}

	static var lastTokens:Null<haxeon.ui.theme.ThemeTokens> = null;
	static var lastDark:Null<Bool> = null;

	/** Resolves calibrated phone palette tokens, short-circuiting when unchanged so builds incur zero per-frame allocations. */
	public static function syncTheme(tokens:haxeon.ui.theme.ThemeTokens, dark:Bool):Void {
		if (tokens == null) return;
		if (tokens == lastTokens && lastDark == dark) return;
		lastTokens = tokens;
		lastDark = dark;
		DARK = dark;
		if (dark) {
			GROUND = Color.fromBytes(0x12, 0x13, 0x16);
			SURFACE = Color.fromBytes(0x1c, 0x1d, 0x22);
			SURFACE_RAISED = Color.fromBytes(0x24, 0x26, 0x2d);
			SURFACE_PRESSED = Color.fromBytes(0x28, 0x2a, 0x33);
			TEXT = Color.fromBytes(0xec, 0xee, 0xf2);
			SECONDARY = Color.fromBytes(0x9c, 0xa0, 0xab);
			MUTED = Color.fromBytes(0x6c, 0x70, 0x7d);
			SECTION = Color.fromBytes(0xa6, 0xaa, 0xb6);
			RULE = Color.rgba(1.0, 1.0, 1.0, 0.09);
			RULE_SOFT = Color.rgba(1.0, 1.0, 1.0, 0.055);
			CARD_BORDER = Color.rgba(1.0, 1.0, 1.0, 0.08);
			ACCENT = Color.fromBytes(0x6e, 0x9b, 0xff);
			ACCENT_TINT = Color.rgba(0x6e / 255.0, 0x9b / 255.0, 1.0, 0.16);
			ACCENT_DARK = Color.fromBytes(0xa9, 0xc4, 0xff);
			ATTENTION = Color.fromBytes(0xf5, 0x9e, 0x0b);
			ATTENTION_TEXT = Color.fromBytes(0xfb, 0xbf, 0x24);
			ATTENTION_TINT = Color.rgba(0xf5 / 255.0, 0x9e / 255.0, 0x0b / 255.0, 0.16);
			IDLE = Color.fromBytes(0x6c, 0x70, 0x7d);
			ONLINE = Color.fromBytes(0x34, 0xd3, 0x99);
			ONLINE_TEXT = Color.fromBytes(0x6e, 0xe7, 0xb7);
			ONLINE_TINT = Color.rgba(0x34 / 255.0, 0xd3 / 255.0, 0x99 / 255.0, 0.16);
			DANGER = Color.fromBytes(0xf8, 0x71, 0x71);
			DANGER_TINT = Color.rgba(0xf8 / 255.0, 0x71 / 255.0, 0x71 / 255.0, 0.16);
			CHIP = Color.fromBytes(0x26, 0x28, 0x30);
			CHIP_ACTIVE = Color.fromBytes(0xec, 0xee, 0xf2);
			CHIP_ACTIVE_TEXT = Color.fromBytes(0x12, 0x13, 0x16);
			KEY_BG = Color.fromBytes(0x2a, 0x2d, 0x36);
			KEY_BORDER = Color.rgba(1.0, 1.0, 1.0, 0.12);
			WHITE = Color.fromBytes(0xff, 0xff, 0xff);
			SNACK_BG = Color.fromBytes(0x2c, 0x2f, 0x3a);
			SNACK_TEXT = Color.fromBytes(0xf4, 0xf5, 0xf7);
			SNACK_ACTION = Color.fromBytes(0x8c, 0xae, 0xff);
		} else {
			GROUND = Color.fromBytes(0xf4, 0xf5, 0xf7);
			SURFACE = Color.fromBytes(0xff, 0xff, 0xff);
			SURFACE_RAISED = Color.fromBytes(0xff, 0xff, 0xff);
			SURFACE_PRESSED = Color.fromBytes(0xee, 0xf0, 0xf4);
			TEXT = Color.fromBytes(0x16, 0x18, 0x1d);
			SECONDARY = Color.fromBytes(0x55, 0x5b, 0x66);
			MUTED = Color.fromBytes(0x8a, 0x90, 0x9b);
			SECTION = Color.fromBytes(0x3d, 0x42, 0x4b);
			RULE = Color.fromBytes(0xe2, 0xe4, 0xe9);
			RULE_SOFT = Color.fromBytes(0xec, 0xee, 0xf2);
			CARD_BORDER = Color.fromBytes(0xe2, 0xe4, 0xe9);
			ACCENT = Color.fromBytes(0x2f, 0x55, 0xc7);
			ACCENT_TINT = Color.fromBytes(0xe8, 0xed, 0xfb);
			ACCENT_DARK = Color.fromBytes(0x1f, 0x3f, 0x9e);
			ATTENTION = Color.fromBytes(0xd9, 0x77, 0x06);
			ATTENTION_TEXT = Color.fromBytes(0x8a, 0x4b, 0x00);
			ATTENTION_TINT = Color.fromBytes(0xff, 0xf1, 0xdc);
			IDLE = Color.fromBytes(0x9a, 0xa0, 0xaa);
			ONLINE = Color.fromBytes(0x1a, 0x7f, 0x4b);
			ONLINE_TEXT = Color.fromBytes(0x1a, 0x6b, 0x41);
			ONLINE_TINT = Color.fromBytes(0xe7, 0xf6, 0xee);
			DANGER = Color.fromBytes(0xb4, 0x23, 0x18);
			DANGER_TINT = Color.fromBytes(0xfe, 0xe4, 0xe2);
			CHIP = Color.fromBytes(0xec, 0xee, 0xf2);
			CHIP_ACTIVE = Color.fromBytes(0x16, 0x18, 0x1d);
			CHIP_ACTIVE_TEXT = Color.fromBytes(0xff, 0xff, 0xff);
			KEY_BG = Color.fromBytes(0xff, 0xff, 0xff);
			KEY_BORDER = Color.fromBytes(0xd5, 0xd8, 0xde);
			WHITE = Color.fromBytes(0xff, 0xff, 0xff);
			SNACK_BG = Color.fromBytes(0x16, 0x18, 0x1d);
			SNACK_TEXT = Color.fromBytes(0xff, 0xff, 0xff);
			SNACK_ACTION = Color.fromBytes(0x9d, 0xb4, 0xff);
		}
	}

	public static function kv(key:String, view:View):Keyed return new Keyed(key, view);

	public static function radius(style:LayoutStyle, value:Float):LayoutStyle {
		style.radius = CornerRadii.all(value);
		return style;
	}

	/** Single-line text; `grow` lets it take the rest of its row and clip. */
	public static function text(value:String, size:Float, color:Color, grow:Bool = false, letterSpacing:Float = 0.0):Text {
		var style = new LayoutStyle();
		if (grow) {
			style.width = LayoutAxis.grow();
			style.clipHorizontal = true;
		}
		return new Text(value, style, color, new TextStyleOverride(fontSize: Length.px(size),
			letterSpacing: letterSpacing == 0.0 ? null : Length.px(letterSpacing), wrap: TextWrap.None, color: color));
	}

	/** Multi-line wrapped text that never clips off the right edge of a phone viewport. */
	public static function wrapText(value:String, size:Float, color:Color, ?align:TextAlignment, ?font:FontFamily, letterSpacing:Float = 0.0,
			?lineHeight:Float):Text {
		var style = new LayoutStyle();
		style.width = LayoutAxis.stretch();
		return new Text(value, style, color, new TextStyleOverride(font: font, fontSize: Length.px(size),
			letterSpacing: letterSpacing == 0.0 ? null : Length.px(letterSpacing), wrap: TextWrap.WordCharacter,
			alignment: align, lineHeight: lineHeight == null ? null : Length.px(lineHeight), color: color));
	}

	/** Monospace text (e.g. pairing verification codes). */
	public static function monoText(value:String, size:Float, color:Color, ?align:TextAlignment, letterSpacing:Float = 0.0):Text {
		var style = new LayoutStyle();
		if (align != null) style.width = LayoutAxis.stretch();
		return new Text(value, style, color, new TextStyleOverride(font: FontFamily.Monospace, fontSize: Length.px(size),
			letterSpacing: letterSpacing == 0.0 ? null : Length.px(letterSpacing), wrap: TextWrap.None,
			alignment: align, color: color));
	}

	/**
		Vertical container. `LayoutStyle` is a value-type struct in Haxeon, so `configure` MUST return the mutated struct!
	**/
	public static function column(key:String, children:Array<Keyed>, ?configure:LayoutStyle->LayoutStyle):Column {
		var style = new LayoutStyle();
		if (configure != null) style = configure(style);
		return new Column(children, style);
	}

	/**
		Horizontal container with centered vertical cross-axis alignment. `configure` MUST return the mutated `LayoutStyle`.
	**/
	public static function row(key:String, children:Array<Keyed>, ?configure:LayoutStyle->LayoutStyle):Row {
		var style = new LayoutStyle();
		style.childAlignY = LayoutAlignmentY.Center;
		if (configure != null) style = configure(style);
		return new Row(children, style);
	}

	/** A vertical container with a crisp inset `BorderDecoration` matching its corner radii. */
	public static function borderedColumn(key:String, children:Array<Keyed>, borderColor:Color, borderWidth:Float = 1.0,
			?configure:LayoutStyle->LayoutStyle):View {
		var style = new LayoutStyle();
		style.direction = LayoutDirection.TopToBottom;
		if (configure != null) style = configure(style);
		return new PhoneBorderedBox(key, children, style, borderColor, borderWidth);
	}

	/** A horizontal container with a crisp inset `BorderDecoration` matching its corner radii. */
	public static function borderedRow(key:String, children:Array<Keyed>, borderColor:Color, borderWidth:Float = 1.0,
			?configure:LayoutStyle->LayoutStyle):View {
		var style = new LayoutStyle();
		style.direction = LayoutDirection.LeftToRight;
		style.childAlignY = LayoutAlignmentY.Center;
		if (configure != null) style = configure(style);
		return new PhoneBorderedBox(key, children, style, borderColor, borderWidth);
	}

	/** A one-pixel divider. */
	public static function rule(key:String, ?color:Color):View
		return column(key, [], function(s) {
			s.width = LayoutAxis.stretch();
			s.height = LayoutAxis.fixed(1);
			s.background = color == null ? RULE : color;
			return s;
		});

	/** An inset one-pixel divider with a surface-matched left gutter (for list rows). */
	public static function insetRule(key:String, leftInset:Float, ?color:Color, ?gutterBg:Color):View
		return column(key, [kv("line", rule("line", color == null ? RULE_SOFT : color))], function(s) {
			s.width = LayoutAxis.stretch();
			s.padding = new Insets(leftInset, 0, 0, 0);
			s.background = gutterBg == null ? SURFACE : gutterBg;
			return s;
		});

	public static function dot(key:String, color:Color, size:Float = 8.0):View
		return column(key, [], function(s) {
			s.width = LayoutAxis.fixed(size);
			s.height = LayoutAxis.fixed(size);
			s.background = color;
			s = radius(s, size * 0.5);
			return s;
		});

	/** A hollow circular ring dot (e.g. dead/revoked machine pairings). */
	public static function ringDot(key:String, size:Float, strokeColor:Color, fillColor:Color, strokeWidth:Float = 2.0):View
		return borderedColumn(key, [], strokeColor, strokeWidth, function(s) {
			s.width = LayoutAxis.fixed(size);
			s.height = LayoutAxis.fixed(size);
			s.background = fillColor;
			s = radius(s, size * 0.5);
			return s;
		});

	/** Crisp 3-dot vertical overflow vector glyph (`⋮`) without font metric drift. */
	public static function moreIcon(key:String, color:Color):View
		return column(key, [
			kv("d1", dot("d1", color, 3.5)),
			kv("d2", dot("d2", color, 3.5)),
			kv("d3", dot("d3", color, 3.5))
		], function(s) {
			s.childGap = 3.0;
			s.childAlignX = LayoutAlignmentX.Center;
			s.childDistribution = LayoutDistribution.Center;
			return s;
		});

	public static function filler(key:String, height:Float):View
		return column(key, [], function(s) {
			s.width = LayoutAxis.stretch();
			s.height = LayoutAxis.fixed(height);
			return s;
		});

	/** A square or round coloured box with one centred child. */
	public static function tile(key:String, size:Float, round:Float, fill:Color, child:View):View
		return column(key, [kv("c", child)], function(s) {
			s.width = LayoutAxis.fixed(size);
			s.height = LayoutAxis.fixed(size);
			s.background = fill;
			s = radius(s, round);
			s.childAlignX = LayoutAlignmentX.Center;
			s.childDistribution = LayoutDistribution.Center;
			return s;
		});

	/** A small rounded label (state badge). */
	public static function badge(key:String, label:String, fill:Color, ink:Color):View
		return row(key, [kv("t", text(label, 11.5, ink))], function(s) {
			s.padding = new Insets(8, 3, 8, 3);
			s.background = fill;
			s = radius(s, 10);
			return s;
		});

	/** A non-interactive pill. */
	public static function pill(key:String, label:String, fill:Color, ink:Color, size:Float, padX:Float, padY:Float, round:Float):View
		return row(key, [kv("t", text(label, size, ink))], function(s) {
			s.padding = new Insets(padX, padY, padX, padY);
			s.background = fill;
			s = radius(s, round);
			return s;
		});

	/** Centered flagship empty state with 48x48 icon tile, 17dp title, wrapped description, and optional 44dp CTA pill. */
	public static function emptyCard(key:String, iconName:IconName, iconTint:Color, iconInk:Color, title:String, description:String,
			?ctaLabel:String, ?ctaAction:Void->Void, ctaPrimary:Bool = false):View {
		var rows:Array<Keyed> = [
			kv("icon", tile("icon-tile", 48, 14, iconTint, icon("i", iconName, 22, iconInk))),
			kv("title", wrapText(title, 17, TEXT, TextAlignment.Center)),
			kv("desc", wrapText(description, 14, SECONDARY, TextAlignment.Center))
		];
		if (ctaLabel != null && ctaAction != null) {
			var btnStyle = new LayoutStyle();
			btnStyle.height = LayoutAxis.fixed(44.0);
			btnStyle.padding = new Insets(20, 0, 20, 0);
			btnStyle = radius(btnStyle, 22.0);
			btnStyle.childDistribution = LayoutDistribution.Center;
			rows.push(kv("cta-wrap", column("cta-wrap", [
				kv("cta", new Button(ctaLabel, btnStyle, ctaAction, enabled: true, variant: ctaPrimary ? ButtonVariant.Primary : ButtonVariant.Secondary))
			], function(s) {
				s.padding = new Insets(0, 6, 0, 0);
				s.childAlignX = LayoutAlignmentX.Center;
				return s;
			})));
		}
		return column(key, rows, function(s) {
			s.width = LayoutAxis.stretch();
			s.padding = new Insets(28, 48, 28, 32);
			s.childGap = 10;
			s.childAlignX = LayoutAlignmentX.Center;
			return s;
		});
	}

	/** Tap, and optionally long-press, on any view with immediate press feedback and accessibility semantics. Fills parent width. */
	public static function tappable(key:String, child:View, onTap:Void->Void, ?onLong:Void->Void, ?accessibilityLabel:String,
			pressRadius:Float = 0.0):View
		return new PhonePressable(key, child, onTap, onLong, true, accessibilityLabel, pressRadius);

	/** A tap target sized to its content with immediate press feedback and accessibility semantics. */
	public static function tappableFit(key:String, child:View, onTap:Void->Void, ?accessibilityLabel:String,
			pressRadius:Float = 0.0):View
		return new PhonePressable(key, child, onTap, null, false, accessibilityLabel, pressRadius);

	public static function icon(key:String, name:IconName, size:Float, color:Color):View
		return new Icon(name, Length.px(size), color);

	/** "now", "5m", "3h", "2d" from milliseconds since the epoch. Pass hoisted `nowMs` when formatting a list. */
	public static function age(lastActive:Float, ?nowMs:Float):String {
		if (lastActive <= 0) return "";
		var now = nowMs != null ? nowMs : Date.now().getTime();
		var seconds = (now - lastActive) / 1000.0;
		if (seconds < 60) return "now";
		if (seconds < 3600) return Std.int(seconds / 60) + "m";
		if (seconds < 86400) return Std.int(seconds / 3600) + "h";
		return Std.int(seconds / 86400) + "d";
	}

	/** Cuts a long name so a one-line label cannot push its row wider than the screen. */
	public static function clip(value:String, limit:Int):String
		return value.length <= limit ? value : value.substr(0, limit - 1) + "…";
}

/**
	A native Box container (so GPU rounded fills and clipping work normally) with a cached `BorderDecoration` overlay
	whose corner radii match the container's `LayoutStyle`.
**/
private class PhoneBorderedBox implements View {
	final key:String;
	final children:Array<Keyed>;
	final style:LayoutStyle;
	final borderColor:Color;
	final borderWidth:Float;

	public function new(key:String, children:Array<Keyed>, style:LayoutStyle, borderColor:Color, borderWidth:Float) {
		this.key = key;
		this.children = children;
		this.style = style;
		this.borderColor = borderColor;
		this.borderWidth = borderWidth;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.buildKeyed(new Key(key), new PhoneBorderedBoxBody(key, children, style, borderColor, borderWidth));
	}
}

private class PhoneBorderedBoxBody implements View {
	final key:String;
	final children:Array<Keyed>;
	final style:LayoutStyle;
	final borderColor:Color;
	final borderWidth:Float;

	public function new(key:String, children:Array<Keyed>, style:LayoutStyle, borderColor:Color, borderWidth:Float) {
		this.key = key;
		this.children = children;
		this.style = style;
		this.borderColor = borderColor;
		this.borderWidth = borderWidth;
	}

	public function build(context:BuildContext):ViewRoot {
		var node = context.styled(context.rootId("phone-bordered"), LayoutVisualKind.Box,
			new StyleIdentity(new StyleType("phone-bordered"), key, [new haxeon.ui.style.StyleClass("phone-bordered")]), style);
		var computed = node.computedStyle;
		for (child in children) node.add(context.withStyleParent(computed, () -> context.build(child)));
		var overlayStyle = new LayoutStyle();
		overlayStyle.width = LayoutAxis.stretch();
		overlayStyle.height = LayoutAxis.stretch();
		overlayStyle.positioning = LayoutPositioning.Absolute;
		overlayStyle.zIndex = 2;
		overlayStyle.radius = style.radius;
		var borderNode = context.styled(context.id("border-overlay"), LayoutVisualKind.Custom,
			new StyleIdentity(new StyleType("border-overlay"), key + "-border", [new haxeon.ui.style.StyleClass("border-overlay")]), overlayStyle);
		borderNode.hitTestSelf = false;
		borderNode.addDecoration(new BorderDecoration(borderColor, borderWidth));
		node.add(borderNode);
		return node;
	}
}

private class PressState {
	public final pressed = new Signal<Bool>(false);
	public var startX:Float = 0.0;
	public var startY:Float = 0.0;
	public function new() {}
}

/**
	Touch-friendly pressable wrapper: isolates pressed-state rebuilds to its own scope, renders an immediate subtle press
	overlay matching the child's corner radius, forwards tap/long-press gestures, and attaches Button semantics when named.
**/
private class PhonePressable implements View {
	final key:String;
	final child:View;
	final onTap:Void->Void;
	final onLong:Null<Void->Void>;
	final stretch:Bool;
	final accessibilityLabel:Null<String>;
	final pressRadius:Float;

	public function new(key:String, child:View, onTap:Void->Void, onLong:Null<Void->Void>, stretch:Bool,
			accessibilityLabel:Null<String>, pressRadius:Float) {
		this.key = key;
		this.child = child;
		this.onTap = onTap;
		this.onLong = onLong;
		this.stretch = stretch;
		this.accessibilityLabel = accessibilityLabel;
		this.pressRadius = pressRadius;
	}

	public function build(context:BuildContext):ViewRoot
		return context.buildKeyed(new Key("press-" + key),
			new PhonePressableBody(child, onTap, onLong, stretch, accessibilityLabel, pressRadius));
}

private struct PhonePressableBody implements Stateful<PressState> {
	public static final Kind = new StyleType("phone-pressable");
	final child:View;
	final onTap:Void->Void;
	final onLong:Null<Void->Void>;
	final stretch:Bool;
	final accessibilityLabel:Null<String>;
	final pressRadius:Float;

	public function new(child:View, onTap:Void->Void, onLong:Null<Void->Void>, stretch:Bool,
			accessibilityLabel:Null<String>, pressRadius:Float) {
		this.child = child;
		this.onTap = onTap;
		this.onLong = onLong;
		this.stretch = stretch;
		this.accessibilityLabel = accessibilityLabel;
		this.pressRadius = pressRadius;
	}

	public function kind():StyleType return Kind;
	public function createState(context:BuildContext):PressState return new PressState();

	public function body(context:BuildContext, state:PressState):ViewRoot {
		var isPressed = state.pressed.value;
		var boxStyle = new LayoutStyle();
		if (stretch) boxStyle.width = LayoutAxis.stretch();
		var node = context.createNode(context.rootId("phone-pressable"), LayoutVisualKind.Box, boxStyle);
		node.hitTestSelf = false;
		if (accessibilityLabel != null && accessibilityLabel.length > 0) {
			node.semantics = new Semantics(AccessibilityRole.Button, accessibilityLabel, actions: AccessibilityAction.Activate);
			node.focusable = true;
			node.on(UiEventKind.Activate, function(_:UiEvent) onTap());
		}
		var recognizers:Array<GestureRecognizer> = [GestureRecognizer.tap(function(_) onTap())];
		if (onLong != null) {
			var longCb = onLong;
			recognizers.push(GestureRecognizer.longPress(function(_) {
				state.pressed.value = false;
				PhoneUi.triggerHaptic(PhoneUi.HAPTIC_LONG_PRESS);
				longCb();
			}));
		}
		var detectorMod = new RootModifier();
		detectorMod.on(UiEventKind.PointerCancel, function(_:UiEvent) {
			if (state.pressed.value) state.pressed.value = false;
		});
		var detector = new GestureDetector(child, recognizers, boxStyle);
		var content = context.buildKeyed(new Key("content"), detector, detectorMod);
		node.add(content);
		if (isPressed) {
			var scrimStyle = new LayoutStyle();
			scrimStyle.width = LayoutAxis.stretch();
			scrimStyle.height = LayoutAxis.stretch();
			scrimStyle.positioning = LayoutPositioning.Absolute;
			scrimStyle.zIndex = 3;
			scrimStyle.background = PhoneUi.DARK ? Color.rgba(1.0, 1.0, 1.0, 0.08) : Color.rgba(0.0, 0.0, 0.0, 0.06);
			if (pressRadius > 0.0) scrimStyle = PhoneUi.radius(scrimStyle, pressRadius);
			var scrim = context.createNode(context.id("press-scrim"), LayoutVisualKind.Box, scrimStyle);
			scrim.hitTestSelf = false;
			node.add(scrim);
		}
		node.on(UiEventKind.PointerDown, function(event:UiEvent) {
			if (event.button == 0) {
				state.startX = event.x;
				state.startY = event.y;
				state.pressed.value = true;
			}
		});
		node.on(UiEventKind.PointerMove, function(event:UiEvent) {
			if (state.pressed.value) {
				var dx = event.x - state.startX;
				var dy = event.y - state.startY;
				if (dx * dx + dy * dy > 49.0) state.pressed.value = false;
			}
		});
		node.on(UiEventKind.PointerUp, function(_:UiEvent) {
			if (state.pressed.value) state.pressed.value = false;
		});
		node.on(UiEventKind.PointerCancel, function(_:UiEvent) {
			if (state.pressed.value) state.pressed.value = false;
		});
		return node;
	}
}
