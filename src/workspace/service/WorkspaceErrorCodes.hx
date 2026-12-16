package workspace.service;

/**
 * Error codes Exosuit's services send with a message of their own for the user.
 *
 * Haxeon decodes the codes it names ("busy", "invalid_request", "disconnected", "timeout", ...) into `RpcError` cases that
 * carry no text, so a refusal sent as `Remote("busy", "Wait for this turn to finish", false)` reaches the client as `Busy`
 * and the message is lost. A refusal whose text the user should read uses one of these codes instead; it stays `Remote`
 * on the client, and `RpcFailures.message` gives the server's text.
 */
class WorkspaceErrorCodes {
	/** The agent (or its session naming) is in a state that refuses the request now; it may be accepted later. */
	public static inline final AGENT_BUSY = "agent_busy";

	/** The agent session is not attached to its process; resume or reconnect it first. */
	public static inline final AGENT_DISCONNECTED = "agent_disconnected";

	/** The request's arguments are invalid; the message says which. */
	public static inline final INVALID_INPUT = "invalid_input";

	/** The workspace group (or an ancestor) is archived; unarchive it first. */
	public static inline final GROUP_ARCHIVED = "group_archived";

	/** The agent session (directly or via its group) is archived; unarchive it first. */
	public static inline final AGENT_ARCHIVED = "agent_archived";

	/** The terminal (directly or via its group) is archived; unarchive it first. */
	public static inline final TERMINAL_ARCHIVED = "terminal_archived";

	/** The parent session or terminal is archived; unarchive it first. */
	public static inline final PARENT_ARCHIVED = "parent_archived";
}
