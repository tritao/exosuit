package workspace.provider;

/**
 * A provider that accepts staged base64 image blocks from `WorkspaceAgentService`,
 * without requiring provider-specific `Std.isOfType` checks in the service.
 */
interface AgentImageConsumer extends LocalAgentProvider {
	public var imageUploadAvailable:Bool;
	public var imagePrepare:Null<(String, Array<String>, Null<String>, Null<String>) -> Null<Array<Dynamic>>>;
	public var imageHold:Null<(String, String, String, String, Array<String>) -> Bool>;
	public function supportsImageUpload():Bool;
	public function allowsImageAction(action:String):Bool;
	public function hasHeldImages(id:String):Bool;
}
