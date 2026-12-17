package scm;

import scm.smartlog.SmartLogModels.SmartLogDiffResult;
import scm.smartlog.SmartLogModels.SmartLogDiffScope;
import scm.smartlog.SmartLogModels.SmartLogSnapshot;

/** Optional read-only SmartLog capability on an ScmSource (mirrors ScmRemoteReader). */
interface ScmSmartLogReader extends ScmSource {
	public function canReadSmartLog(repositoryId:String):Bool;
	public function smartLogSnapshot(repositoryId:String, complete:ScmJobResult<SmartLogSnapshot>->Void, ?worktreeRoot:String):ScmJob<SmartLogSnapshot>;
	public function smartLogDiff(repositoryId:String, scope:SmartLogDiffScope, title:String, subtitle:String, complete:ScmJobResult<SmartLogDiffResult>->Void, ?worktreeRoot:String):ScmJob<SmartLogDiffResult>;
}
