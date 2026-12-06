package language;

class JsonRpcPending {
	public final id:Int;
	public final deadline:Float;
	/** When the request was sent. */
	public final sentAt:Float;
	public final complete:JsonRpcResponse->Void;

	public function new(id:Int, deadline:Float, complete:JsonRpcResponse->Void, sentAt:Float = 0.0) {
		this.id = id;
		this.sentAt = sentAt;
		this.deadline = deadline;
		this.complete = complete;
	}
}
