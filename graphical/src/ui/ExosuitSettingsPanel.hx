package ui;

import haxeon.ui.properties.PropertyDescriptor;
import haxeon.ui.properties.PropertyDescriptor.PropertyDescriptorOptions;
import haxeon.ui.properties.PropertyValue.PropertyOption;
import haxeon.ui.properties.PropertyValue.PropertyType;
import haxeon.ui.properties.PropertyValue;
import haxeon.ui.settings.SettingsStore;
import haxeon.ui.properties.PropertyInspector;
import haxeon.ui.settings.SettingsPanel;
import workspace.service.WorkspaceAgentProtocol.AgentModel;

/** Adds the live Codex model picker to the normal Workbench settings section. */
class ExosuitSettingsPanel extends SettingsPanel {
	final models:Void->Array<AgentModel>;
	final modelState:Void->SettingsModelPickerState;
	/** Written by currentInspector, which runs inside the build. */
	@:unobservable var modelOptionsKey:String = "";
	final pathEditor:SettingsPathEditor;
	final listEditors:Array<haxeon.ui.properties.StructuredPropertyEditor> = [];
	@:unobservable var unsubscribeFontPath:Null<Void->Void>;
	final dialogs:Null<platform.HostFileDialogs>;
	final givenModelState:Null<Void->SettingsModelPickerState>;
	/**
		Whether the panel should lay out for a narrow pane, as the Settings tab last measured it. `compact` is fixed when
		a panel is made, so a different measure makes the tab replace the panel (`needsReplacement`).
	**/
	@:unobservable public var wantedCompact:Bool;

	// TODO(H-CTOR): the explicit @:escaping marks only stop haxeon taking this constructor for an override of
	// SettingsPanel.new, whose arguments at the same positions are borrowed (HAXEON-REQUESTS.md H-CTOR).
	public function new(store:SettingsStore, @:escaping models:Void->Array<AgentModel>, @:escaping onChanged:Void->Void,
			?dialogs:platform.HostFileDialogs, ?modelState:Void->SettingsModelPickerState, compact:Bool = false) {
		super("exosuit-settings", store, onChanged, 260.0, compact);
		wantedCompact = compact;
		this.dialogs = dialogs;
		givenModelState = modelState;
		this.models = models;
		this.modelState = modelState == null ? function() return new SettingsModelPickerState(false, null, false,
			function() {}, function() {}, function() {}) : modelState;
		editorRegistry.register(new SettingsModelEditor(this.modelState));
		var lists = new haxeon.ui.properties.StructuredPropertyEditor.ListPropertyEditor();
		trackDrafts(lists);
		editorRegistry.register(lists);
		pathEditor = new SettingsPathEditor(dialogs);
		editorRegistry.register(pathEditor);
		var fonts = new FontListEditor();
		var chooser = dialogs;
		// TODO(H-CHOOSE): haxeon declares chooseItems' handler borrowed, yet a host chooser answers after the call; the
		// cast keeps it until haxeon marks it @:escaping (HAXEON-REQUESTS.md H-CHOOSE).
		if (chooser != null) fonts.list.chooseItems = cast function(@:escaping handler:Array<String>->Void) {
			chooser.openFile(function(accepted, paths) { if (accepted) handler(paths); }, "Choose fallback fonts", null, true);
		};
		trackDrafts(fonts.list);
		editorRegistry.register(fonts);
		for (path in ["editor/fonts/font_fallback_paths", "files/explorer/excluded_names", "languages/haxeon/command"])
			installEditor(path, path == "editor/fonts/font_fallback_paths" ? FontListEditor.TYPE : haxeon.ui.properties.StructuredPropertyEditor.ListPropertyEditor.TYPE);
		installEditor("editor/fonts/font_path", SettingsPathEditor.TYPE);
		// A saved font path replaces whatever was typed over the previous one.
		unsubscribeFontPath = store.onChanged("editor/fonts/font_path", function(_) pathEditor.previewPath.update(null));
	}

	/** Whether the Settings tab should replace this panel: its store was reloaded, or it was measured for the other layout. */
	public function needsReplacement(store:SettingsStore):Bool
		return catalog.store != store || (wantedCompact != compact && !hasUnsavedChanges());

	/**
		A panel on `store`, laid out as `wantedCompact` asks, that shows what this one shows: the Advanced and Modified
		switches, the restart filter, the search text, the category and the tree's width. List edits not applied yet are
		not carried, so a resize waits for them (`needsReplacement`); the caller disposes this panel.
	**/
	public function replacement(store:SettingsStore):ExosuitSettingsPanel {
		var next = new ExosuitSettingsPanel(store, models, onChanged, dialogs, givenModelState, wantedCompact);
		next.setShowAdvanced(showAdvanced);
		next.setModifiedOnly(modifiedOnly);
		if (restartOnly) next.showRestartChanges();
		next.setFilter(filter);
		if (selectedCategory != null) next.select(selectedCategory);
		next.treeWidth = treeWidth;
		return next;
	}

	override public function dispose():Void {
		super.dispose();
		if (unsubscribeFontPath != null) {
			unsubscribeFontPath();
			unsubscribeFontPath = null;
		}
	}

	/**
		The settings panel, with what Exosuit adds after its own rows: a note while a list editor holds edits not applied
		yet, and the font preview on the editor fonts page. A modifier adds each to the root the panel's body builds, in a
		slot of its own size (a modifier adds nodes, and a column builds a root of its own).
	**/
	override public function body(context:haxeon.ui.core.BuildContext):haxeon.ui.core.ViewRoot {
		var unsaved = hasUnsavedChanges(), fonts = selectedCategory == "editor/fonts";
		if (!unsaved && !fonts) return super.body(context);
		var extras = new haxeon.ui.core.RootModifier();
		var style = new haxeon.ui.LayoutStyle();
		style.width = haxeon.ui.LayoutAxis.grow(); style.height = haxeon.ui.LayoutAxis.fit();
		// UIKit's status row no longer says this itself (it dropped the panel's unsaved-changes members).
		if (unsaved) {
			var note = context.createNode(context.id("settings-unsaved-slot"), haxeon.ui.LayoutNode.LayoutVisualKind.Box, style);
			note.add(new haxeon.ui.widgets.text.Text("Unsaved list changes · Apply each list to save").build(context));
			extras.add(note);
		}
		if (fonts) {
			var path = pathEditor.previewPath.value;
			var slot = context.createNode(context.id("settings-preview-slot"), haxeon.ui.LayoutNode.LayoutVisualKind.Box, style);
			slot.add(new haxeon.ui.widgets.layout.Column("settings-preview", [
				new haxeon.ui.widgets.KeyedView("label", new haxeon.ui.widgets.text.Text("Font preview · " + catalog.store.getInt("editor/fonts/font_size") + " px")),
				new haxeon.ui.widgets.KeyedView("sample", new SettingsFontPreview(path == null ? catalog.store.getString("editor/fonts/font_path") : path,
					catalog.store.getInt("editor/fonts/font_size")))
			], style).build(context));
			extras.add(slot);
		}
		return context.build(new SettingsPanelBody(this), extras);
	}

	/** The settings panel's own body, which the extras are added to. */
	function panelBody(context:haxeon.ui.core.BuildContext):haxeon.ui.core.ViewRoot return super.body(context);

	function trackDrafts(editor:haxeon.ui.properties.StructuredPropertyEditor):Void {
		editor.retainDrafts = true;
		editor.onDraftChanged = function() { if (onChanged != null) onChanged(); };
		listEditors.push(editor);
	}

	/** Whether a list editor holds edits not applied yet. */
	public function hasUnsavedChanges():Bool {
		for (editor in listEditors) if (editor.hasDrafts()) return true;
		return false;
	}

	/** Drops the list editors' edits not applied yet. */
	public function discardUnsavedChanges():Void {
		for (editor in listEditors) editor.discardDrafts();
	}

	function installEditor(path:String, typeId:String):Void {
		var store = catalog.store;
		var definition = store.registry.get(path);
		if (definition == null) return;
		var options = new PropertyDescriptorOptions();
		options.recordHistory = false;
		options.category = haxeon.ui.settings.SettingsCatalog.categoryOf(definition);
		options.description = typeId == SettingsPathEditor.TYPE ? "Font file used by the editor. Enter a path and press Enter, or choose a file." :
			path == "languages/haxeon/command" ? "Executable followed by its arguments. Apply to save the list." :
			path == "files/explorer/excluded_names" ? "Names hidden from the file explorer. Apply to save the list." :
			"Fallback font files, tried in order. Apply to save the list.";
		options.restartRequired = definition.restartRequired;
		options.modified = function() return !store.isDefault(path);
		options.reset = function() store.reset(path);
		// A list setting is saved as JSON text; its editor edits the std.json value.
		function decode(value:PropertyValue):PropertyValue {
			var text = switch value { case Text(data): data; default: ""; };
			if (typeId == SettingsPathEditor.TYPE) return PropertyValue.Custom(typeId, text);
			return PropertyValue.Custom(typeId, switch std.json.Json.parse(text) { case Ok(list): list; case Err(_): std.json.JsonValue.List([]); });
		}
		function encode(data:Dynamic):PropertyValue
			return PropertyValue.Text(typeId == SettingsPathEditor.TYPE || !(data is std.json.JsonValue) ? Std.string(data) : std.json.Json.print(data));
		options.defaultValue = decode(definition.defaultValue);
		if (typeId != SettingsPathEditor.TYPE)
			options.structure = haxeon.ui.properties.PropertyValue.PropertyStructure.List(
				haxeon.ui.properties.PropertyValue.PropertyStructure.Value(PropertyType.Text), null, null, path == "editor/fonts/font_fallback_paths" ? "Font" : path == "files/explorer/excluded_names" ? "Name" : "Command part");
		options.validator = function(_, value) return switch value {
			case Custom(_, data): config.PreferencesRegistry.validate(definition, encode(data));
			default: "Invalid setting value";
		};
		catalog.setDescriptor(path, new PropertyDescriptor(path, definition.label, PropertyType.Custom(typeId),
			function() return decode(store.get(path)), function(_, value) switch value {
				case Custom(_, data):
					var error = store.set(path, encode(data));
					if (error != null) throw error;
				default:
			}, options));
	}

	override public function currentInspector():Null<PropertyInspector> {
		var store = catalog.store;
		var selected = store.getString("workbench/codex/default_model");
		var options = [new PropertyOption("model-default", "Codex default")];
		var known = selected == "";
		for (model in models()) {
			options.push(new PropertyOption("model:" + model.model, model.name));
			if (model.model == selected) known = true;
		}
		if (!known) options.push(new PropertyOption("model:" + selected, selected + " (saved)"));
		var status = modelState();
		var nextKey = haxe.Json.stringify([for (option in options) [option.key, option.label]])
			+ haxe.Json.stringify([status.loading, status.error, status.hasMore]);
		if (nextKey == modelOptionsKey) return super.currentInspector();
		modelOptionsKey = nextKey;
		var config = new PropertyDescriptorOptions();
		config.category = "workbench/codex";
		config.recordHistory = false;
		config.description = "Model for new Workbench Codex sessions. Existing sessions keep their selected model.";
		config.modified = function() return !store.isDefault("workbench/codex/default_model");
		config.reset = function() store.reset("workbench/codex/default_model");
		config.defaultValue = PropertyValue.Custom(SettingsModelEditor.TYPE, "model-default");
		config.options = options;
		var modelSetting = new PropertyDescriptor("workbench/codex/default_model", "Default Model", PropertyType.Custom(SettingsModelEditor.TYPE),
			function() {
				var id = store.getString("workbench/codex/default_model");
				return PropertyValue.Custom(SettingsModelEditor.TYPE, id == "" ? "model-default" : "model:" + id);
			},
			function(_, value) switch (value) {
				case Custom(_, selected):
					var choice:String = cast selected;
					var id = choice == "model-default" ? "" : choice.substr("model:".length);
					var error = store.set("workbench/codex/default_model", PropertyValue.Text(id));
					if (error != null) throw error;
				default:
				}, config);
		catalog.setDescriptor("workbench/codex/default_model", modelSetting);
		// The model setting changed: rebuild the inspector (haxeon main dropped SettingsPanel.invalidateInspector).
		inspector = null;
		return super.currentInspector();
	}
}

/** The panel's own body as a view, so its root takes the extras through a modifier. */
@:access(ui.ExosuitSettingsPanel)
private class SettingsPanelBody implements haxeon.ui.core.View {
	final panel:ExosuitSettingsPanel;
	public function new(panel:ExosuitSettingsPanel) this.panel = panel;
	public function body(context:haxeon.ui.core.BuildContext):haxeon.ui.core.ViewRoot return panel.panelBody(context);
}
