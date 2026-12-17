package scm;

import scm.smartlog.SmartLogModels.SmartLogDiffResult;
import scm.smartlog.SmartLogModels.SmartLogDiffScope;
import scm.smartlog.SmartLogModels.SmartLogSnapshot;

/** Optional repository handle support for SmartLog commit graph and multi-scope diffs. */
interface ScmSmartLogHandle {
	public function smartLogSnapshot(generation:Int, complete:ScmJobResult<SmartLogSnapshot>->Void, ?worktreeRoot:String):ScmJob<SmartLogSnapshot>;
	public function smartLogDiff(scope:SmartLogDiffScope, title:String, subtitle:String, generation:Int, complete:ScmJobResult<SmartLogDiffResult>->Void, ?worktreeRoot:String):ScmJob<SmartLogDiffResult>;
}
