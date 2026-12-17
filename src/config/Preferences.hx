package config;

import haxeon.ui.properties.PropertyValue;
import haxeon.ui.settings.SettingsStore;
import haxeon.ui.settings.SettingsRegistry;
import sys.FileSystem;

/** Application adapter: UIKit owns validation, storage and change notifications. */
class Preferences {
	public var current(default, null):Settings;
	public var store(default, null):SettingsStore;
	public var registry(default, null):SettingsRegistry;
	public final diagnostics:Array<String> = [];
	final listeners:Array<Settings->Void> = [];
	final parent:Null<Preferences>;
	final path:Null<String>;
	var releaseStore:Null<Void->Void>;
	var signature:String = "";
	var nextPoll:Float = 0;
	var previousParent:Null<Settings>;

	public function new(?userPath:String, ?projectPath:String, ?parent:Preferences) {
		this.parent = parent;
		path = projectPath == null ? userPath : projectPath;
		registry = PreferencesRegistry.create(parent != null);
		current = parent == null ? new Settings() : parent.current.copy();
		store = new PreferencesStore(registry, path);
		attach();
		refresh();
		signature = diskSignature();
	}

	/** Whether this scope (or its parent) explicitly sets a value, including a default. */
	public function explicitlySets(path:String):Bool
		return (registry.exists(path) && !store.isDefault(path)) || (parent != null && parent.explicitlySets(path));

	public function forProject(path:String):Preferences
		return new Preferences(null, path, this);

	public function subscribe(listener:Settings->Void):Void->Void {
		listeners.push(listener);
		listener(current);
		var active = true;
		return function() {
			if (!active) return;
			active = false;
			listeners.remove(listener);
		};
	}

	public function unsubscribe(listener:Settings->Void):Void listeners.remove(listener);

	/** Bounded polling for external JSON edits; UI edits apply immediately. */
	public function reload(force:Bool = false):Bool {
		if (store.lastError != null && diagnostics.indexOf(store.lastError) < 0) diagnostics.push(store.lastError);
		var parentChanged = parent != null && parent.current != previousParent && refresh();
		var now = Sys.time();
		if (!force && now < nextPoll) return parentChanged;
		nextPoll = now + 0.5;
		var next = diskSignature();
		if (!force && next == signature) return parentChanged;
		var nextRegistry = force ? PreferencesRegistry.create(parent != null) : registry;
		var registryChanged = force && !sameRegistry(registry, nextRegistry);
		var candidate = new PreferencesStore(nextRegistry, path);
		if (candidate.lastError != null) {
			diagnostics.truncate(0); diagnostics.push(candidate.lastError);
			signature = next;
			return false;
		}
		try {
			var candidateValue = PreferencesRegistry.snapshot(candidate, parent == null ? null : parent.current);
			if (!registryChanged && haxe.Json.stringify(candidateValue) == haxe.Json.stringify(current)) {
				signature = next;
				diagnostics.truncate(0);
				return parentChanged;
			}
		}
		catch (error:Dynamic) {
			diagnostics.truncate(0); diagnostics.push(Std.string(error)); signature = next; return false;
		}
		var previousRelease = releaseStore;
		if (previousRelease != null) previousRelease();
		candidate.inheritRestartBaseline(store);
		registry = nextRegistry;
		store = candidate;
		attach();
		signature = next;
		return refresh();
	}

	static function sameRegistry(a:SettingsRegistry, b:SettingsRegistry):Bool {
		var left = a.all(), right = b.all();
		if (left.length != right.length) return false;
		for (i in 0...left.length) {
			var x = left[i], y = right[i];
			if (x.path != y.path || x.label != y.label || x.tooltip != y.tooltip || x.type != y.type
				|| !PropertyValue.same(x.defaultValue, y.defaultValue)
				|| x.options.length != y.options.length) return false;
			for (j in 0...x.options.length)
				if (x.options[j].key != y.options[j].key || x.options[j].label != y.options[j].label) return false;
		}
		return true;
	}

	function attach():Void {
		releaseStore = store.onChanged("", function(_) { refresh(); });
	}

	function refresh():Bool {
		diagnostics.truncate(0);
		if (store.lastError != null) diagnostics.push(store.lastError);
		try {
			var next = PreferencesRegistry.snapshot(store, parent == null ? null : parent.current);
			previousParent = parent == null ? null : parent.current;
			if (haxe.Json.stringify(next) == haxe.Json.stringify(current)) return false;
			current = next;
			for (listener in listeners.copy()) if (listeners.indexOf(listener) >= 0) listener(current);
			return true;
		} catch (error:Dynamic) { diagnostics.push(Std.string(error)); return false; }
	}

	function diskSignature():String {
		if (path == null) return "memory";
		try {
			if (!FileSystem.exists(path)) return "missing";
			return sys.io.File.getContent(path);
		} catch (error:Dynamic) { return Std.string(error); }
	}
}
