package ui;

import haxeon.ui.Path;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.Length;
import feedback.Problem;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import std.reactive.Signal;

/** Scope grouping is independent of the producer; state follows stable diagnostic IDs. */
class ProblemsPanel implements Stateful<ProblemsPanelState> {
	public static final Kind = StyleType("problems-panel");

	final host:UiWorkbenchHost;
	final roots:Array<String>;
	final scoped:Bool;
	public function new(host:UiWorkbenchHost, ?roots:Array<String>, scoped:Bool = false) {
		this.host = host; this.roots = roots == null ? [] : roots; this.scoped = scoped;
	}
	public function kind():StyleType return Kind;
	public function createState(context:BuildContext):ProblemsPanelState return new ProblemsPanelState();
	function includes(problem:Problem):Bool {
		if (!scoped) return true;
		var path = switch problem.scope { case File(path): path; case Project(root): root; case Workspace: return true; };
		for (root in roots) if (path == root || StringTools.startsWith(path, root + "/")) return true;
		return false;
	}

	function relative(path:String):String {
		var best = haxe.io.Path.withoutDirectory(path);
		var length = -1;
		for (root in roots) if (root.length > length && (path == root || StringTools.startsWith(path, root + "/"))) {
			length = root.length;
			best = haxe.io.Path.withoutDirectory(root) + path.substr(root.length);
		}
		return best;
	}

	public function body(context:BuildContext, state:ProblemsPanelState):ViewRoot {
		var values = [for (problem in host.getProblems().values()) if (includes(problem)) problem];
		var atlas = state.atlas;
		var dark = context.environment.colorScheme == haxeon.ui.style.StyleEnvironment.EnvironmentColorScheme.Dark;
		var selected = state.selected;
		var collapsed = state.collapsed;
		var groups:Map<String, Array<Problem>> = [];
		var keys:Array<String> = [];
		var selectedExists = false;
		for (problem in values) {
			if (problem.key() == selected.value) selectedExists = true;
			var key = problem.scopeKey();
			if (!groups.exists(key)) { groups.set(key, []); keys.push(key); }
			groups.get(key).push(problem);
		}
		// A selected problem that is gone selects nothing. The build may not write the state; it is cleared once the
		// panel is laid out (see the end of build).
		var selectedKey = selectedExists ? selected.value : "";
		keys.sort(Reflect.compare);
		var rows:Array<Keyed> = [];
		var summaryStyle = new LayoutStyle();
		summaryStyle.padding = new Insets(12, 6, 12, 6);
		if (values.length == 0) rows.push(new Keyed("empty", new Text("No problems reported.",
			summaryStyle, context.theme.tokens.textSecondary, TextStyleOverride.text(Length.px(13)))));
		for (key in keys) {
			var problems:Array<Problem> = groups.get(key);
			problems.sort(function(a, b) return a.severity != b.severity ? a.severity - b.severity : Reflect.compare(a.key(), b.key()));
			var hidden = collapsed.value.get(key) == true;
			var headerStyle = new LayoutStyle();
			headerStyle.width = LayoutAxis.grow();
			headerStyle.height = LayoutAxis.fixed(28);
			headerStyle.clipHorizontal = true;
			headerStyle.clipVertical = true;
			headerStyle.padding = new Insets(12, 0, 12, 0);
			var label = switch problems[0].scope {
				case feedback.ProblemScope.File(path): haxe.io.Path.withoutDirectory(path);
				case feedback.ProblemScope.Project(root): "Project: " + haxe.io.Path.withoutDirectory(root);
				case feedback.ProblemScope.Workspace: "Workspace";
			};
			var folder = switch problems[0].scope {
				case feedback.ProblemScope.File(path): relative(haxe.io.Path.directory(path));
				case feedback.ProblemScope.Project(root): relative(root);
				case feedback.ProblemScope.Workspace: "";
			};
			var icon:View = switch problems[0].scope {
				case feedback.ProblemScope.File(path): new SetiFileIcon(atlas, haxe.io.Path.withoutDirectory(path), dark);
				case feedback.ProblemScope.Project(_): new haxeon.ui.widgets.Icon(IconName.FolderOpen, Length.px(16), context.theme.tokens.textSecondary);
				case feedback.ProblemScope.Workspace: new haxeon.ui.widgets.Icon(IconName.Hierarchy, Length.px(16), context.theme.tokens.textSecondary);
			};
			var iconsStyle = new LayoutStyle(); iconsStyle.childAlignY = LayoutAlignmentY.Center; iconsStyle.childGap = 5;
			var groupIcons = new Row([
				new Keyed("chevron", new haxeon.ui.widgets.Icon(hidden ? IconName.ChevronRight : IconName.ChevronDown, Length.px(14), context.theme.tokens.textSecondary)),
				new Keyed("file", icon)
			], iconsStyle, styleId: "group-icons");
			var groupMetadata = new Row([
				new Keyed("folder", new Text(folder, null, context.theme.tokens.textSecondary, TextStyleOverride.text(Length.px(12)))),
				new Keyed("count", new haxeon.ui.widgets.controls.CountBadge(problems.length))
			], iconsStyle, styleId: "group-metadata");
			var header = new Button(label, headerStyle, function() {
				var next = collapsed.value.copy(); next.set(key, !hidden); collapsed.value = next;
			}, variant: ButtonVariant.Navigation, classes: [ExosuitPalette.ProblemRowClass], leadingView: groupIcons, trailingView: groupMetadata,
				accessibilityLabel: problems[0].scopeLabel() + ", " + problems.length + " problems", styleId: "problem-group:" + key);
			rows.push(new Keyed("group:" + key, header));
			if (hidden) continue;
			for (problem in problems) {
				var rowStyle = new LayoutStyle();
				rowStyle.width = LayoutAxis.grow();
				rowStyle.childAlignY = LayoutAlignmentY.Center;
				rowStyle.padding = new Insets(38, 0, 12, 0);
				rowStyle.childGap = 10;
				var buttonStyle = new LayoutStyle();
				buttonStyle.width = LayoutAxis.grow();
				buttonStyle.height = LayoutAxis.fixed(28);
				buttonStyle.clipHorizontal = true;
				buttonStyle.clipVertical = true;
				var summary = StringTools.replace(StringTools.replace(StringTools.replace(problem.message, "\r", " "), "\n", " "), "\t", " ");
				var severity = problem.severity <= 1 ? "Error" : problem.severity == 2 ? "Warning" : "Information";
				var severityIcon = new haxeon.ui.widgets.Icon(problem.severity <= 1 ? IconName.ErrorCircle : problem.severity == 2 ? IconName.AlertTriangle : IconName.InfoCircle, Length.px(16),
					problem.severity <= 1 ? context.theme.tokens.danger : problem.severity == 2 ? context.theme.tokens.warning : context.theme.tokens.info);
				var button = new Button(problem.message, buttonStyle, function() {
					selected.value = problem.key(); host.activateProblem(problem);
				}, variant: ButtonVariant.Navigation, selected: selectedKey == problem.key(), classes: [ExosuitPalette.ProblemRowClass],
					leadingView: severityIcon, labelView: new MiddleEllipsisText(summary, false),
					accessibilityLabel: severity + ": " + problem.message, styleId: "problem:" + problem.key());
				var metadata = problem.source + (problem.code == "" ? "" : " (" + problem.code + ")");
				if (problem.location != null) metadata += "  [" + (problem.line + 1) + ", " + (problem.column + 1) + "]";
				rows.push(new Keyed("row:" + problem.key(), new Row([
					new Keyed("message", button), new Keyed("metadata", new Text(metadata, null, context.theme.tokens.textSecondary, TextStyleOverride.text(Length.px(12))))
				], rowStyle, styleId: "problem-row:" + problem.key())));
				if (selectedKey == problem.key()) {
					var messageStyle = new LayoutStyle();
					messageStyle.width = LayoutAxis.grow();
					messageStyle.padding = new Insets(64, 6, 12, 6);
					rows.push(new Keyed("message-detail:" + problem.key(), new Text(problem.message, messageStyle,
						context.theme.tokens.textPrimary, TextStyleOverride.combine(TextStyleOverride.text(Length.px(12)),
							TextStyleOverride.paragraph(haxeon.ui.TextStyle.TextWrap.WordCharacter)))));
					for (index in 0...problem.actions.length) {
						var action = problem.actions[index];
						var actionButton = new Button(action.label, null, function() host.activateProblem(problem.forAction(action)),
							variant: ButtonVariant.Navigation, styleId: "problem-action:" + index);
						rows.push(new Keyed("action:" + problem.key() + ":" + index, actionButton));
					}
					for (index in 0...problem.details.length) {
						var detail = problem.details[index];
						rows.push(new Keyed("detail:" + problem.key() + ":" + index,
							new Text(detail.message, summaryStyle, context.theme.tokens.textSecondary, TextStyleOverride.text(Length.px(12)))));
					}
				}
			}
		}
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow(); style.height = LayoutAxis.grow();
		style.background = context.theme.tokens.surfaceSunken;
		var listStyle = new LayoutStyle(); listStyle.width = LayoutAxis.grow();
		var scroll = new ScrollView(new Column(rows, listStyle, styleId: "problems-list"), style, styleId: "problems-scroll");
		if (selectedExists || selected.value == "") return scroll.build(context);
		var clear = new haxeon.ui.core.RootModifier();
		clear.onResolved(function(_) selected.value = "");
		return context.build(scroll, clear);
	}
}

private class ProblemsPanelState implements Disposable {
	public final atlas:SetiIconAtlas = new SetiIconAtlas();
	public final selected:Signal<String> = new Signal("");
	public final collapsed:Signal<Map<String, Bool>> = new Signal(new Map<String, Bool>());

	public function new() {}

	public function dispose():Void atlas.dispose();
}
