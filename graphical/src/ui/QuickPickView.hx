package ui;

import commandview.CommandView;
import commandview.CommandViewProvider;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Insets;
import haxeon.ui.Length;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Shared;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.View;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.commands.SearchPicker;
import haxeon.ui.widgets.commands.SearchPicker.SearchPickerModel;
import haxeon.ui.widgets.commands.ShortcutKeycaps;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;
import platform.Platform;

/** File/command presentation and model adapter for UIKit's searchable picker. */
class QuickPickView implements View {
	final model:CommandView;
	final provider:CommandViewProvider;
	final configureKeybinding:Null<String->Void>;
	final pickerModel:CommandViewPickerModel;
	final dismiss:Void->Void;
	final changed:Void->Void;
	final placeholder:String;
	final prefix:String;
	final label:String;
	final emptyText:String;
	/** The picker's row height at the last build, which the rows are built to. */
	var rowHeight:Float = 32;
	/** Whether the picker opens with the query selected; settled at the first build. */
	var selectQuery = false;
	var atlas:SetiIconAtlas;
	var prefillChecked = false;
	public function new(model:CommandView, provider:CommandViewProvider, dismiss:Void->Void,
			changed:Void->Void, ?configureKeybinding:String->Void) {
		this.model = model; this.provider = provider; this.configureKeybinding = configureKeybinding;
		this.dismiss = dismiss; this.changed = changed;
		pickerModel = new CommandViewPickerModel(model);
		placeholder = provider.prompt.length == 0 ? "Switch tabs or search files and tabs by name" : provider.prompt == "> " ? "Type a command" : provider.prompt;
		prefix = provider.prompt == "> " ? ">" : "";
		label = provider.prompt.length == 0 ? "Quick Open" : "Command Palette";
		// A prompt for a free text (Rename Terminal: ) has nothing to match: say what Enter does where the results would be.
		emptyText = provider.entries.length == 0 && provider.prompt.length > 0 && provider.prompt != "> "
			? promptTitle(provider.prompt) + " · Enter to confirm, Escape to cancel" : "No matching results";
	}

	static function promptTitle(prompt:String):String {
		var title = StringTools.trim(prompt);
		return StringTools.endsWith(title, ":") ? title.substr(0, title.length - 1) : title;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.buildKeyed(new Key("quick-pick"), new QuickPickBody(this));
	}

	function buildBody(context:BuildContext, iconAtlas:SetiIconAtlas):ViewRoot {
		var width = Math.max(1.0, Math.min(720.0, context.viewportWidth - 24.0));
		rowHeight = provider.prompt.length == 0 && width < 520 ? 52 : 32;
		// A value the opener filled in and selected (a rename's current name) is shown selected, so typing replaces it.
		if (!prefillChecked) {
			prefillChecked = true;
			selectQuery = model.query.length > 0 && model.input.selection.hasSelection();
		}
		atlas = iconAtlas;
		var picker = new SearchPicker(pickerModel, buildRow, dismiss, changed, width: 720, rowHeight: rowHeight,
			label: label, placeholder: placeholder, prefix: prefix, emptyText: emptyText, selectQuery: selectQuery);
		if (provider.prompt.length != 0) return context.build(picker);
		var cycleModifier = new RootModifier();
		var onCycle = function(event:haxeon.ui.core.UiEvent) {
			if (event.defaultPrevented || event.key != UiKey.P) return;
			var chord = event.modifiers & (UiModifier.Control | UiModifier.Shift | UiModifier.Alt | UiModifier.Super);
			if (chord != UiModifier.Control) return;
			var limit:Null<Int> = null;
			if (model.query.length == 0) {
				var recentCount = 0;
				for (entry in model.results) {
					if (StringTools.startsWith(entry.value, controller.WorkbenchController.RECENT_TAB_PREFIX)) recentCount++;
					else break;
				}
				if (recentCount > 0) limit = recentCount;
			}
			model.cycleNext(limit);
			changed();
			event.preventDefault();
			event.stopPropagation();
		};
		cycleModifier.on(UiEventKind.KeyDown, onCycle, haxeon.ui.core.UiEvent.UiEventPhase.Capture);
		cycleModifier.on(UiEventKind.KeyRepeat, onCycle, haxeon.ui.core.UiEvent.UiEventPhase.Capture);
		return context.build(picker, cycleModifier);
	}

	function buildRow(context:BuildContext, index:Int, selected:Bool, hovered:Bool, tooltipDismissRevision:Int):View {
		var tokens = context.theme.tokens;
		var width = Math.max(1.0, Math.min(720.0, context.viewportWidth - 24.0));
		var narrow = width < 520, files = provider.prompt.length == 0, commands = provider.prompt == "> ";
		var rowHeight = this.rowHeight;
		var dark = context.environment.colorScheme == haxeon.ui.style.StyleEnvironment.EnvironmentColorScheme.Dark;
		var entry = model.results[index];
		var foreground = !entry.enabled ? tokens.textSecondary : selected ? tokens.textOnAccent : tokens.textPrimary;
		var secondary = selected ? tokens.textOnAccent : tokens.textSecondary;
		var rowStyle = new LayoutStyle();
		rowStyle.width = LayoutAxis.grow();
		rowStyle.height = LayoutAxis.fixed(rowHeight);
		rowStyle.padding = new Insets(8.0, 0.0, 8.0, 0.0);
		rowStyle.childGap = 8.0;
		rowStyle.childAlignY = LayoutAlignmentY.Center;
		rowStyle.background = selected ? tokens.accent : hovered ? tokens.surfaceHover : tokens.surfaceRaised;
		var label = entry.label, detail = entry.detail;
		var cells:Array<Keyed> = [];
		if (provider.prompt.length == 0) {
			var isRecentTab = StringTools.startsWith(entry.value, controller.WorkbenchController.RECENT_TAB_PREFIX);
			var tabKind = isRecentTab ? entry.trailing : "";
			if (tabKind == "terminal" || tabKind == "agent" || tabKind == "settings" || tabKind == "smartlog") {
				var iconName = switch tabKind {
					case "terminal": haxeon.ui.icons.IconName.Terminal;
					case "agent": haxeon.ui.icons.IconName.Activity;
					case "settings": haxeon.ui.icons.IconName.Settings;
					default: haxeon.ui.icons.IconName.Hierarchy;
				};
				cells.push(new Keyed("icon", new haxeon.ui.widgets.Icon(iconName, Length.px(16), foreground)));
			} else {
				var slash = label.lastIndexOf("/");
				if (slash >= 0) { detail = label.substring(0, slash) + (detail.length > 0 ? " · " + detail : ""); label = label.substring(slash + 1); }
				cells.push(new Keyed("icon", new SetiFileIcon(atlas, label, dark, true)));
			}
		}
		var labelView:View = new MiddleEllipsisText(label, false,
			new TextStyleOverride(fontSize: Length.px(15.0), wrap: TextWrap.None, color: foreground));
		var detailView:View = new MiddleEllipsisText(detail, true,
			new TextStyleOverride(fontSize: Length.px(13.0), wrap: TextWrap.None, color: secondary));
		var textStyle = new LayoutStyle(); textStyle.width = LayoutAxis.grow(); textStyle.clipHorizontal = true;
		if (files && narrow) {
			cells.push(new Keyed("text", new Column([new Keyed("name", labelView), new Keyed("path", detailView)], textStyle)));
		} else if (files) {
			// Fixed filename allocation gives every breadcrumb the same starting x.
			var nameStyle = new LayoutStyle(); nameStyle.width = LayoutAxis.fixed(Math.max(1.0, (width - 60.0) * 0.45)); nameStyle.clipHorizontal = true;
			cells.push(new Keyed("name", new Row([new Keyed("name", labelView)], nameStyle)));
			cells.push(new Keyed("path", detailView));
		} else {
			if (!commands && detail.length > 0) {
				// Keep descriptions aligned regardless of each option's label length.
				var nameStyle = new LayoutStyle();
				nameStyle.width = LayoutAxis.fixed(Math.max(1.0, (width - 36.0) * 0.45));
				nameStyle.clipHorizontal = true;
				cells.push(new Keyed("name", new Row([new Keyed("label", labelView)], nameStyle)));
			} else cells.push(new Keyed("name", labelView));
			if (!commands && detail.length > 0) cells.push(new Keyed("detail", detailView));
			if (entry.trailing.length > 0) cells.push(new Keyed("shortcut", new ShortcutKeycaps(entry.trailing, selected)));
			if (commands && configureKeybinding != null && (selected || hovered)) {
				var tooltip = new haxeon.ui.widgets.overlays.Tooltip(
					new QuickPickGear(foreground, function() {
						var configure:String->Void = cast configureKeybinding; configure(entry.value);
					}), new Text("Configure Keybinding"), -150.0, -32.0, requirePointerMovement: true,
					dismissRevision: tooltipDismissRevision);
				cells.push(new Keyed("configure", tooltip));
			}
		}
		return new Row(cells, rowStyle);
	}
}

private class CommandViewPickerModel implements SearchPickerModel {
	final model:CommandView;
	public function new(model:CommandView) this.model = model;
	public function query():String return model.query;
	public function selectedIndex():Int return model.selected;
	public function count():Int return model.results.length;
	public function labelAt(index:Int):String {
		var entry = model.results[index];
		return entry.enabled ? entry.label : entry.label + ". " + entry.detail;
	}
	public function enabledAt(index:Int):Bool return model.results[index].enabled;
	public function setQuery(value:String):Void model.setQuery(value);
	public function activate(index:Int):Void model.activate(index);
	public function navigate(key:UiKey, modifiers:UiModifier, pageSize:Int):Void {
		var legacy = switch key {
			case UiKey.Up, UiKey.PageUp: Platform.KEY_UP;
			case UiKey.Down, UiKey.PageDown: Platform.KEY_DOWN;
			case UiKey.Enter: Platform.KEY_ENTER;
			case UiKey.Tab: Platform.KEY_TAB;
			default: -1;
		};
		if (legacy < 0) return;
		var count = key == UiKey.PageUp || key == UiKey.PageDown ? pageSize : 1;
		for (_ in 0...count) model.keyPressed(legacy, modifiers.contains(UiModifier.Shift) ? Platform.MOD_SHIFT : 0);
	}
}

/** Centered action shown only on the selected or hovered command. */
private class QuickPickGear implements View {
	final color:haxeon.ui.Color;
	final configure:Void->Void;
	public function new(color:haxeon.ui.Color, configure:Void->Void) {
		this.color = color; this.configure = configure;
	}
	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle(); style.width = LayoutAxis.fixed(24); style.height = LayoutAxis.fixed(24);
		style.childDistribution = haxeon.ui.LayoutStyle.LayoutDistribution.Center;
		style.childAlignY = LayoutAlignmentY.Center;
		var icon:View = new haxeon.ui.widgets.Icon(haxeon.ui.icons.IconName.Settings, Length.px(16), color);
		var gear = new RootModifier();
		gear.semantics = new haxeon.ui.semantics.Semantics(haxeon.ui.semantics.Semantics.AccessibilityRole.Button,
			"Configure Keybinding", actions: haxeon.ui.semantics.Semantics.AccessibilityAction.Activate);
		gear.on(UiEventKind.Click, function(event) { event.stopPropagation(); configure(); });
		gear.on(UiEventKind.Activate, function(event) { event.stopPropagation(); configure(); });
		return context.build(new Row([new Keyed("icon", icon)], style), gear);
	}
}

private class QuickPickAtlas implements Disposable {
	public final atlas = new SetiIconAtlas();
	public function new() {}
	public function dispose():Void atlas.dispose();
}

@:access(ui.QuickPickView)
private struct QuickPickBody implements Stateful<QuickPickAtlas> {
	public static final Kind = new StyleType("quick-pick-body");
	final view:Shared<QuickPickView>;
	public function new(view:QuickPickView) this.view = new Shared(view);
	public function kind():StyleType return Kind;
	public function createState(context:BuildContext):QuickPickAtlas return new QuickPickAtlas();
	public function body(context:BuildContext, state:QuickPickAtlas):ViewRoot return view.value.buildBody(context, state.atlas);
}
