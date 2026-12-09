package ui.shell.phone;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.SearchField;

/** Sessions of one workspace under group sections (docs/phone-ui/mockups/Main.dc.html, NestedGroups.dc.html). */
class SessionsScreen extends PhoneUi {
	final host:PhoneHost;

	public function new(host:PhoneHost)
		this.host = host;

	public function build():View {
		var core = host.core(), state = host.state();
		var idx = core.index();
		var count = state.sessionCount(idx, state.workspace);
		var subtitle = "on " + core.machineName() + " · " + (core.machineOnline() ? "online" : "offline") + " · " + count
			+ (count == 1 ? " session" : " sessions");
		var searchActive = state.sessionsSearchOpen || state.sessionsSearchText.length > 0;
		var trailing = PhoneUi.row("sessions-trailing", [
			PhoneUi.kv("search-toggle", PhoneChrome.iconButton("search-toggle", IconName.Search, function() {
				if (state.sessionsSearchOpen && state.sessionsSearchText.length > 0) {
					state.sessionsSearchText = "";
				}
				state.sessionsSearchOpen = !state.sessionsSearchOpen;
				host.refresh();
			}, "Search sessions", searchActive)),
			PhoneUi.kv("new", PhoneChrome.newButton(host))
		], function(s) {
			s.childGap = 6;
			return s;
		});

		var headerRows:Array<KeyedView> = [
			PhoneUi.kv("header", PhoneChrome.switcher(host, core.workspaceName(state.workspace), subtitle, trailing, false))
		];
		if (searchActive) {
			var fieldStyle = new LayoutStyle();
			fieldStyle.width = LayoutAxis.stretch();
			fieldStyle.height = LayoutAxis.fixed(40);
			fieldStyle.padding = new Insets(12, 0, 12, 0);
			fieldStyle.background = PhoneUi.CHIP;
			fieldStyle = PhoneUi.radius(fieldStyle, 10);
			var field = new SearchField("ws-session-search", state.sessionsSearchText, function(value) {
				state.sessionsSearchText = value;
				host.refresh();
			}, fieldStyle, "Filter sessions in " + core.workspaceName(state.workspace));
			headerRows.push(PhoneUi.kv("search", PhoneUi.column("ws-search-row", [PhoneUi.kv("field", field)], function(s) {
				s.width = LayoutAxis.stretch();
				s.padding = new Insets(16, 2, 16, 6);
				s.background = PhoneUi.SURFACE;
				return s;
			})));
		}
		var chips:Array<KeyedView> = [
			PhoneUi.kv("group", PhoneChrome.groupChip(host)),
			PhoneUi.kv("kind", PhoneChrome.kindChip(host)),
			PhoneUi.kv("sections", PhoneChrome.sectionsPill(host, state.sessionsSectioning, false, false))
		];
		headerRows.push(PhoneUi.kv("chips", PhoneChrome.chipRow("chips", chips)));
		headerRows.push(PhoneUi.kv("rule", PhoneUi.rule("rule")));
		var sections = state.querySessions(idx);
		headerRows.push(PhoneUi.kv("list", SessionList.build(host, sections, state.sessionsSectioning, true)));
		return PhoneChrome.screen("sessions-screen", headerRows);
	}
}
