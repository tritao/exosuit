package core;

/**
	Exosuit's background threads, each named for what it does ("exo.git.reader"): debuggers, crash dumps and profiler
	captures show a thread by its name.
**/
class Threads {
	/**
		Starts a thread named `name` running `run`. Wasm has one thread: there `run` runs at once, before this returns, as
		sys.thread's stand-in runs it (std.thread is not available there).
	**/
	public static function start(name:String, run:Void->Void):Void {
		#if wasm
		sys.thread.Thread.create(run);
		#else
		std.thread.Thread.spawn(name, run);
		#end
	}
}
