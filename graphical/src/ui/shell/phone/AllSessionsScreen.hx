package ui.shell.phone;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.View;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.SearchField;

/** Every session of the machine, sectioned by state (docs/phone-ui/mockups/AllSessions.dc.html). */
class AllSessionsScreen extends PhoneUi {
	final host:PhoneHost;

	public function new(host:PhoneHost)
		this.host = host;

	public function build():View {
		var core = host.core(), state = host.state();
		var rm = PhoneShell.remoteMachines;
		var unpaired = rm != null && rm.pairedMachines().length == 0;
		var idx = core.index();
		var sections = state.queryAll(idx);

		if (unpaired) {
			return PhoneChrome.screen("all-sessions-screen", [
				PhoneUi.kv("heading", PhoneChrome.heading("Sessions")),
				PhoneUi.kv("rule", PhoneUi.rule("rule")),
				PhoneUi.kv("list", SessionList.build(host, sections, state.allSectioning, false))
			]);
		}

		var count = state.sessionCount(idx, null);
		var subtitle = "all workspaces · " + count;
		var fieldStyle = new LayoutStyle();
		fieldStyle.width = LayoutAxis.stretch();
		fieldStyle.height = LayoutAxis.fixed(40);
		fieldStyle.padding = new Insets(12, 0, 12, 0);
		fieldStyle.background = PhoneUi.CHIP;
		fieldStyle = PhoneUi.radius(fieldStyle, 10);
		var field = new SearchField("session-search", state.text, function(value) {
			state.text = value;
			host.refresh();
		}, fieldStyle, "Search sessions on " + core.machineName());
		var searchRow = PhoneUi.column("search-row", [PhoneUi.kv("field", field)], function(s) {
			s.width = LayoutAxis.stretch();
			s.padding = new Insets(16, 2, 16, 6);
			s.background = PhoneUi.SURFACE;
			return s;
		});
		var chips:Array<KeyedView> = [
			PhoneUi.kv("workspace", PhoneChrome.workspaceChip(host)),
			PhoneUi.kv("group", PhoneChrome.groupChip(host)),
			PhoneUi.kv("kind", PhoneChrome.kindChip(host)),
			PhoneUi.kv("sections", PhoneChrome.sectionsPill(host, state.allSectioning, true, true))
		];
		return PhoneChrome.screen("all-sessions-screen", [
			PhoneUi.kv("header", PhoneChrome.switcher(host, core.machineName(), subtitle, PhoneChrome.newButton(host), false, true)),
			PhoneUi.kv("search", searchRow),
			PhoneUi.kv("chips", PhoneChrome.chipRow("chips", chips)),
			PhoneUi.kv("rule", PhoneUi.rule("rule")),
			PhoneUi.kv("list", SessionList.build(host, sections, state.allSectioning, false))
		]);
	}
}
