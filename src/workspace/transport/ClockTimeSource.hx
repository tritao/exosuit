package workspace.transport;

import std.time.Instant;
import std.time.TimeSource;

/**
 * An injected millisecond clock (`Void->Float`, as Exosuit's services and their tests take one) as the `TimeSource`
 * haxeon's RPC reads. Every source shares one origin, so two sources over the same clock agree on each instant, and
 * `milliseconds` turns an RPC deadline back into a reading of that clock.
 */
class ClockTimeSource implements TimeSource {
	static final origin:Instant = Instant.zero();

	final clock:Void->Float;

	public function new(clock:Void->Float) {
		if (clock == null)
			throw "ClockTimeSource needs a clock";
		this.clock = clock;
	}

	public function now():Instant
		return origin.after(clock() / 1000);

	/** The clock's reading, in milliseconds, at `instant` (a deadline or wake time from an RPC peer on such a source). */
	public static function milliseconds(instant:Instant):Float
		return instant.secondsSince(origin) * 1000;
}
