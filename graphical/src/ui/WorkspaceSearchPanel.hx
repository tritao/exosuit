package ui;

import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.Insets;
import haxeon.ui.TextStyle.TextWrap;
import core.Application;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiEventPhase;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.View;
import haxeon.ui.style.StyleEnvironment.EnvironmentPointer;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.controls.SearchField;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.TextField;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.collections.VirtualList;
import haxeon.ui.widgets.scroll.ScrollController;
import workspace.service.WorkspaceFileProtocol.FileSearchMatch;
import controller.WorkspaceFileSearchController;

/** Presentation of local search/replacement and bounded remote workspace search. */
class WorkspaceSearchPanel implements View {
	static inline final MOBILE_CARD_HEIGHT:Float = 60.0;
	static inline final TOUCH_CHIP_HEIGHT:Float = 44.0;
	static inline final SCROLL_DISMISS_SLOP:Float = 10.0;

	final application:Application;
	final host:UiWorkbenchHost;
	final requestFrame:Void->Void;
	final remoteSearch:WorkspaceFileSearchController;
	final openRemoteResult:FileSearchMatch->Void;
	final onLocalOpen:Null<Void->Void>;
	public var touchPrimary:Bool = false;
	public var focusQuery:Bool = false;
	public final scroll = new ScrollController();
	public var replacement(default, null):String = "";
	public var previewVisible(default, null):Bool = false;
	var replaceExpanded:Bool = false;
	var observedGeneration:Int = -1;
	var observedRemote:Bool = false;
	var observedPreview:Null<search.ReplacementPreview>;
	var previewOffsets:Map<String, Int> = [];
	var queryValue:String;
	var listDragActive:Bool = false;
	var listDragStartY:Float = 0.0;

	public function new(application:Application, host:UiWorkbenchHost, requestFrame:Void->Void,
			remoteSearch:WorkspaceFileSearchController, openRemoteResult:FileSearchMatch->Void, ?onLocalOpen:Void->Void) {
		this.application = application;
		this.host = host;
		this.requestFrame = requestFrame;
		this.remoteSearch = remoteSearch;
		this.openRemoteResult = openRemoteResult;
		this.onLocalOpen = onLocalOpen;
		this.queryValue = application.search.workspaceSearch.query;
	}

	public function search(query:String):Void {
		queryValue = query == null ? "" : query;
		previewVisible = false;
		application.search.clearReplacementPreview();
		var isRemote = remoteSearch.search(queryValue, remoteSearch.mode, application.search.options.caseSensitive);
		if (!isRemote) {
			application.search.workspaceSearch.request(queryValue, application.search.options,
				application.settings.current.searchMaxResults);
		}
		scroll.jumpTo(0, 0);
		requestFrame();
	}

	/** Re-resolve the active source when the workspace attaches, disconnects, or changes. */
	public function workspaceAttachmentChanged():Void search(queryValue);

	public function preview(value:String):Bool {
		replacement = value;
		previewVisible = application.search.previewWorkspaceReplacement(value);
		scroll.jumpTo(0, 0);
		requestFrame();
		return previewVisible;
	}

	function touchChip(label:String, key:String, selected:Bool, accessibilityLabel:String, onClick:Void->Void):Button {
		var style = new LayoutStyle();
		style.width = LayoutAxis.fit(TOUCH_CHIP_HEIGHT);
		style.height = LayoutAxis.fixed(TOUCH_CHIP_HEIGHT);
		style.padding = new Insets(12.0, 0.0, 12.0, 0.0);
		style.radiusTopLeft = style.radiusTopRight = style.radiusBottomLeft = style.radiusBottomRight = 8.0;
		return new Button(label, style, onClick, key, true, selected ? ButtonVariant.Primary : ButtonVariant.Secondary,
			selected, null, null, null, null, null, null, null, null, accessibilityLabel);
	}

	static function splitFileAndDir(path:String):{name:String, dir:String} {
		var slash = path.lastIndexOf("/");
		var backslash = path.lastIndexOf("\\");
		if (backslash > slash) slash = backslash;
		if (slash < 0) return {name: path, dir: ""};
		return {name: path.substring(slash + 1), dir: path.substring(0, slash)};
	}

	static function mobileResultCard(key:String, primaryTitle:String, parentDir:String, snippetText:String,
			tokens:ThemeTokens, onClick:Void->Void, accessibilityLabel:String):Button {
		var line1Children:Array<KeyedView> = [
			new KeyedView("file", new MiddleEllipsisText(key + "-file", primaryTitle, false,
				new TextStyleOverride(null, 14.0, null, TextWrap.None, null, null, null, tokens.textPrimary)))
		];
		if (parentDir.length > 0) {
			line1Children.push(new KeyedView("dir", new MiddleEllipsisText(key + "-dir", parentDir, true,
				new TextStyleOverride(null, 12.0, null, TextWrap.None, null, null, null, tokens.textSecondary))));
		}
		var line1Style = new LayoutStyle();
		line1Style.width = LayoutAxis.grow();
		line1Style.childGap = 6.0;
		line1Style.childAlignY = LayoutAlignmentY.Center;
		line1Style.clipHorizontal = true;

		var trimmedSnippet = StringTools.trim(snippetText);
		var line2 = new MiddleEllipsisText(key + "-snippet", trimmedSnippet.length > 0 ? trimmedSnippet : parentDir, false,
			new TextStyleOverride(FontFamily.Monospace, 12.0, null, TextWrap.None, null, null, null, tokens.textSecondary));

		var cardStyle = new LayoutStyle();
		cardStyle.width = LayoutAxis.grow();
		cardStyle.height = LayoutAxis.fixed(MOBILE_CARD_HEIGHT);
		cardStyle.padding = new Insets(10.0, 8.0, 10.0, 8.0);
		cardStyle.childGap = 4.0;

		var cardView = new Column(key + "-card", [
			new KeyedView("line1", new Row(key + "-line1", line1Children, line1Style)),
			new KeyedView("line2", line2)
		], cardStyle);

		var buttonStyle = new LayoutStyle();
		buttonStyle.width = LayoutAxis.grow();
		buttonStyle.height = LayoutAxis.fixed(MOBILE_CARD_HEIGHT);
		buttonStyle.padding = new Insets(0.0, 0.0, 0.0, 0.0);
		return new Button("", buttonStyle, onClick, key, true, ButtonVariant.Navigation, false, null, null, null, null,
			null, cardView, false, null, accessibilityLabel);
	}

	function withScrollKeyboardDismiss(context:BuildContext, list:View, touch:Bool):View {
		if (!touch) return list;
		var mod = new RootModifier();
		mod.on(UiEventKind.Scroll, function(_) {
			if (context.textInput.isActive()) context.textInput.deactivate();
		}, UiEventPhase.Capture);
		mod.on(UiEventKind.PointerDown, function(event) {
			listDragActive = true;
			listDragStartY = event.y;
		}, UiEventPhase.Capture);
		mod.on(UiEventKind.PointerMove, function(event) {
			if (!listDragActive) return;
			if (Math.abs(event.y - listDragStartY) >= SCROLL_DISMISS_SLOP) {
				listDragActive = false;
				if (context.textInput.isActive()) context.textInput.deactivate();
			}
		}, UiEventPhase.Capture);
		var endDrag = function(_:haxeon.ui.core.UiEvent) listDragActive = false;
		mod.on(UiEventKind.PointerUp, endDrag, UiEventPhase.Capture);
		mod.on(UiEventKind.PointerCancel, endDrag, UiEventPhase.Capture);
		return mod.modify(list);
	}

	public function build(context:BuildContext):ViewRoot {
		var search = application.search.workspaceSearch;
		if (!remoteSearch.active && queryValue != search.query) queryValue = search.query;
		var remoteActive = remoteSearch.active;
		var generation = remoteActive ? -remoteSearch.generation - 1 : search.generation;
		if (observedGeneration != generation || observedRemote != remoteActive) {
			observedGeneration = generation;
			observedRemote = remoteActive;
			previewVisible = false;
			scroll.jumpTo(0, 0);
		}
		var touch = touchPrimary || context.environment.pointer == EnvironmentPointer.Coarse
			|| context.environment.platform == "android" || context.environment.platform == "ios";
		var tokens = context.theme.tokens;
		var style = fill();
		style.padding = touch ? new Insets(10, 8, 10, 8) : new Insets(6, 8, 6, 8);
		style.childGap = touch ? 8.0 : 4.0;
		var searchFieldStyle:Null<LayoutStyle> = null;
		if (touch) {
			var sf = new LayoutStyle();
			sf.width = LayoutAxis.grow();
			sf.height = LayoutAxis.fixed(TOUCH_CHIP_HEIGHT);
			searchFieldStyle = sf;
		}
		var input = new SearchField("workspace-search-query", queryValue, this.search, searchFieldStyle, "Search in projects");
		// The query's text field, found in its own root as the "Search in projects" field.
		var queryRoot:Null<ViewRoot> = null;
		var query = new RootModifier();
		query.onRoot(function(root) queryRoot = root);
		var rows:Array<KeyedView> = [new KeyedView("query", query.modify(input))];
		if (remoteActive) {
			if (touch) {
				var modeChip = touchChip(remoteSearch.mode == "content" ? "Contents" : "File names",
					"workspace-search-remote-mode", false,
					remoteSearch.mode == "content"
					? "Search file contents; activate to search file names"
					: "Search file names; activate to search file contents",
					function() {
						remoteSearch.toggleMode();
						this.search(queryValue);
					});
				var caseChip = touchChip("Aa", "workspace-search-case", application.search.options.caseSensitive,
					"Match case", function() {
						application.search.options.caseSensitive = !application.search.options.caseSensitive;
						this.search(queryValue);
					});
				var chipRowStyle = new LayoutStyle();
				chipRowStyle.width = LayoutAxis.grow();
				chipRowStyle.height = LayoutAxis.fixed(TOUCH_CHIP_HEIGHT);
				chipRowStyle.childGap = 8.0;
				chipRowStyle.childAlignY = LayoutAlignmentY.Center;
				rows.push(new KeyedView("chips", new Row("workspace-search-chips", [
					new KeyedView("mode", modeChip),
					new KeyedView("case", caseChip)
				], chipRowStyle)));
			} else {
				var modeButton = new Button(remoteSearch.mode == "content" ? "Contents" : "File names", null, function() {
					remoteSearch.toggleMode();
					this.search(queryValue);
				}, "workspace-search-remote-mode", null, null, null, null, null, null, null, null, null, null, null,
					remoteSearch.mode == "content"
					? "Search file contents; activate to search file names"
					: "Search file names; activate to search file contents");
				rows.push(new KeyedView("remote-mode", modeButton));
			}
			rows.push(new KeyedView("status", new Text(remoteStatus(), null, tokens.textSecondary,
				touch ? TextStyleOverride.text(12.0) : null)));
			if (remoteSearch.error != null) rows.push(new KeyedView("error", new Text(remoteSearch.error, null, tokens.danger)));
			var list = new VirtualList("workspace-remote-search-results", remoteSearch.results.length, touch ? MOBILE_CARD_HEIGHT : 48,
				function(index) {
					var match = remoteSearch.results[index];
					var location = match.line < 0 ? "" : ":" + (match.line + 1);
					var preview = match.line < 0 ? "" : "  " + match.preview;
					var folder = remoteSearch.rootLabel(match);
					var path = displayPath(match.path);
					var label = (folder == null ? "" : folder + " · ") + (match.kind == "directory" ? "Folder · " : "") + path + location + preview;
					var onOpen = function() {
						if (generation != -remoteSearch.generation - 1 || !remoteSearch.active) return;
						if (touch && context.textInput.isActive()) context.textInput.deactivate();
						if (openRemoteResult != null) openRemoteResult(match);
					};
					if (touch) {
						var split = splitFileAndDir(path);
						var parentDir = (folder == null ? "" : folder + (split.dir.length > 0 ? "/" : "")) + split.dir;
						var title = (match.kind == "directory" ? "Folder · " : "") + split.name + location;
						var snip = match.line < 0 ? (match.kind == "directory" ? "Folder" : path) : match.preview;
						return mobileResultCard("workspace-remote-search-result-" + index, title, parentDir, snip, tokens, onOpen, label);
					}
					return new Button(label, rowStyle(48), onOpen, "workspace-remote-search-result-" + index, null, null, null, null, null, null, null, null, null, null, null,
						label);
				}, fill(), null, scroll);
			rows.push(new KeyedView("results", withScrollKeyboardDismiss(context, list, touch)));
		} else {
			if (touch) {
				var caseChip = touchChip("Aa", "workspace-search-case", application.search.options.caseSensitive,
					"Match case", function() {
						application.search.options.caseSensitive = !application.search.options.caseSensitive;
						this.search(queryValue);
					});
				var replaceChip = touchChip("Replace", "workspace-search-replace-toggle", replaceExpanded,
					"Toggle replace", function() {
						replaceExpanded = !replaceExpanded;
						requestFrame();
					});
				var chipRowStyle = new LayoutStyle();
				chipRowStyle.width = LayoutAxis.grow();
				chipRowStyle.height = LayoutAxis.fixed(TOUCH_CHIP_HEIGHT);
				chipRowStyle.childGap = 8.0;
				chipRowStyle.childAlignY = LayoutAlignmentY.Center;
				rows.push(new KeyedView("chips", new Row("workspace-search-chips", [
					new KeyedView("case", caseChip),
					new KeyedView("replace", replaceChip)
				], chipRowStyle)));
			}
			if (!touch || replaceExpanded) {
				var replaceStyle = new LayoutStyle();
				replaceStyle.width = LayoutAxis.grow();
				if (touch) replaceStyle.height = LayoutAxis.fixed(TOUCH_CHIP_HEIGHT);
				var replace = new TextField("workspace-search-replacement", replacement, function(value) {
					replacement = value; previewVisible = false; application.search.clearReplacementPreview(); requestFrame();
				}, replaceStyle, placeholder:"Replace with…");
				var previewBtnStyle:Null<LayoutStyle> = null;
				if (touch) {
					var ps = new LayoutStyle();
					ps.width = LayoutAxis.grow();
					ps.height = LayoutAxis.fixed(TOUCH_CHIP_HEIGHT);
					previewBtnStyle = ps;
				}
				var previewButton = new Button("Preview replacement", previewBtnStyle, function() preview(replacement), "workspace-search-preview",
					search.complete && !search.capped && search.errors.length == 0 && search.results.length > 0);
				rows.push(new KeyedView("replacement", replace));
				rows.push(new KeyedView("preview", previewButton));
			}
			var status = queryValue.length == 0 ? "Search the open projects" : search.complete
				? search.results.length + " results" : "Searching… " + search.results.length + " results";
			if (search.capped) status += " (limit reached)";
			if (search.errors.length > 0) status += " — " + search.errors.length + " errors";
			rows.push(new KeyedView("status", new Text(status, null, tokens.textSecondary,
				touch ? TextStyleOverride.text(12.0) : null)));
			if (search.errors.length > 0) rows.push(new KeyedView("error", new Text(search.errors[0], null, tokens.danger)));
		}
		var snapshot = remoteActive ? null : application.search.replacementPreview;
		if (!remoteActive && previewVisible && snapshot != null) {
			if (observedPreview != snapshot) { observedPreview = snapshot; previewOffsets.clear(); }
			rows.push(new KeyedView("summary", new Text(snapshot.matchCount + " replacements in " + snapshot.files.length + " files")));
			var applyBtnStyle:Null<LayoutStyle> = null;
			if (touch) {
				var as = new LayoutStyle();
				as.width = LayoutAxis.grow();
				as.height = LayoutAxis.fixed(TOUCH_CHIP_HEIGHT);
				applyBtnStyle = as;
			}
			rows.push(new KeyedView("apply", new Button("Apply preview", applyBtnStyle, function() {
				if (application.search.replacementPreview != snapshot || search.generation != snapshot.searchGeneration) return;
				application.search.applyWorkspaceReplacement(); previewVisible = false; this.search(queryValue);
			}, "workspace-search-apply")));
			var previewList = new VirtualList("workspace-replacement-files", snapshot.files.length, 96,
				function(index) {
					var file = snapshot.files[index];
					var known = previewOffsets.get(file.path);
					var changed = known ?? firstDifference(file.originalText, file.proposedText);
					if (known == null) previewOffsets.set(file.path, changed);
					return new Column("preview-file-" + index, [new KeyedView("path", new Text(displayPath(file.path) + " (" + file.matchCount + ")")),
						new KeyedView("before", new Text("- " + snippet(file.originalText, changed))),
						new KeyedView("after", new Text("+ " + snippet(file.proposedText, changed)))], rowStyle(96));
				}, fill(), null, scroll);
			rows.push(new KeyedView("results", withScrollKeyboardDismiss(context, previewList, touch)));
		} else if (!remoteActive) {
			var localList = new VirtualList("workspace-search-results", host.workspaceSearchResults.length, touch ? MOBILE_CARD_HEIGHT : 48,
				function(index) {
					var match = host.workspaceSearchResults[index];
					var path = displayPath(match.path);
					var onOpen = function() {
						if (search.generation != generation) return;
						if (touch && context.textInput.isActive()) context.textInput.deactivate();
						if (!host.activateSearchResult(index)) this.search(queryValue);
						else if (onLocalOpen != null) onLocalOpen();
						requestFrame();
					};
					var accLabel = match.path + ":" + (match.line + 1) + ":" + (match.column + 1) + " " + match.preview;
					if (touch) {
						var split = splitFileAndDir(path);
						return mobileResultCard("workspace-search-result-" + index,
							split.name + ":" + (match.line + 1), split.dir, match.preview, tokens, onOpen, accLabel);
					}
					return new Button(path + ":" + (match.line + 1) + ":" + (match.column + 1) + "  " + match.preview,
						rowStyle(48), onOpen, "workspace-search-result-" + index, null, null, null, null, null, null, null, null, null, null, null,
						accLabel);
				}, fill(), null, scroll);
			rows.push(new KeyedView("results", withScrollKeyboardDismiss(context, localList, touch)));
		}
		var node = new Column("workspace-search-panel", rows, style).build(context);
		var built = queryRoot;
		if (focusQuery && built != null) {
			var inputNode = ViewRoots.firstWithRole(built, haxeon.ui.semantics.Semantics.AccessibilityRole.TextField);
			if (inputNode != null) { context.requestFocusAfterLayout(inputNode); focusQuery = false; }
		}
		return node;
	}

	function remoteStatus():String {
		if (remoteSearch.query.length == 0) return "Search the connected workspace";
		if (remoteSearch.error != null) return "Workspace search failed";
		var status = remoteSearch.complete ? remoteSearch.results.length + " results" :
			(remoteSearch.waiting ? "Waiting to search…" : "Searching…") + " " + remoteSearch.results.length + " results";
		if (remoteSearch.truncated) status += " (limit reached)";
		if (remoteSearch.skippedEntries > 0) status += " · " + remoteSearch.skippedEntries + " skipped";
		else if (!remoteSearch.complete && remoteSearch.scannedEntries > 0) status += " · " + remoteSearch.scannedEntries + " entries scanned";
		return status;
	}

	function displayPath(path:String):String {
		for (root in application.activeContext.roots) if (StringTools.startsWith(path, root + "/")) {
			var relative = path.substring(root.length + 1);
			return application.activeContext.roots.length == 1 ? relative :
				haxe.io.Path.withoutDirectory(root) + "/" + relative;
		}
		return path;
	}

	static function firstDifference(before:String, after:String):Int {
		var offset = 0, limit = Std.int(Math.min(before.length, after.length));
		while (offset < limit && before.charCodeAt(offset) == after.charCodeAt(offset)) offset++;
		return offset;
	}

	static function snippet(value:String, offset:Int):String {
		var start = value.lastIndexOf("\n", offset > 0 ? offset - 1 : 0) + 1;
		var end = value.indexOf("\n", offset);
		if (end < 0) end = value.length;
		return value.substring(start, Std.int(Math.min(end, start + 160)));
	}

	static function rowStyle(height:Float):LayoutStyle {
		var style = new LayoutStyle(); style.width = LayoutAxis.grow(); style.height = LayoutAxis.fixed(height); return style;
	}
	static function fill():LayoutStyle {
		var style = new LayoutStyle(); style.width = LayoutAxis.grow(); style.height = LayoutAxis.grow(); return style;
	}
}
