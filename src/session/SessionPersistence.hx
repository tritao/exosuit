package session;

import core.Application;

/**
	Debounces session snapshots and supports an explicit shutdown flush. session.conf holds the window chrome and the
	focused context; every context's tabs go to its own file in `store`: right after the window switches context
	(the context it left is written then), every `CONTEXT_PERIOD_SECONDS` while anything changed, and on `flush`.

	Seeing whether anything changed means capturing and encoding the whole session. While it changes that runs every
	`CHECK_INTERVAL_SECONDS`; once `QUIET_CHECKS` checks in a row found nothing, the window is idle and it runs every
	`IDLE_CHECK_SECONDS`, so an idle window does not allocate a session four times a second. A context switch or a
	document opened or closed (counters read for free) checks at the fast pace again at once.
**/
class SessionPersistence {
	public static inline final CHECK_INTERVAL_SECONDS = 0.25;
	public static inline final DEBOUNCE_SECONDS = 0.75;
	public static inline final CONTEXT_PERIOD_SECONDS = 30.0;
	public static inline final IDLE_CHECK_SECONDS = 2.0;
	public static inline final QUIET_CHECKS = 4;
	final path:String;
	final store:Null<ContextSnapshotStore>;
	var lastChecked:Float = -1.0;
	var changedAt:Float = -1.0;
	var observed:String = "";
	var saved:String = "";
	var activeKey:String = "";
	var lastContextSync:Float = -1.0;
	/** Checks in a row that found the session as saved; at `QUIET_CHECKS` the window counts as idle. */
	var quietChecks:Int = 0;
	var lastCaptured:Float = -1.0;
	var seenContextRevision:Int = -1;
	var seenDocuments:Int = -1;

	public function new(path:String, ?store:ContextSnapshotStore) {
		this.path = path;
		this.store = store;
	}

	public function begin(application:Application, ?now:Float):Void {
		var session = WorkspaceSession.capture(application);
		observed = session.encode();
		saved = observed;
		lastChecked = -1.0;
		changedAt = -1.0;
		quietChecks = 0;
		lastCaptured = -1.0;
		seenContextRevision = -1;
		seenDocuments = -1;
		activeKey = session.activeKey;
		lastContextSync = now == null ? Sys.time() : now;
		// Writes what the files lack (contexts migrated from an old session.conf) and nothing else, off this turn.
		if (store != null) store.request(session.contexts);
	}

	public function update(application:Application, now:Float):Bool {
		if (lastChecked >= 0 && now - lastChecked < CHECK_INTERVAL_SECONDS) return false;
		lastChecked = now;
		if (store != null) store.pump();
		var contextRevision = application.activeContext.revision, documents = application.documents.documents.length;
		if (contextRevision != seenContextRevision || documents != seenDocuments) {
			seenContextRevision = contextRevision; seenDocuments = documents; quietChecks = 0;
		}
		var contextsDue = store != null && now - lastContextSync >= CONTEXT_PERIOD_SECONDS;
		if (quietChecks >= QUIET_CHECKS && now - lastCaptured < IDLE_CHECK_SECONDS && !contextsDue) return false;
		lastCaptured = now;
		var session = WorkspaceSession.capture(application);
		var current = session.encode();
		if (store != null && (session.activeKey != activeKey || now - lastContextSync >= CONTEXT_PERIOD_SECONDS)) {
			activeKey = session.activeKey;
			lastContextSync = now;
			store.request(session.contexts);
		}
		if (current != observed) {
			observed = current;
			changedAt = now;
			quietChecks = 0;
			return false;
		}
		if (changedAt < 0) quietChecks++;
		// Back to the saved state before it was saved: nothing is pending, so the idle pace can start.
		if (current == saved) {
			changedAt = -1.0;
			return false;
		}
		if (changedAt >= 0 && now - changedAt < DEBOUNCE_SECONDS) return false;
		// A failed save is retried by later checks, at the idle pace once the session stays as it is.
		if (!session.save(path)) {
			changedAt = -1.0;
			return false;
		}
		saved = current;
		changedAt = -1.0;
		return true;
	}

	public function flush(application:Application):Bool {
		var session = WorkspaceSession.capture(application), current = session.encode();
		if (store != null) store.sync(session.contexts);
		if (current == saved) return true;
		if (!session.save(path)) return false;
		observed = current;
		saved = current;
		changedAt = -1.0;
		return true;
	}
}
