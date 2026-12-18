package ui;

/** A terminal factory can opt into typed, service-owned agent CLI launches. */
interface AgentTerminalPanel extends TerminalPanel {
  public function configureAgent(provider:String, ?agentSession:String):Void;
  public function configureParent(parentRef:String):Void;
}
