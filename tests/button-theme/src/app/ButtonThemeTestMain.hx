package app;

import haxeon.ui.Color;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleTarget;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleType;
import haxeon.ui.theme.Theme;
import ui.ExosuitPalette;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.UiContext;
import haxeon.ui.LayoutFrame;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;

class ButtonThemeTestMain {
	static function require(value:Bool, message:String):Void { if (!value) throw message; }
	/**
		Resolves styles against `theme`'s styles and `sheet`, as a node with no parent. A build context rebuilds the theme's
		own rules (Theme.refreshStyles), so Exosuit's workbench rules come in as the application sheet, as ExosuitApp sets them.
	**/
	static function styles(theme:Theme, ?sheet:haxeon.ui.style.StyleSheet):BuildContext
		return new BuildContext(new StateStore(), null, null, null, theme, null, null, sheet);
	static function main():Int {
		var editor = new style.Theme(), settings = new config.Settings();
		require(editor.editorBackground == settings.editorBackground && editor.editorForeground == settings.editorForeground,
			"Settings and editor theme have different default colors");
		require(style.Theme.contrastRatio(editor.editorBackground, editor.editorForeground) >= 7,
			"Default dark editor text lacks contrast");
		for (field in ["accent", "surface", "surfaceElevated", "surfaceActive", "surfaceInactive", "surfaceHover",
			"border", "divider", "foregroundMuted", "foregroundSubtle", "foregroundDisabled", "selection"])
			require(Reflect.field(editor, field) == Reflect.field(settings, field), "Mismatched default " + field);
		for (dark in [true, false]) {
			var palette = ExosuitPalette.theme(dark);
			var t = palette.tokens;
			for (surface in [t.surface, t.surfaceRaised]) {
				require(Theme.contrastRatio(t.textPrimary, surface) >= 4.5, "Primary text lacks contrast");
				require(Theme.contrastRatio(t.textSecondary, surface) >= 4.5, "Secondary text lacks contrast");
			}
			require(Theme.contrastRatio(t.textOnAccent, t.accent) >= 4.5, "Accent label lacks contrast");
			var tab = styles(palette, ExosuitPalette.styleSheet(palette, dark)).resolveStyle(new StyleTarget(new StyleType("button"), "tab", [new StyleClass("tab-header")], StyleState.Selected), null);
			var fill = tab.getColor(StyleProperty.Background);
			var expected = ExosuitPalette.hex(dark ? style.WorkbenchColors.darkEditorBackground : style.WorkbenchColors.lightEditorBackground);
			require(fill.red == expected.red && fill.green == expected.green && fill.blue == expected.blue,
				"Selected tab does not match editor canvas (dark=" + dark + "): " + [fill.red, fill.green, fill.blue] + " expected " + [expected.red, expected.green, expected.blue]);
			var resolver = styles(palette, ExosuitPalette.styleSheet(palette, dark));
			var chromeClasses = [new StyleClass("navigation"), new StyleClass("chrome-action")];
			var quiet = resolver.resolveStyle(new StyleTarget(new StyleType("button"), "chrome", chromeClasses, StyleState.empty()), null);
			var hovered = resolver.resolveStyle(new StyleTarget(new StyleType("button"), "chrome", chromeClasses, StyleState.Hovered), null);
			var selectedChrome = resolver.resolveStyle(new StyleTarget(new StyleType("button"), "chrome", chromeClasses, StyleState.Selected), null);
			var focused = resolver.resolveStyle(new StyleTarget(new StyleType("button"), "chrome", chromeClasses, StyleState.Focused | StyleState.FocusVisible), null);
			require(quiet.getColor(StyleProperty.Background).alpha == 0 && hovered.getColor(StyleProperty.Background).alpha > 0,
				"Chrome action must be quiet until hovered");
			require(focused.getNumber(StyleProperty.BorderWidth) > 0, "Chrome action lost keyboard focus outline");
			var selectedFill = selectedChrome.getColor(StyleProperty.Background);
			require(selectedFill.red == t.surfaceHover.red && selectedFill.green == t.surfaceHover.green && selectedFill.blue == t.surfaceHover.blue,
				"Chrome selection should use a neutral surface");
			var popup = resolver.resolveStyle(new StyleTarget(new StyleType("selection-popup"), "options", null, StyleState.empty()), null);
			var popupDeco = popup.getDecorations();
			require(popupDeco != null && popupDeco.decorations.length > 0, "Selection popup lost elevation");
		}
		var live = ExosuitPalette.theme(false);
		var liveFonts = haxeon.ui.FontCollection.create();
		liveFonts.add(testing.TestFonts.sans());
		var liveContext = new haxeon.ui.core.UiContext(null, liveFonts, live);
		for (dark in [false, true, false]) {
			ExosuitPalette.theme(dark, live);
			liveContext.setTheme(live);
			liveContext.setStyleSheet(ExosuitPalette.styleSheet(live, dark));
			var chrome = new Button("Action", null, function() {}, null, ButtonVariant.Navigation, true, [new StyleClass("chrome-action")], styleId: "live-chrome");
			var node = liveContext.submit(chrome, new haxeon.ui.LayoutFrame(200, 80));
			var background = node.computedStyle.getColor(StyleProperty.Background);
			require(background.red == live.tokens.surfaceHover.red && background.green == live.tokens.surfaceHover.green
				&& background.blue == live.tokens.surfaceHover.blue, "Live theme refresh lost chrome selection styling");
		}
		liveContext.dispose();
		liveFonts.dispose();
		var tokens = live.tokens;
		var sharedStyles = live.styles;
		for (dark in [true, false, true]) {
			var expected = ExosuitPalette.theme(dark);
			require(ExosuitPalette.theme(dark, live) == live && live.tokens == tokens && live.styles == sharedStyles,
				"Theme switching replaced shared objects");
			require(live.tokens.surface.red == expected.tokens.surface.red
				&& live.tokens.textPrimary.red == expected.tokens.textPrimary.red
				&& live.textCaret.red == expected.textCaret.red, "Theme switching retained old colors");
		}
		var terminal = new ui.TerminalPalette(false);
		terminal.fontSize = 18;
		for (dark in [true, false]) {
			terminal.setDark(dark);
			var expected = new ui.TerminalPalette(dark);
			require(terminal.background.red == expected.background.red && terminal.foreground.red == expected.foreground.red
				&& terminal.ansi[0].red == expected.ansi[0].red && terminal.fontSize == 18,
				"Terminal theme switching retained old colors or changed font size");
		}
		var states = [StyleState.empty(), StyleState.Hovered, StyleState.Pressed, StyleState.Focused,
			StyleState.Focused | StyleState.FocusVisible,
			StyleState.Selected, StyleState.Focused | StyleState.Hovered,
			StyleState.Selected | StyleState.Focused, StyleState.Disabled];
		var count = 0;
		var fonts = haxeon.ui.FontCollection.create();
		for (theme in [Theme.light(), Theme.dark(), ExosuitPalette.theme(false), ExosuitPalette.theme(true)]) {
			var resolver = styles(theme);
			for (variant in ["primary", "secondary", "navigation"]) {
				var classes:Array<StyleClass> = variant == "primary" ? [] : [new StyleClass(variant)];
				// Each frame goes through UiContext.submit, which begins it (BuildContext.beginFrame is internal).
				var host = new UiContext(null, fonts, theme);
				var frame = new LayoutFrame(200, 40);
				var buttonVariant = variant == "primary" ? ButtonVariant.Primary : variant == "secondary" ? ButtonVariant.Secondary : ButtonVariant.Navigation;
				var button = new Button("Probe", null, function() {}, null, buttonVariant, styleId: "actual-button");
				var buttonId = host.submit(button, frame).id;
				var normal = resolver.resolveStyle(new StyleTarget(new StyleType("button"), "normal", classes, StyleState.empty()), null);
				for (state in states) {
					var computed = resolver.resolveStyle(new StyleTarget(new StyleType("button"), "probe", classes, state), null);
					var background = computed.getColor(StyleProperty.Background);
					var disabled = state == StyleState.Disabled;
					var foreground = theme.buttonLabelColor(!disabled, background,
						variant == "primary" ? theme.tokens.textOnAccent : theme.tokens.textPrimary);
					if (!disabled) require(Theme.contrastRatio(foreground, background) >= 4.5,
						variant + " state " + state + " has unreadable foreground");
					if (state == StyleState.Focused || state == (StyleState.Focused | StyleState.FocusVisible)) {
						var base = normal.getColor(StyleProperty.Background);
						require(background.red == base.red && background.green == base.green && background.blue == base.blue && background.alpha == base.alpha, "Focus replaced " + variant + " background");
						if (state == (StyleState.Focused | StyleState.FocusVisible))
							require(computed.getNumber(StyleProperty.BorderWidth) > 0,
								"Focus outline is missing for " + variant);
					}
					host.buildContext.interactionStates.set(buttonId, state);
					var stateButton = new Button("Probe", null, function() {}, !disabled, buttonVariant, state.contains(StyleState.Selected), styleId: "actual-button");
					var actual = host.submit(stateButton, frame);
					if (!disabled) require(Theme.contrastRatio(actual.children[0].textColor, actual.style.background) >= 4.5,
						"Button widget ignored foreground contrast for " + variant + " state " + state);
					count++;
				}
			}
			for (fill in [Color.fromBytes(0, 102, 184), Color.fromBytes(240, 240, 240), Color.fromBytes(20, 20, 20)])
				require(Theme.contrastRatio(theme.buttonLabelColor(true, fill, theme.tokens.textPrimary), fill) >= 4.5,
					"Custom button fill has unreadable text");
		}
		Sys.println("PASS: " + count + " button theme/state combinations, focus outlines and custom-fill contrast");
		return 0;
	}
}
