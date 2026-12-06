package testing;

/**
	Fonts for tests that lay out text: the IBM Plex faces Skribidi ships with its examples, in haxeon's UI package.
	haxeon d322e977f moved that package's native project, Skribidi included, from packages/ui/vendor to
	packages/ui/native/vendor; this is the one place that knows where they are.
**/
class TestFonts {
	static inline var DIRECTORY = "haxeon/packages/ui/native/vendor/skribidi/example/data/";

	/** IBM Plex Sans, the face UI tests measure with. **/
	public static function sans():String
		return path("IBMPlexSans-Regular.ttf");

	/** IBM Plex Mono, for terminal tests. **/
	public static function mono():String
		return path("IBMPlexMono-Regular.ttf");

	/** Full path of `name` among Skribidi's example fonts, from the checkout root or a test project's folder below it. **/
	public static function path(name:String):String {
		for (prefix in ["", "../../", "../../../"]) {
			var candidate = prefix + DIRECTORY + name;
			if (sys.FileSystem.exists(candidate)) return sys.FileSystem.fullPath(candidate);
		}
		throw 'Test font $name is not in $DIRECTORY; run from the checkout root or the test project\'s folder';
	}
}
