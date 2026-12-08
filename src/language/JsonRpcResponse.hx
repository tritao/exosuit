package language;

class JsonRpcResponse {
	public final result:Dynamic;
	public final error:Null<String>;
	public final errorCode:Null<Int>;

	public function new(result:Dynamic, ?error:String, ?errorCode:Int) {
		this.result = result;
		this.error = error;
		this.errorCode = errorCode;
	}
}
