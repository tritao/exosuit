package ui;

import haxeon.ui.Path;
import haxeon.ui.Path.PathBuilder;

// Generated from exosuit-mark.svg by scripts/generate-icon.py.
class BrandingIconData {
	public static function createShell():Path {
		return new PathBuilder()
			.moveTo(25, 15)
			.lineTo(17, 20)
			.quadraticTo(15, 21, 15, 23)
			.lineTo(15, 27)
			.lineTo(12, 29)
			.quadraticTo(11, 30, 11, 32)
			.lineTo(11, 43)
			.quadraticTo(11, 45, 13, 46)
			.lineTo(29, 55)
			.quadraticTo(32, 57, 35, 55)
			.lineTo(51, 46)
			.quadraticTo(53, 45, 53, 43)
			.lineTo(53, 32)
			.quadraticTo(53, 30, 52, 29)
			.lineTo(49, 27)
			.lineTo(49, 23)
			.quadraticTo(49, 21, 47, 20)
			.lineTo(39, 15)
			.lineTo(39, 23)
			.quadraticTo(39, 25, 37, 25)
			.lineTo(27, 25)
			.quadraticTo(25, 25, 25, 23)
			.close()
			.roundRect(29, 11, 6, 11, 1.8)
			.build();
	}
	public static function createCutouts():Path {
		return new PathBuilder()
			.moveTo(24, 30)
			.quadraticTo(25, 29, 26, 30)
			.quadraticTo(27, 31, 26, 32)
			.lineTo(22, 36)
			.lineTo(26, 40)
			.quadraticTo(27, 41, 26, 42)
			.quadraticTo(25, 43, 24, 42)
			.lineTo(18.5, 37.5)
			.quadraticTo(17, 36, 18.5, 34.5)
			.close()
			.moveTo(40, 30)
			.quadraticTo(39, 29, 38, 30)
			.quadraticTo(37, 31, 38, 32)
			.lineTo(42, 36)
			.lineTo(38, 40)
			.quadraticTo(37, 41, 38, 42)
			.quadraticTo(39, 43, 40, 42)
			.lineTo(45.5, 37.5)
			.quadraticTo(47, 36, 45.5, 34.5)
			.close()
			.moveTo(33.5, 28.5)
			.quadraticTo(34.2, 27, 35.7, 27.7)
			.quadraticTo(37.2, 28.4, 36.5, 29.9)
			.lineTo(30.5, 43.5)
			.quadraticTo(29.8, 45, 28.3, 44.3)
			.quadraticTo(26.8, 43.6, 27.5, 42.1)
			.close()
			.build();
	}
}
