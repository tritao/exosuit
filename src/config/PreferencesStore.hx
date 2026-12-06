package config;

import haxeon.ui.properties.PropertyValue;
import haxeon.ui.settings.SettingDefinition;
import haxeon.ui.settings.SettingsRegistry;
import haxeon.ui.settings.SettingsStore;

/**
	Exosuit's settings store: UIKit's, with `PreferencesRegistry.validate`'s rules applied where UIKit applies a
	definition's own. A write that breaks one is refused with its reason, and a saved value that breaks one falls back to
	the default, as for any value that no longer fits its setting.
**/
class PreferencesStore extends SettingsStore {
	public function new(registry:SettingsRegistry, ?file:String) {
		super(registry, file);
	}

	override public function set(path:String, value:PropertyValue):Null<String> {
		var definition = registry.get(path);
		if (definition != null && PreferencesRegistry.hasExosuitRule(path)) {
			var error = PreferencesRegistry.validate(definition, value);
			if (error != null)
				return error;
		}
		return super.set(path, value);
	}

	override function adopt(definition:SettingDefinition):Void {
		var path = definition.path;
		var saved = PreferencesRegistry.hasExosuitRule(path) && unknown.exists(path);
		super.adopt(definition);
		if (!saved)
			return;
		var adopted = overrides.get(path);
		if (adopted != null && PreferencesRegistry.validate(definition, adopted) != null)
			overrides.remove(path);
	}
}
