package scm;

class ScmError {
	public final code:String;
	public final message:String;
	public final retryable:Bool;
	/** Subprocess exit status when the error came from a failed command, or null otherwise. */
	public final exitCode:Null<Int>;

	public function new(code:String, message:String, retryable:Bool = false, ?exitCode:Int) {
		this.code = code;
		this.message = message;
		this.retryable = retryable;
		this.exitCode = exitCode;
	}
}
