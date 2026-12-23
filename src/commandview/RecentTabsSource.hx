package commandview;

/** One open tab supplied by the host to Quick Open (`Ctrl+P`). */
typedef RecentTabItem = {
	var label:String;
	var detail:String;
	var id:String;
	var kind:String;
	@:optional var path:Null<String>;
	@:optional var searchText:Null<String>;
}

/** A host's MRU open-tab list and activator for Quick Open (`Ctrl+P`). Passing `limit <= 0` requests all open tabs. */
class RecentTabsSource {
	public final recentTabs:Int->Array<RecentTabItem>;
	public final activate:String->Bool;

	public function new(recentTabs:Int->Array<RecentTabItem>, activate:String->Bool) {
		this.recentTabs = recentTabs;
		this.activate = activate;
	}
}
