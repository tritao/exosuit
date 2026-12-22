package ui;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import build.BuildLogLine;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.Text;

/**
 * The dock's "Build Output" panel, rebuilt fresh from
 * `UiWorkbenchHost.currentBuildOutput` every frame while `BuildController`
 * drains its running process (see `BuildController.update`), so output
 * streams in live. A line `BuildLog.append` recognized as a diagnostic
 * (`path:line[:column]: ...`) is clickable and opens/navigates to it through
 * `UiWorkbenchHost.activateBuildDiagnostic`; other lines are plain text.
 */
class BuildOutputPanel implements View {
	final host:UiWorkbenchHost;
	final roots:Null<Array<String>>;

	public function new(host:UiWorkbenchHost, ?roots:Array<String>) {
		this.host = host;
		this.roots = roots;
	}

	public function build(context:BuildContext):ViewRoot {
		var output = host.currentBuildOutput;
		if (output != null && roots != null) {
			var included = false;
			for (root in roots) if (output.cwd == root || StringTools.startsWith(output.cwd, root + "/")) included = true;
			if (!included) output = null;
		}
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.grow();
		if (output == null || output.lines.length == 0) {
			style.padding = new Insets(16.0, 16.0, 16.0, 16.0);
			return new Text("No build has run. Use \"Run Task\" from the command palette.", style,
				context.theme.tokens.textSecondary, TextStyleOverride.text(Length.px(13.0))).build(context);
		}
		var rows:Array<Keyed> = [];
		for (index in 0...output.lines.length)
			rows.push(new Keyed("line" + index,
				buildRow(output.lines[index], index, context.theme.tokens.textPrimary)));
		var listStyle = new LayoutStyle();
		listStyle.width = LayoutAxis.grow();
		var list = new Column(rows, listStyle, styleId: "build-output-list");
		return new ScrollView(list, style, styleId: "build-output-scroll").build(context);
	}

	function buildRow(line:BuildLogLine, index:Int, foreground:Color):View {
		var diagnostic = line.diagnostic;
		if (diagnostic == null) {
			var style = new LayoutStyle();
			style.width = LayoutAxis.grow();
			return new Text(line.text, style, foreground, TextStyleOverride.text(Length.px(12.0)));
		}
		return new Button(line.text, null, function() host.activateBuildDiagnostic(diagnostic),
			variant: ButtonVariant.Secondary, styleId: "build-line" + index);
	}
}
