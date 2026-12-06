package devtools;

import std.json.Json;
import std.json.JsonValue;

/**
	A window's diagnostic state, built as plain objects (ExosuitDiagnostics, DevToolsApp), as the std.json value
	`UiDiagnosticsProvider.diagnosticState` gives a capture's app-state.json. A function is written as "<function>", as
	the host's recorder wrote it before. It goes through JSON text, which costs a copy, but only when a capture or a test
	asks for the state.
**/
class DiagnosticJson {
	public static function of(state:Dynamic):JsonValue {
		var text = haxe.Json.stringify(state, function(_, value) return Reflect.isFunction(value) ? "<function>" : value);
		return switch Json.parse(text) {
			case Ok(value): value;
			case Err(error): throw 'diagnostic state is not JSON: $error';
		};
	}
}
