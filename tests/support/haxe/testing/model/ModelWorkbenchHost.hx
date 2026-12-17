package testing.model;

import view.View;
import view.LayoutKind;

import build.BuildDiagnostic;
import build.BuildLog;
import commandview.CommandViewProvider;
import completion.CompletionItem;
import core.DocumentManager;
import core.FileActions;
import core.FocusManager;
import core.WelcomeActions;
import core.WorkbenchHost;
import editor.Document;
import testing.model.EditorViewportModel;
import language.SignatureHelp;
import style.Theme;
import workspace.Workspace;
import commandview.CommandView;
import search.DocumentSearch;
import search.SearchMatch;
import sys.FileSystem;
import editor.BufferPosition;
import feedback.NotificationCenter;
import feedback.NotificationKind;
import feedback.Problem;
import config.Settings;
import testing.model.ModelClipboard;
import plugin.PluginPanelRegistry;
import plugin.PluginDecorationRegistry;
import plugin.PluginStatusRegistry;
import platform.TextInputArea;
import feedback.ProblemRegistry;

class ModelWorkbenchHost implements WorkbenchHost {
	public static inline final TAB_WIDTH = 180;
	public final node:testing.model.ModelLayoutNode;
	public var tabs(get, never):ModelTabGroup;
	public var activeLeaf(default, null):testing.model.ModelLayoutNode;
	public final metrics:testing.model.ModelTextMetrics;
	public final theme:Theme;
	final focus:FocusManager;
	final documents:DocumentManager;
	public final workspace:Workspace;
	public final sidebar:ModelSidebar;
	public final searchSidebar:ModelSearchSidebar;
	public final commandView:CommandView;
	public final welcome:ModelWelcomeView;
	public final contextMenu:ModelContextMenu;
	public final languagePopup:ModelAnchoredPopup;
	public final problems:ProblemRegistry;
	public var createFileRequest:Void->Void = function() {};
	public var createFolderRequest:Void->Void = function() {};
	public var renameFileRequest:Void->Void = function() {};
	public var deleteFileRequest:Void->Void = function() {};
	var problemActivationHandler:Problem->Void = function(problem) {};
	var buildDiagnosticHandler:BuildDiagnostic->Void = function(diagnostic) {};
	public var searchVisible(default, null):Bool = false;
	public final notifications:NotificationCenter;
	public final status:ModelStatusView;
	public final pluginPanels:PluginPanelRegistry;
	public final pluginDecorations:PluginDecorationRegistry;
	public final pluginStatusItems:PluginStatusRegistry;
	public var sidebarVisible(default, null):Bool = true;
	public var displayScaleMilli(default, null):Int;
	public var closeRequest:Void->Void;
	var width:Int;
	var height:Int;
	var draggingDivider:Null<testing.model.ModelLayoutNode>;
	var draggingSidebar:Bool = false;
	var pointerX:Int = -1;
	var pointerY:Int = -1;
	var draggedTabLeaf:Null<testing.model.ModelLayoutNode>;
	var draggedTabView:Null<View>;
	var draggedTabStartX:Int = 0;
	var draggedTabStartY:Int = 0;
	var draggingTab:Bool = false;

	public function new(metrics:testing.model.ModelTextMetrics, theme:Theme, focus:FocusManager, workspace:Workspace, width:Int, height:Int, ?settings:Settings) {
		this.metrics = metrics;
		this.theme = theme;
		this.focus = focus;
		this.workspace = workspace;
		this.documents = workspace.documents;
		sidebar = new ModelSidebar(workspace);
		searchSidebar = new ModelSearchSidebar();
		commandView = new CommandView();
		ModelClipboard.attach(commandView.input);
		welcome = new ModelWelcomeView();
		contextMenu = new ModelContextMenu();
		languagePopup = new ModelAnchoredPopup();
		problems = new ProblemRegistry();
		notifications = new NotificationCenter();
		pluginPanels = new PluginPanelRegistry();
		pluginDecorations = new PluginDecorationRegistry();
		pluginStatusItems = new PluginStatusRegistry();
		status = new ModelStatusView(metrics, theme, settings == null ? new Settings() : settings, pluginStatusItems, problems);
		closeRequest = function() {};
		this.width = width;
		this.height = height;
		displayScaleMilli = 1000;
		node = new testing.model.ModelLayoutNode(focus, documents);
		activeLeaf = node;
		setNodeBounds();
	}

	function get_tabs():ModelTabGroup
		return activeLeaf.tabs;

	public function activateLeaf(leaf:testing.model.ModelLayoutNode):Void {
		if (!leaf.isLeaf()) throw "only leaf nodes can receive focus";
		activeLeaf = leaf;
		focus.activate(leaf.tabs.activeView);
	}

	public function focusPane(horizontal:Int, vertical:Int):Bool {
		var target = neighboringLeaf(activeLeaf, horizontal, vertical);
		if (target == null) return false;
		activateLeaf(target);
		return true;
	}

	public function moveActiveTab(horizontal:Int, vertical:Int):Bool {
		var source = activeLeaf, target = neighboringLeaf(source, horizontal, vertical), moving = source.tabs.activeView;
		if (target == null || moving == null) return false;
		var document = moving.getDocument();
		if (document != null) {
			for (view in target.tabs.views)
				if (view.getDocument() == document) {
					source.tabs.close(moving, true);
					activateLeaf(target);
					target.tabs.setActive(view);
					return true;
				}
		}
		if (!source.tabs.detach(moving)) return false;
		activateLeaf(target);
		target.tabs.add(moving);
		moving.setBounds(target.x, target.y, target.width, target.height);
		return true;
	}

	public function reorderActiveTab(delta:Int):Bool return tabs.reorderActive(delta);

	public function revealDocument(document:Document):Bool {
		for (view in tabs.views) if (view.getDocument() == document) { tabs.setActive(view); return true; }
		var view = node.findDocument(document);
		if (view == null) return false;
		var leaf = leafForView(node, view);
		if (leaf == null) return false;
		activateLeaf(leaf);
		tabs.setActive(view);
		return true;
	}

	public function captureCloseActiveTab(force:Bool):Void->Bool {
		var view = tabs.activeView;
		return function() {
			if (view == null) return false;
			var leaf = leafForView(node, view);
			if (leaf == null) return false;
			activateLeaf(leaf);
			tabs.setActive(view);
			return closeActiveTab(force);
		};
	}

	public function canCloseTabsToRight():Bool {
		var view = tabs.activeView;
		if (view == null) return false;
		var index = tabs.views.indexOf(view);
		return index >= 0 && index < tabs.views.length - 1;
	}

	public function captureCloseTabsToRight(force:Bool):Void->Bool {
		var view = tabs.activeView;
		return function() {
			if (view == null) return false;
			var leaf = leafForView(node, view);
			if (leaf == null) return false;
			activateLeaf(leaf);
			tabs.setActive(view);
			return closeTabsToRight(force);
		};
	}

	public function captureCloseActivePane(force:Bool):Void->Bool {
		var leaf = activeLeaf;
		return function() {
			var leaves:Array<ModelLayoutNode> = [];
			collectLeaves(node, leaves);
			if (leaves.indexOf(leaf) < 0) return false;
			activateLeaf(leaf);
			return closeActivePane(force);
		};
	}

	public function visibleDocuments():Array<Document> {
		var result:Array<Document> = [];
		function visit(leaf:testing.model.ModelLayoutNode):Void {
			if (leaf.isLeaf()) {
				var view = leaf.tabs.activeView;
				if (view != null && view.getDocument() != null) result.push(view.getDocument());
			} else {
				visit(leaf.requireFirst());
				visit(leaf.requireSecond());
			}
		}
		visit(node);
		return result;
	}

	public function openDocument(document:Document):View {
		if (document.hasBackingPath()) sidebar.selectPath(document.requirePath());
		var existing = node.findDocument(document);
		if (existing != null) {
			var leaf = leafForView(node, existing);
			if (leaf != null) activateLeaf(leaf);
			tabs.setActive(existing);
			return existing;
		}
		var view = new ModelDocumentView(document, metrics, theme, activeLeaf.width, activeLeaf.height, pluginDecorations);
		view.setBounds(activeLeaf.x, activeLeaf.y, activeLeaf.width, activeLeaf.height);
		return tabs.add(view);
	}

	public function openAuxiliary(view:View):View {
		view.setBounds(activeLeaf.x, activeLeaf.y, activeLeaf.width, activeLeaf.height);
		return tabs.add(view);
	}

	public function splitActive(kind:LayoutKind, ?newFirst:Bool):Bool {
		if (kind == LayoutKind.Leaf) return false;
		var sourceView = tabs.activeView, created = activeLeaf.split(kind, newFirst == true);
		if (sourceView != null) {
			var document = sourceView.getDocument();
			if (document != null)
				created.tabs.add(new ModelDocumentView(document, metrics, theme, created.width, created.height, pluginDecorations));
		}
		activateLeaf(created);
		return true;
	}

	public function closeDocument(document:Document):Bool {
		if (document.dirty) return false;
		function closeViews(current:testing.model.ModelLayoutNode):Void {
			if (current.isLeaf()) {
				for (view in current.tabs.views.copy())
					if (view.getDocument() == document) current.tabs.close(view);
			} else {
				closeViews(current.requireFirst());
				closeViews(current.requireSecond());
			}
		}
		closeViews(node);
		focus.activate(activeLeaf.tabs.activeView);
		return true;
	}

	public function closeActiveTab(force:Bool):Bool {
		var view = tabs.activeView;
		if (view == null || !tabs.close(view, force)) return false;
		var document = view.getDocument();
		if (document != null && !node.containsDocument(document))
			documents.close(document, true);
		return true;
	}

	public function canCloseActiveTab():Bool return tabs.activeView != null;
	public function switchActiveTab(delta:Int):Bool {
		if (tabs.activeView == null) return false;
		tabs.switchBy(delta);
		return true;
	}

	public function documentsLostByClosingActiveTab():Array<Document> {
		var view = tabs.activeView;
		if (view == null) return [];
		var document = view.getDocument();
		return document != null && !containsDocumentExcept(node, document, [view]) ? [document] : [];
	}

	public function documentsLostByClosingActivePane():Array<Document> {
		if (activeLeaf == node) return [];
		var result:Array<Document> = [], excluded = activeLeaf.tabs.views;
		for (view in excluded) {
			var document = view.getDocument();
			if (document != null && result.indexOf(document) < 0 && !containsDocumentExcept(node, document, excluded)) result.push(document);
		}
		return result;
	}

	public function documentsLostByClosingTabsToRight():Array<Document> {
		var view = tabs.activeView;
		if (view == null) return [];
		var index = tabs.views.indexOf(view);
		if (index < 0 || index >= tabs.views.length - 1) return [];
		var targets = tabs.views.slice(index + 1);
		var result:Array<Document> = [];
		for (target in targets) {
			var document = target.getDocument();
			if (document != null && result.indexOf(document) < 0 && !containsDocumentExcept(node, document, targets)) result.push(document);
		}
		return result;
	}

	public function closeTabsToRight(force:Bool):Bool {
		var view = tabs.activeView;
		if (view == null) return false;
		var index = tabs.views.indexOf(view);
		if (index < 0 || index >= tabs.views.length - 1) return false;
		var targets = tabs.views.slice(index + 1);
		if (!force) for (target in targets) if (target.isDirty()) return false;
		var documentsToCheck:Array<Document> = [];
		var cursor = targets.length - 1;
		while (cursor >= 0) {
			var target = targets[cursor--];
			var document = target.getDocument();
			if (document != null && documentsToCheck.indexOf(document) < 0) documentsToCheck.push(document);
			tabs.close(target);
		}
		for (document in documentsToCheck)
			if (!node.containsDocument(document)) documents.close(document, true);
		focus.activate(tabs.activeView);
		return true;
	}

	function containsDocumentExcept(current:testing.model.ModelLayoutNode, document:Document, excluded:Array<View>):Bool {
		if (current.isLeaf()) {
			for (view in current.tabs.views)
				if (excluded.indexOf(view) < 0 && view.getDocument() == document) return true;
			return false;
		}
		return containsDocumentExcept(current.requireFirst(), document, excluded)
			|| containsDocumentExcept(current.requireSecond(), document, excluded);
	}

	public function closeActivePane(force:Bool):Bool {
		if (activeLeaf == node) return false;
		for (view in activeLeaf.tabs.views)
			if (view.isDirty() && !force) return false;
		var closing = activeLeaf, documentsToCheck:Array<Document> = [];
		for (view in closing.tabs.views) {
			var document = view.getDocument();
			if (document != null) documentsToCheck.push(document);
		}
		if (!node.collapse(closing)) return false;
		closing.disposeViews();
		activeLeaf = node.firstLeaf();
		focus.activate(activeLeaf.tabs.activeView);
		for (document in documentsToCheck)
			if (!node.containsDocument(document)) documents.close(document, true);
		return true;
	}

	public function resize(width:Int, height:Int):Void {
		this.width = width;
		this.height = height;
		if (sidebarVisible) setSidebarWidth(sidebar.width); else setNodeBounds();
	}

	public function displayScaleChanged(scaleMilli:Int):Void {
		if (scaleMilli <= 0) throw "display scale must be positive";
		displayScaleMilli = scaleMilli;
		setNodeBounds();
	}

	public function setSidebarWidth(width:Int):Void {
		var maximum = this.width - testing.model.ModelLayoutNode.MIN_SIZE;
		if (maximum < 0) maximum = 0;
		if (width < 120) width = 120;
		if (width > maximum) width = maximum;
		sidebar.width = width;
		searchSidebar.width = width;
		setNodeBounds();
	}

	public function toggleSidebar():Bool {
		sidebarVisible = !sidebarVisible;
		setNodeBounds();
		return true;
	}

	function setNodeBounds():Void {
		var sidebarWidth = sidebarVisible ? sidebar.width : 0, contentWidth = width - sidebarWidth;
		if (contentWidth < 0) contentWidth = 0;
		var contentHeight = height - ModelStatusView.HEIGHT;
		if (contentHeight < 0) contentHeight = 0;
		node.setBounds(sidebarWidth, 0, contentWidth, contentHeight);
	}

	public function textInput(text:String):Void {
		if (tabs.activeView != null) tabs.activeView.textInput(text);
	}

	public function setComposition(text:String, start:Int, length:Int):Void {
		if (commandView.active) commandView.setComposition(text, start, length);
		else if (tabs.activeView != null) tabs.activeView.setComposition(text, start, length);
	}

	public function clearComposition():Void {
		commandView.clearComposition();
		if (tabs.activeView != null) tabs.activeView.clearComposition();
	}

	public function textInputArea():Null<TextInputArea> {
		if (commandView.active) return commandView.textInputArea(metrics.textWidth, width);
		return tabs.activeView == null ? null : tabs.activeView.textInputArea();
	}

	public function selectionChanged():Void {}

	public function cursorChanged():Void {
		if (tabs.activeView != null) tabs.activeView.cursorChanged();
	}

	public function wheel(vertical:Int, horizontal:Int):Void {
		if (commandView.active) {
			commandView.wheel(vertical);
			return;
		}
		if (tabs.activeView != null) tabs.activeView.wheel(vertical, horizontal);
	}

	public function mouseDown(button:Int, x:Int, y:Int, clicks:Int = 1):Void {
		if (commandView.active) {
			commandView.mouseDown(button, x, y, width, height);
			return;
		}
		if (contextMenu.mouseDown(button, x, y)) return;
		if (button == 3) {
			openContextMenu(x, y);
			return;
		}
		if (button == 1 && sidebarVisible && x >= sidebar.width - 3 && x <= sidebar.width + 3) {
			draggingSidebar = true;
			return;
		}
		if (button == 1 && sidebarVisible && x < sidebar.width) {
			if (searchVisible) {
				var match = searchSidebar.mouseDown(x, y);
				if (match != null) openSearchMatch(match);
			} else {
				var path = sidebar.mouseDown(x, y);
				if (path != null) openDocument(documents.open(path));
			}
			return;
		}
		if (button == 1) {
			var divider = node.dividerAt(x, y);
			if (divider != null) {
				draggingDivider = divider;
				return;
			}
		}
		var leaf = node.leafAt(x, y);
		if (leaf == null) return;
		activateLeaf(leaf);
		if (leaf.tabs.activeView == null && button == 1) {
			welcome.mouseDown(x, y, leaf.x, leaf.y, leaf.width, leaf.height);
			return;
		}
		if (button == 1 && y < leaf.y + EditorViewportModel.HEADER_HEIGHT) {
			var start = visibleTabStart(leaf), index = start + Std.int((x - leaf.x) / TAB_WIDTH), localX = (x - leaf.x) % TAB_WIDTH;
			if (index >= 0 && index < tabs.views.length) {
				tabs.setActive(tabs.views[index]);
				if (localX >= TAB_WIDTH - 22) closeRequest(); else {
					draggedTabLeaf = leaf;
					draggedTabView = tabs.views[index];
					draggedTabStartX = x;
					draggedTabStartY = y;
				}
			}
			return;
		}
		if (tabs.activeView != null) tabs.activeView.mouseDown(button, x, y, clicks);
	}

	public function mouseMove(x:Int, y:Int):Void {
		pointerX = x;
		pointerY = y;
		if (commandView.active) {
			commandView.mouseMove(x, y, width, height);
			return;
		}
		welcome.mouseMove(x, y);
		contextMenu.mouseMove(x, y);
		if (draggedTabView != null && !draggingTab) {
			var dx = x - draggedTabStartX, dy = y - draggedTabStartY;
			if (dx * dx + dy * dy > 36) draggingTab = true;
		}
		if (draggingSidebar) {
			setSidebarWidth(x);
			return;
		}
		if (draggingDivider != null) {
			draggingDivider.moveDivider(x, y);
			return;
		}
		if (tabs.activeView != null) tabs.activeView.mouseMove(x, y);
	}

	public function mouseUp(button:Int):Void {
		if (commandView.active) return;
		if (button == 1) {
			if (draggingTab) dropDraggedTab(pointerX, pointerY);
			draggedTabLeaf = null;
			draggedTabView = null;
			draggingTab = false;
			draggingDivider = null;
			draggingSidebar = false;
		}
		if (tabs.activeView != null) tabs.activeView.mouseUp(button);
	}

	public function update():Void {
		var leaves:Array<ModelLayoutNode> = [];
		collectLeaves(node, leaves);
		for (leaf in leaves) for (value in leaf.tabs.views) {
			if (value.getDocument() != null) {
				var document:ModelDocumentView = cast value;
				document.editor.update();
			}
		}
	}

	function dropDraggedTab(x:Int, y:Int):Void {
		var source = draggedTabLeaf, moving = draggedTabView, target = node.leafAt(x, y);
		if (source == null || moving == null || target == null) return;
		var sourceTabs = source.tabs;
		if (target == source && y < target.y + EditorViewportModel.HEADER_HEIGHT) {
			var index = visibleTabStart(target) + Std.int((x - target.x) / TAB_WIDTH);
			if (index > target.tabs.views.length) index = target.tabs.views.length;
			source.tabs.detach(moving);
			target.tabs.insert(moving, index);
			activateLeaf(target);
			return;
		}
		var edgeX = Std.int(target.width / 4), edgeY = Std.int(target.height / 4), destination = target;
		if (x < target.x + edgeX) destination = target.split(LayoutKind.Horizontal, true);
		else if (x >= target.x + target.width - edgeX) destination = target.split(LayoutKind.Horizontal, false);
		else if (y < target.y + edgeY) destination = target.split(LayoutKind.Vertical, true);
		else if (y >= target.y + target.height - edgeY) destination = target.split(LayoutKind.Vertical, false);
		if (!sourceTabs.detach(moving)) return;
		destination.tabs.add(moving);
		moving.setBounds(destination.x, destination.y, destination.width, destination.height);
		activateLeaf(destination);
	}

	function openContextMenu(x:Int, y:Int):Void {
		var items:Array<ModelContextMenuItem> = [];
		if (sidebarVisible && x < sidebar.width && !searchVisible) {
			if (!sidebar.selectAt(x, y)) return;
			var selected = sidebar.activeNode();
			if (selected != null && !selected.directory)
				items.push(new ModelContextMenuItem("Open", function() { var path = sidebar.activate(); if (path != null) openDocument(documents.open(path)); }));
			items.push(new ModelContextMenuItem("New File", createFileRequest));
			items.push(new ModelContextMenuItem("New Folder", createFolderRequest));
			if (selected != null) {
				items.push(new ModelContextMenuItem("Rename / Move", renameFileRequest));
				items.push(new ModelContextMenuItem("Move to Trash", deleteFileRequest));
			}
		} else {
			var leaf = node.leafAt(x, y);
			if (leaf == null) return;
			activateLeaf(leaf);
			if (y < leaf.y + EditorViewportModel.HEADER_HEIGHT && leaf.tabs.activeView != null) {
				items.push(new ModelContextMenuItem("Close", closeRequest));
				items.push(new ModelContextMenuItem("Split Right", function() { splitActive(LayoutKind.Horizontal); }));
				items.push(new ModelContextMenuItem("Split Down", function() { splitActive(LayoutKind.Vertical); }));
			} else if (leaf.tabs.activeView != null) {
				var view = leaf.tabs.activeView;
				items.push(new ModelContextMenuItem("Cut", function() { view.cut(); }));
				items.push(new ModelContextMenuItem("Copy", function() { view.copy(); }));
				items.push(new ModelContextMenuItem("Paste", function() { view.paste(); }));
				items.push(new ModelContextMenuItem("Select All", function() { view.selectAll(); }));
				items.push(new ModelContextMenuItem("Show Problems", showProblems));
			}
		}
		contextMenu.open(x, y, items, width, height - ModelStatusView.HEIGHT);
	}

	public function showSearchResults(query:String, results:Array<SearchMatch>):Void {
		// As UiWorkbenchHost: only another query brings Search forward. A context change refreshes the empty query's
		// results, and that leaves the Explorer in front.
		if (searchSidebar.query != query) searchVisible = true;
		searchSidebar.setResults(query, results);
	}

	public function showProjectSidebar():Void
		searchVisible = false;

	public function searchMove(delta:Int):Bool
		return searchSidebar.selectBy(delta);

	public function searchActivate():Bool {
		var match = searchSidebar.active();
		if (match != null) openSearchMatch(match);
		return true;
	}

	public function openSearchMatch(match:SearchMatch):Void {
		var view = openDocument(documents.open(match.path));
		var document = view.getDocument();
		if (document != null) {
			if (DocumentSearch.valid(document, match)) {
				view.selectRange(new BufferPosition(match.line, match.column), new BufferPosition(match.line, match.column + match.length));
				view.cursorChanged();
			}
		}
	}

	public function setDocumentSearchMatches(results:Array<SearchMatch>):Void {
		clearSearchMatches(node);
		var view = tabs.activeView;
		if (view == null) return;
		view.setSearchMatches(results);
	}

	function clearSearchMatches(current:testing.model.ModelLayoutNode):Void {
		if (current.isLeaf()) {
			for (view in current.tabs.views) view.setSearchMatches([]);
			return;
		}
		clearSearchMatches(current.requireFirst());
		clearSearchMatches(current.requireSecond());
	}

	public function documentRenamed(document:Document):Void
		updateDocumentTitle(node, document);

	function updateDocumentTitle(current:testing.model.ModelLayoutNode, document:Document):Void {
		if (current.isLeaf()) {
			for (view in current.tabs.views) if (view.getDocument() == document) view.setTitle(document.title);
			return;
		}
		updateDocumentTitle(current.requireFirst(), document);
		updateDocumentTitle(current.requireSecond(), document);
	}

	public function sidebarMove(delta:Int):Bool
		return sidebar.selectBy(delta);

	public function sidebarActivate():Bool {
		var path = sidebar.activate();
		if (path == null) return true;
		openDocument(documents.open(path));
		return true;
	}

	function visibleTabCapacity(leaf:testing.model.ModelLayoutNode):Int {
		var result = Std.int(leaf.width / TAB_WIDTH);
		return result < 1 ? 1 : result;
	}

	function visibleTabStart(leaf:testing.model.ModelLayoutNode):Int {
		var active = leaf.tabs.activeView == null ? 0 : leaf.tabs.indexOf(leaf.tabs.activeView), capacity = visibleTabCapacity(leaf), start = active - capacity + 1;
		if (start < 0) start = 0;
		return start;
	}

	function neighboringLeaf(source:testing.model.ModelLayoutNode, horizontal:Int, vertical:Int):Null<testing.model.ModelLayoutNode> {
		var leaves:Array<testing.model.ModelLayoutNode> = [];
		collectLeaves(node, leaves);
		var sourceX = source.x + Std.int(source.width / 2), sourceY = source.y + Std.int(source.height / 2), best:Null<testing.model.ModelLayoutNode> = null,
			bestScore = 0x7fffffff;
		for (candidate in leaves) if (candidate != source) {
			var candidateX = candidate.x + Std.int(candidate.width / 2), candidateY = candidate.y + Std.int(candidate.height / 2),
				dx = candidateX - sourceX, dy = candidateY - sourceY;
			if (horizontal < 0 && dx >= 0 || horizontal > 0 && dx <= 0 || vertical < 0 && dy >= 0 || vertical > 0 && dy <= 0) continue;
			var primary = horizontal == 0 ? (dy < 0 ? -dy : dy) : (dx < 0 ? -dx : dx),
				secondary = horizontal == 0 ? (dx < 0 ? -dx : dx) : (dy < 0 ? -dy : dy), score = primary * 10000 + secondary;
			if (score < bestScore) { bestScore = score; best = candidate; }
		}
		return best;
	}

	function collectLeaves(current:testing.model.ModelLayoutNode, result:Array<testing.model.ModelLayoutNode>):Void {
		if (current.isLeaf()) result.push(current); else {
			collectLeaves(current.requireFirst(), result);
			collectLeaves(current.requireSecond(), result);
		}
	}

	function leafForView(current:testing.model.ModelLayoutNode, view:View):Null<testing.model.ModelLayoutNode> {
		if (current.isLeaf()) return current.tabs.indexOf(view) >= 0 ? current : null;
		var found = leafForView(current.requireFirst(), view);
		return found == null ? leafForView(current.requireSecond(), view) : found;
	}

	public function sessionLines():Array<String> {
		var result:Array<String> = [];
		appendSessionNode(node, "", result);
		result.push("A\t" + routeFor(node, activeLeaf, ""));
		return result;
	}

	function appendSessionNode(current:testing.model.ModelLayoutNode, route:String, result:Array<String>):Void {
		if (!current.isLeaf()) {
			result.push("S\t" + route + "\t" + (current.kind == LayoutKind.Horizontal ? "H" : "V") + "\t" + current.divider);
			appendSessionNode(current.requireFirst(), route + "0", result);
			appendSessionNode(current.requireSecond(), route + "1", result);
			return;
		}
		for (view in current.tabs.views) {
			var document = view.getDocument();
			if (document != null) {
				var reference = document.dirty || !document.hasBackingPath() ? document.recoveryId : document.requirePath(),
					kind = document.dirty || !document.hasBackingPath() ? "R" : "P";
				if (reference.indexOf("\t") < 0 && reference.indexOf("\n") < 0)
				result.push("T\t" + route + "\t" + (view == current.tabs.activeView ? "1" : "0") + "\t" + view.cursorLine() + "\t"
						+ view.cursorColumn() + "\t" + view.scrollX() + "\t" + view.scrollY() + "\t" + kind + "\t" + reference);
			}
		}
	}

	public function restoreSessionLines(lines:Array<String>, ?resolver:(String, String)->Null<Document>):Void {
		focus.activate(null);
		node.reset();
		activeLeaf = node;
		var requestedActive:Null<View> = null;
		for (line in lines) {
			var fields = line.split("\t");
			if (fields.length == 4 && fields[0] == "S" && (fields[2] == "H" || fields[2] == "V")) {
				var target = nodeAtRoute(fields[1]);
				if (target != null && target.isLeaf()) {
					target.split(fields[2] == "H" ? LayoutKind.Horizontal : LayoutKind.Vertical);
					target.setDivider(Std.parseInt(fields[3]));
				}
			}
		}
		for (line in lines) {
			var fields = line.split("\t");
			if (fields.length == 9 && fields[0] == "T") {
				var leaf = nodeAtRoute(fields[1]);
				if (leaf != null && leaf.isLeaf()) {
					var document = resolver == null ? resolveSessionDocument(fields[7], fields[8]) : resolver(fields[7], fields[8]);
					if (document == null) continue;
					var view = new ModelDocumentView(document, metrics, theme, leaf.width, leaf.height, pluginDecorations);
					view.setBounds(leaf.x, leaf.y, leaf.width, leaf.height);
					leaf.tabs.add(view);
					view.restoreCursor(Std.parseInt(fields[3]), Std.parseInt(fields[4]));
					view.restoreScroll(Std.parseInt(fields[5]), Std.parseInt(fields[6]));
					if (fields[2] == "1") {
						leaf.tabs.setActive(view);
					}
				}
			}
		}
		for (line in lines) {
			var fields = line.split("\t");
			if (fields.length == 2 && fields[0] == "A") {
				var leaf = nodeAtRoute(fields[1]);
				if (leaf != null && leaf.isLeaf()) requestedActive = leaf.tabs.activeView;
			}
		}
		node.pruneEmpty();
		activeLeaf = node.firstLeaf();
		if (requestedActive != null) {
			var requestedLeaf = leafForView(node, requestedActive);
			if (requestedLeaf != null) activateLeaf(requestedLeaf); else focus.activate(activeLeaf.tabs.activeView);
		} else focus.activate(activeLeaf.tabs.activeView);
		setNodeBounds();
	}

	function resolveSessionDocument(kind:String, reference:String):Null<Document> {
		if (kind != "P" || !FileSystem.exists(reference) || FileSystem.isDirectory(reference)) return null;
		try {
			return documents.open(reference);
		} catch (error:Dynamic) {
			return null;
		}
	}

	function nodeAtRoute(route:String):Null<testing.model.ModelLayoutNode> {
		if (route.length > 64) return null;
		var current = node;
		for (index in 0...route.length) {
			if (route.charAt(index) != "0" && route.charAt(index) != "1") return null;
			if (current.isLeaf()) return null;
			current = route.charAt(index) == "0" ? current.requireFirst() : current.requireSecond();
		}
		return current;
	}

	function routeFor(current:testing.model.ModelLayoutNode, target:testing.model.ModelLayoutNode, route:String):String {
		if (current == target) return route;
		if (current.isLeaf()) return "";
		var left = routeFor(current.requireFirst(), target, route + "0");
		if (left.length > 0 || current.requireFirst() == target) return left;
		return routeFor(current.requireSecond(), target, route + "1");
	}

	// -- core.WorkbenchHost --

	public function getTheme():Theme return theme;
	public function getProblems():ProblemRegistry return problems;
	public function getPluginDecorations():PluginDecorationRegistry return pluginDecorations;
	public function getPluginStatusItems():PluginStatusRegistry return pluginStatusItems;
	public function getPluginPanels():PluginPanelRegistry return pluginPanels;
	public function getNotifications():NotificationCenter return notifications;

	public function openCommandView(provider:CommandViewProvider):Void commandView.open(provider);
	public function closeCommandView():Void commandView.close();
	public function isCommandViewActive():Bool return commandView.active;
	public function commandViewKeyPressed(key:Int, modifiers:Int):Bool return commandView.keyPressed(key, modifiers);
	public function commandViewTextInput(text:String):Void commandView.textInput(text);

	public function focusedFilePath():Null<String> {
		if (searchVisible) return null;
		var node = sidebar.activeNode();
		return node == null ? null : node.path;
	}

	public function canCloseActivePane():Bool return activeLeaf != node;

	public function setWorkspaceSearchStatus(complete:Bool, capped:Bool, errorCount:Int):Void
		searchSidebar.setStatus(complete, capped, errorCount);

	public function setProblemActivationHandler(handler:Problem->Void):Void
		problemActivationHandler = handler;

	public function showProblems():Void {
		openAuxiliary(new ModelProblemsView(problems, metrics, theme, activeLeaf.width, activeLeaf.height, problemActivationHandler));
	}

	public function setBuildDiagnosticHandler(handler:BuildDiagnostic->Void):Void
		buildDiagnosticHandler = handler;

	public function showBuildOutput(title:String, output:BuildLog):Void {
		var view = new ModelBuildOutputView(output, metrics, theme, activeLeaf.width, activeLeaf.height, buildDiagnosticHandler);
		view.setTitle(title);
		openAuxiliary(view);
	}

	public function openLanguageInformation(area:TextInputArea, text:String):Void
		languagePopup.openInformation(area, text);

	public function openLanguageCompletion(area:TextInputArea, items:Array<CompletionItem>, accept:CompletionItem->Void, ?input:String->Void, ?key:(Int, Int)->Bool):Void
		languagePopup.openCompletion(area, items, accept, input, key);
	public function handleLanguagePopupText(text:String):Bool return languagePopup.textInput(text);

	public function openLanguageSignature(area:TextInputArea, help:SignatureHelp):Void
		languagePopup.openSignature(area, help);

	public function handleLanguagePopupKey(key:Int, modifiers:Int):Bool return languagePopup.keyPressed(key, modifiers);
	public function dismissLanguagePopup():Void languagePopup.close();
	public function isLanguagePopupVisible():Bool return languagePopup.visible;

	/** Applies the status bar, sidebar-width, and font portions of visual settings. Color/theme fields are applied by the caller via getTheme(). */
	public function applySettings(settings:Settings):Bool {
		status.applySettings(settings);
		setSidebarWidth(settings.sidebarWidth);
		return metrics.reloadFont(settings.fontPath, settings.fontSize, settings.fontFallbackPaths);
	}

	public function configureFileActions(actions:FileActions):Void {
		createFileRequest = actions.createFile;
		createFolderRequest = actions.createFolder;
		renameFileRequest = actions.renameFile;
		deleteFileRequest = actions.deleteFile;
		closeRequest = actions.closeTab;
	}

	public function configureWelcomeActions(actions:WelcomeActions):Void {
		welcome.recentProjects = actions.recentProjects;
		welcome.newFile = actions.newFile;
		welcome.openFile = actions.openFile;
		welcome.openProject = actions.openProject;
		welcome.findFile = actions.findFile;
		welcome.runCommand = actions.runCommand;
		welcome.openSettings = actions.openSettings;
		welcome.openPlugins = actions.openPlugins;
		welcome.openRecent = actions.openRecent;
	}
}
