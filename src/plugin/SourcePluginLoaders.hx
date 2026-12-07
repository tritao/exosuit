package plugin;

/**
	The source plugin loader the running program installed, if any. Loading a source plugin compiles it with the Haxeon
	compiler, which is most of a desktop program's code; the application and the UI reach plugins only through
	`SourcePluginLoader`, so that compiler stays out of their import closure (what the language server types for a file
	such as ui/ExosuitApp.hx) and the program's entry supplies it: desktop mains call `NativeSourcePluginLoader.install()`
	before they build an `Application`; the browser and the phone install nothing and have no source plugins.
**/
class SourcePluginLoaders {
	static var factory:Null<Void->SourcePluginLoader> = null;

	public static function install(create:Void->SourcePluginLoader):Void
		factory = create;

	/** A new loader from the installed factory, or null when the program installed none. */
	public static function create():Null<SourcePluginLoader> {
		var make = factory;
		return make == null ? null : make();
	}
}
