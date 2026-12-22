package ui;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.properties.PropertyDescriptor;
import haxeon.ui.properties.PropertyDescriptor.PropertyDescriptorOptions;
import haxeon.ui.properties.PropertyValue.PropertyOption;
import haxeon.ui.properties.PropertyValue.PropertyType;
import haxeon.ui.properties.PropertyValue;
import haxeon.ui.settings.SettingsPanel;
import haxeon.ui.settings.SettingsStore;
import workspace.service.WorkspaceAgentProtocol.AgentModel;

/** Adds the live Codex model picker to the normal Workbench settings section. */
@:access(haxeon.ui.settings.SettingsPanelController)
class ExosuitSettingsPanel implements View implements Disposable {
	public final controller:SettingsPanelController;
	public final compact:Bool;
	final models:Void->Array<AgentModel>;
	final modelState:Void->SettingsModelPickerState;
	var modelOptionsKey:String = "";
	final pathEditor:SettingsPathEditor;
	final listEditors:Array<haxeon.ui.properties.StructuredPropertyEditor> = [];
	var unsubscribeFontPath:Null<Void->Void>;
	final dialogs:Null<platform.HostFileDialogs>;
	final givenModelState:Null<Void->SettingsModelPickerState>;
	/**
		Whether the panel should lay out for a narrow pane, as the Settings tab last measured it. `compact` is fixed when
		a panel is made, so a different measure makes the tab replace the panel (`needsReplacement`).
	**/
	public var wantedCompact:Bool;

	public function new(store:SettingsStore, @:escaping models:Void->Array<AgentModel>, @:escaping onChanged:Void->Void,
			?dialogs:platform.HostFileDialogs, ?modelState:Void->SettingsModelPickerState, compact:Bool = false) {
		this.controller = new SettingsPanelController(store, onChanged);
		this.compact = compact;
		wantedCompact = compact;
		this.dialogs = dialogs;
		givenModelState = modelState;
		this.models = models;
		this.modelState = modelState == null ? function() return new SettingsModelPickerState(false, null, false,
			function() {}, function() {}, function() {}) : modelState;
		controller.editorRegistry.register(new SettingsModelEditor(this.modelState));
		var lists = new haxeon.ui.properties.StructuredPropertyEditor.ListPropertyEditor();
		trackDrafts(lists);
		controller.editorRegistry.register(lists);
		pathEditor = new SettingsPathEditor(dialogs);
		controller.editorRegistry.register(pathEditor);
		var fonts = new FontListEditor();
		var chooser = dialogs;
		if (chooser != null) fonts.list.chooseItems = function(handler:Array<String>->Void) {
			chooser.openFile(function(accepted, paths) { if (accepted) handler(paths); }, "Choose fallback fonts", null, true);
		};
		trackDrafts(fonts.list);
		controller.editorRegistry.register(fonts);
		for (path in ["editor/fonts/font_fallback_paths", "files/explorer/excluded_names", "languages/haxeon/command"])
			installEditor(path, path == "editor/fonts/font_fallback_paths" ? FontListEditor.TYPE : haxeon.ui.properties.StructuredPropertyEditor.ListPropertyEditor.TYPE);
		installEditor("editor/fonts/font_path", SettingsPathEditor.TYPE);
		// A saved font path replaces whatever was typed over the previous one.
		unsubscribeFontPath = store.onChanged("editor/fonts/font_path", function(_) pathEditor.previewPath.update(null));
		syncModelDescriptor();
	}

	public function requestSearchFocus():Void controller.requestSearchFocus();
	public function setShowAdvanced(value:Bool):Void controller.setShowAdvanced(value);
	public function setModifiedOnly(value:Bool):Void controller.setModifiedOnly(value);
	public function showRestartChanges():Void controller.showRestartChanges();
	public function setFilter(value:String):Void controller.setFilter(value);
	public function select(key:String):Void controller.select(key);

	/** Whether the Settings tab should replace this panel: its store was reloaded, or it was measured for the other layout. */
	public function needsReplacement(store:SettingsStore):Bool
		return controller.catalog.store != store || (wantedCompact != compact && !hasUnsavedChanges());

	/**
		A panel on `store`, laid out as `wantedCompact` asks, that shows what this one shows: the Advanced and Modified
		switches, the restart filter, the search text, the category and the tree's width. List edits not applied yet are
		not carried, so a resize waits for them (`needsReplacement`); the caller disposes this panel.
	**/
	public function replacement(store:SettingsStore):ExosuitSettingsPanel {
		var onChanged = controller.onChanged ?? function() {};
		var next = new ExosuitSettingsPanel(store, models, onChanged, dialogs, givenModelState, wantedCompact);
		next.setShowAdvanced(controller.showAdvanced);
		next.setModifiedOnly(controller.modifiedOnly);
		if (controller.restartOnly) next.showRestartChanges();
		next.setFilter(controller.filter);
		if (controller.selectedCategory != null) next.select(controller.selectedCategory);
		next.controller.setTreeWidth(controller.treeWidth);
		return next;
	}

	public function dispose():Void {
		controller.dispose();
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
	public function build(context:BuildContext):ViewRoot {
		syncModelDescriptor();
		var panelView = new SettingsPanel(controller, 260.0, compact);
		var unsaved = hasUnsavedChanges(), fonts = controller.selectedCategory == "editor/fonts";
		if (!unsaved && !fonts) return context.build(panelView);
		var extras = new haxeon.ui.core.RootModifier();
		var style = new haxeon.ui.LayoutStyle();
		style.width = haxeon.ui.LayoutAxis.grow(); style.height = haxeon.ui.LayoutAxis.fit();
		// UIKit's status row no longer says this itself (it dropped the panel's unsaved-changes members).
		if (unsaved) {
			var note = context.createNode(context.id("settings-unsaved-slot"), haxeon.ui.core.RenderNode.LayoutVisualKind.Box, style);
			note.add(context.build(new haxeon.ui.widgets.text.Text("Unsaved list changes · Apply each list to save")));
			extras.add(note);
		}
		if (fonts) {
			var path = pathEditor.previewPath.value;
			var slot = context.createNode(context.id("settings-preview-slot"), haxeon.ui.core.RenderNode.LayoutVisualKind.Box, style);
			slot.add(context.build(new haxeon.ui.widgets.layout.Column([
				new haxeon.ui.widgets.Keyed("label", new haxeon.ui.widgets.text.Text("Font preview · " + controller.catalog.store.getInt("editor/fonts/font_size") + " px")),
				new haxeon.ui.widgets.Keyed("sample", new SettingsFontPreview(path == null ? controller.catalog.store.getString("editor/fonts/font_path") : path,
					controller.catalog.store.getInt("editor/fonts/font_size")))
			], style)));
			extras.add(slot);
		}
		return context.build(panelView, extras);
	}

	function trackDrafts(editor:haxeon.ui.properties.StructuredPropertyEditor):Void {
		editor.retainDrafts = true;
		editor.onDraftChanged = function() { if (controller.onChanged != null) controller.onChanged(); };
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
		var store = controller.catalog.store;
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
		controller.catalog.setDescriptor(path, new PropertyDescriptor(path, definition.label, PropertyType.Custom(typeId),
			function() return decode(store.get(path)), function(_, value) switch value {
				case Custom(_, data):
					var error = store.set(path, encode(data));
					if (error != null) throw error;
				default:
			}, options));
	}

	function syncModelDescriptor():Void {
		var store = controller.catalog.store;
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
		if (nextKey == modelOptionsKey) return;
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
		controller.catalog.setDescriptor("workbench/codex/default_model", modelSetting);
		controller.sections = null;
	}
}
