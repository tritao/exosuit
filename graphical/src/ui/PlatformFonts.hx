package ui;

/**
	System font files Exosuit registers itself, so that ordinary text never reaches the platform fallback.

	On Windows haxeon's fallback (packages/ui system_fonts.cpp) answers a family with no font, or the first character
	a family's fonts lack, by loading every "useful" font in the registry into that family as a group: 86 files on a
	stock Windows 11, about 200 MB of mapped pages per family, because the text engine reads every glyph's bounds when
	it loads a face. UiHost registers no font of its own for the default family, so that happened at every start, and
	again for the editor's monospace family at the first arrow or geometric shape (U+25B6) Consolas lacks.

	Text these fonts do not cover still goes to the platform fallback.
**/
class PlatformFonts {
	/** The default family's faces. Arial is what the registry fallback used to pick first, so the UI looks the same. **/
	public static function defaultFaces():Array<String> {
		var fonts = windowsFonts();
		return fonts == null ? [] : [fonts + "arial.ttf", fonts + "seguisym.ttf"];
	}

	/** Fonts loaded after a family's own font for arrows, geometric shapes, box drawing and other symbols. **/
	public static function symbolFallbacks():Array<String> {
		var fonts = windowsFonts();
		return fonts == null ? [] : [fonts + "seguisym.ttf"];
	}

	static function windowsFonts():Null<String> {
		try {
			if (Sys.systemName() != "Windows") return null;
			var windir = Sys.getEnv("WINDIR");
			return (windir == null || windir == "" ? "C:/Windows" : windir) + "/Fonts/";
		} catch (_:Dynamic) {
			return null;
		}
	}
}
