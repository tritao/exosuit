package ui;

/** Process loss ends a shell; its retained record can still open for recovery. */
class TerminalStateLabels {
  /** A Claude Code, Codex, Pi, Antigravity or OpenCode terminal whose program ended continues the same conversation when opened or restarted. */
  public static function display(state:String, ?agentProvider:String, ?activity:Null<String>):String {
    if (state == "running") {
      if (activity == "busy") return "active";
      if (activity == "attention") return "waiting for input";
      return "idle";
    }
    if (state == "starting") return "starting";
    if ((state == "lost" || state == "exited") && resumes(agentProvider)) return "resumable";
    if (state == "lost") return "session ended";
    if (state == "exited") return "stopped";
    return state;
  }
  public static function resumes(agentProvider:Null<String>):Bool return agentProvider == "claude" || agentProvider == "codex" || agentProvider == "pi" || agentProvider == "antigravity" || agentProvider == "opencode";
}
