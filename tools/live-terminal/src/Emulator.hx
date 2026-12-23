import std.fs.Files;
import std.fs.Path;
import std.net.IpAddress;
import std.net.NetError;
import std.net.SocketAddress;
import std.net.TcpStream;
import std.process.Command;
import std.process.Environment;

/**
	Makes an emulated phone let go of the terminals it controls. The app keeps the control lease of the terminal it shows
	while its connection is open (older builds also of those it left), so the app is stopped: the service then drops the
	lease and an open desktop pane claims it by itself.
**/
class Emulator {
	static inline final APP = "com.exosuit.mobile";

	/** `target` is a serial, with the adb server's port when it is not adb's own: `emulator-5586` or `emulator-5586@5041`. */
	public static function evict(target:String):Result<Void, String> {
		if (!isEmulator(target))
			return Err('"$target" is not an emulator (expected emulator-NNNN or emulator-NNNN@ADBPORT)');
		var parts = target.split("@");
		var serial = parts[0];
		var arguments = parts.length == 2 ? ["-P", parts[1]] : [];
		var command = new Command(adb()).args(arguments.concat(["-s", serial, "shell", "am", "force-stop", APP]));
		return switch command.output(20.0) {
			case Err(error): Err('adb: ${error.describe()}');
			case Ok(output):
				var message = output.stderrText().trim();
				if (output.succeeded())
					Ok();
				else if (!message.contains('device \'$serial\' not found'))
					Err('adb: $message');
				else if (consoleClosed(serial)) Ok(); // An emulator that is gone has no connection left, so it holds nothing.
				else Err('$serial runs, but this adb server does not know it: name its server, $serial@ADBPORT');
		};
	}

	/** Whether nothing listens on the emulator's console port, the number in its serial: it does not run. */
	static function consoleClosed(serial:String):Bool {
		var port = Int.parse(serial.substr("emulator-".length)).unwrap();
		return switch TcpStream.connect(new SocketAddress(IpAddress.loopback(), port), 5.0) {
			case Ok(stream):
				_ = stream.close();
				false;
			case Err(error): error.match(ConnectionRefused);
		};
	}

	/** Only emulators: a person holds a real phone, and it is theirs to release. */
	public static function isEmulator(target:String):Bool {
		var parts = target.split("@");
		return parts.length <= 2 && parts[0].startsWith("emulator-")
			&& isPort(parts[0].substr("emulator-".length))
			&& (parts.length == 1 || isPort(parts[1]));
	}

	static function isPort(text:String):Bool
		return switch Int.parse(text) {
			case Ok(port): port > 0 && port < 65536;
			case Err(_): false;
		};

	static function adb():String {
		var sdk = Environment.variable("ANDROID_HOME") ?? Environment.variable("ANDROID_SDK_ROOT");
		var local = Environment.variable("LOCALAPPDATA");
		var name = Environment.variable("OS") == "Windows_NT" ? "adb.exe" : "adb";
		var places:Array<Path> = [];
		if (sdk != null)
			places.push(Path.of(sdk));
		if (local != null)
			places.push(Path.of(local).join("exosuit-android").join("sdk"));
		for (place in places) {
			var candidate = place.join("platform-tools").join(name);
			if (Files.metadata(candidate).isOk())
				return candidate.toString();
		}
		return "adb";
	}
}
