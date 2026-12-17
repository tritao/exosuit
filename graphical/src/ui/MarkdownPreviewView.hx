package ui;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.Rect;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.WidgetId;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;
import syntax.SyntaxRegistry;
import workspace.client.CodexMarkdown;

/** VS Code-style rendered Markdown preview tab with live buffer updates, block virtualization, and Open Source toggle. */
class MarkdownPreviewView implements Component {
	final tab:UiMarkdownPreviewTab;
	final paneId:String;
	final editorPalette:style.Theme;
	final syntaxes:SyntaxRegistry;
	final activate:Void->Void;
	final resolved:Null<(Rect, WidgetId)->Void>;
	final openSource:Void->Void;
	final openLink:Null<String->Void>;
	final resolveImage:Null<String->Null<String>>;
	final requestFrame:Void->Void;
	final paletteBg:Int;
	final paletteFg:Int;
	final paletteLightSyntax:Bool;
	final paletteStyleRevision:Int;
	final dirtySnapshot:Bool;
	final pathSnapshot:Null<String>;
	final titleSnapshot:String;

	public function new(tab:UiMarkdownPreviewTab, editorPalette:style.Theme, syntaxes:SyntaxRegistry,
			activate:Void->Void, ?resolved:(Rect, WidgetId)->Void, ?openSource:Void->Void,
			?openLink:String->Void, ?resolveImage:String->Null<String>, ?requestFrame:Void->Void, paneId:String = "") {
		this.tab = tab;
		this.paneId = paneId;
		this.editorPalette = editorPalette;
		this.syntaxes = syntaxes;
		this.activate = activate;
		this.resolved = resolved;
		this.openSource = openSource == null ? function() {} : openSource;
		this.openLink = openLink;
		this.resolveImage = resolveImage;
		this.requestFrame = requestFrame == null ? function() {} : requestFrame;
		this.paletteBg = editorPalette.editorBackground;
		this.paletteFg = editorPalette.editorForeground;
		this.paletteLightSyntax = editorPalette.lightSyntax;
		this.paletteStyleRevision = editorPalette.styleRevision;
		this.dirtySnapshot = tab.isDirty();
		this.pathSnapshot = tab.sourcePath();
		this.titleSnapshot = tab.displayTitle();
	}

	public function scopeKey():String
		return "markdown-preview:" + tab.id;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is MarkdownPreviewView)) return false;
		var other:MarkdownPreviewView = cast previous;
		return tab == other.tab
			&& paneId == other.paneId
			&& syntaxes == other.syntaxes
			&& paletteBg == other.paletteBg
			&& paletteFg == other.paletteFg
			&& paletteLightSyntax == other.paletteLightSyntax
			&& paletteStyleRevision == other.paletteStyleRevision
			&& dirtySnapshot == other.dirtySnapshot
			&& pathSnapshot == other.pathSnapshot
			&& titleSnapshot == other.titleSnapshot;
	}

	static function packedColor(value:Int):Color
		return Color.fromBytes((value >>> 24) & 255, (value >>> 16) & 255, (value >>> 8) & 255, value & 255);

	public function body(context:BuildContext):ViewRoot {
		var latest = context.latestOf(this);
		var scrollCtrl = context.resourceState(context.id("scroll"),
			function() return new ScrollController(), function(_) {}).value;
		var markdownView = context.resourceState(context.id("renderer"),
			function() return new CodexMarkdownView(tab.markdownText(), editorPalette, syntaxes,
				function(dest) { var fn = latest().openLink; if (fn != null) fn(dest); },
				function(target) { var fn = latest().resolveImage; return fn == null ? null : fn(target); },
				function() latest().requestFrame(), null, null, false, true),
			function(_) {}).value;
		var faces = context.resourceState(context.id("markdown-emphasis-faces"),
			MarkdownEmphasis.acquire, function(value) value.dispose()).value;
		var virtualState = context.resourceState(context.id("virtual-state"),
			function() return new MarkdownPreviewVirtualState(), function(_) {}).value;

		var tokens = context.theme.tokens;
		var bg = packedColor(editorPalette.editorBackground);
		var textPrimaryRgba = tokens.textPrimary.toRgbaInt();

		var headerStyle = new LayoutStyle();
		headerStyle.width = LayoutAxis.grow();
		headerStyle.height = LayoutAxis.fixed(34.0);
		headerStyle.direction = LayoutDirection.LeftToRight;
		headerStyle.childAlignY = LayoutAlignmentY.Center;
		headerStyle.childGap = 8.0;
		headerStyle.padding = new Insets(12.0, 4.0, 10.0, 4.0);
		headerStyle.background = tokens.surfaceRaised;

		var pathLabel = pathSnapshot != null ? pathSnapshot : titleSnapshot;
		var statusSuffix = dirtySnapshot ? "  ·  Markdown Preview (unsaved)" : "  ·  Markdown Preview";

		var btnStyle = new LayoutStyle();
		btnStyle.height = LayoutAxis.fixed(24.0);
		btnStyle.padding = new Insets(8.0, 0.0, 8.0, 0.0);
		var openSourceBtn = new Button("Open Source", btnStyle, function() latest().openSource(),
			"markdown-open-source:" + tab.id, true, ButtonVariant.Navigation, false, [ExosuitPalette.ViewportToolClass],
			IconName.NewFile, null, null, null, null, null, 14.0, "Open Markdown source editor");

		var headerRow = new Row("markdown-preview-header:" + tab.id, [
			new KeyedView("path", new MiddleEllipsisText("path-label", pathLabel + statusSuffix, false,
				new TextStyleOverride(null, 12.0, null, TextWrap.None, null, null, null, tokens.textSecondary))),
			new KeyedView("open-source", openSourceBtn)
		], headerStyle);

		var dividerStyle = new LayoutStyle();
		dividerStyle.width = LayoutAxis.grow();
		dividerStyle.height = LayoutAxis.fixed(1.0);
		dividerStyle.background = WorkbenchBoundary.color(context);

		var liveBody = new TrackedScope("markdown-preview-live:" + tab.id, function():View {
			tab.revision.value;
			if (tab.workspaceFile != null) tab.workspaceFile.textModel.presentation.value;
			scrollCtrl.follow();
			var text = tab.markdownText();
			var pageStyle = new LayoutStyle();
			pageStyle.width = LayoutAxis.grow();
			pageStyle.height = LayoutAxis.fit();
			pageStyle.padding = new Insets(32.0, 24.0, 32.0, 48.0);
			pageStyle.childGap = MarkdownPreviewVirtualState.BLOCK_GAP;
			if (StringTools.trim(text).length == 0) {
				virtualState.clear();
				return new Column("markdown-empty:" + tab.id, [
					new KeyedView("empty", new Text("Empty Markdown document", null, tokens.textSecondary))
				], pageStyle);
			}
			var contentWidth = Math.max(240.0,
				(scrollCtrl.viewportWidth > 0 ? scrollCtrl.viewportWidth : context.viewportWidth * 0.5) - 64.0);
			virtualState.sync(text, contentWidth);
			var vpHeight = scrollCtrl.viewportHeight > 0 ? scrollCtrl.viewportHeight : Math.max(600.0, context.viewportHeight);
			var range = virtualState.visibleRange(scrollCtrl.offsetY, vpHeight);
			var children:Array<KeyedView> = [];
			if (range.before > 0.0) {
				var topStyle = new LayoutStyle();
				topStyle.width = LayoutAxis.grow();
				topStyle.height = LayoutAxis.fixed(range.before);
				children.push(new KeyedView("v-before", new Column("markdown-v-before:" + tab.id, [], topStyle)));
			}
			for (idx in range.first...range.last) {
				var block = virtualState.blocks[idx];
				var blockKey = "block-" + idx;
				children.push(new KeyedView(blockKey,
					new MarkdownPreviewBlock(blockKey, idx, block, virtualState.blockSignatures[idx],
						paletteBg, paletteFg, paletteLightSyntax, paletteStyleRevision, textPrimaryRgba,
						markdownView, faces, virtualState)));
			}
			if (range.after > 0.0) {
				var botStyle = new LayoutStyle();
				botStyle.width = LayoutAxis.grow();
				botStyle.height = LayoutAxis.fixed(range.after);
				children.push(new KeyedView("v-after", new Column("markdown-v-after:" + tab.id, [], botStyle)));
			}
			return new Column("markdown-page:" + tab.id, children, pageStyle);
		});

		var scrollStyle = new LayoutStyle();
		scrollStyle.width = LayoutAxis.grow();
		scrollStyle.height = LayoutAxis.grow();
		scrollStyle.background = bg;
		var scrollView = new ScrollView("markdown-preview-scroll:" + tab.id, liveBody, scrollStyle,
			ScrollAxis.Vertical, scrollCtrl, fillViewport: true);

		var outer = new LayoutStyle();
		outer.width = LayoutAxis.stretch();
		outer.height = LayoutAxis.stretch();
		outer.direction = LayoutDirection.TopToBottom;
		outer.background = bg;

		var rootNode = context.createNode(context.rootId("markdown-preview-root"), LayoutVisualKind.Box, outer);
		rootNode.focusable = true;
		rootNode.on(UiEventKind.PointerDown, function(_) latest().activate());
		rootNode.add(new Column("markdown-preview-col:" + tab.id, [
			new KeyedView("header", headerRow),
			new KeyedView("divider", new Column("markdown-header-divider:" + tab.id, [], dividerStyle)),
			new KeyedView("scroll", scrollView)
		], outer).build(context));
		rootNode.onResolved(function(_) {
			var onResolved = latest().resolved;
			if (onResolved != null) onResolved(rootNode.globalBounds(), rootNode.id);
		});
		return rootNode;
	}
}

/** Retains a single rendered Markdown block while its content and theme stay unchanged. */
private class MarkdownPreviewBlock implements Component {
	final blockKey:String;
	final index:Int;
	final block:CodexMarkdownBlock;
	final signature:String;
	final paletteBg:Int;
	final paletteFg:Int;
	final paletteLightSyntax:Bool;
	final paletteStyleRevision:Int;
	final textPrimaryRgba:Int;
	final renderer:CodexMarkdownView;
	final faces:MarkdownEmphasis;
	final virtualState:MarkdownPreviewVirtualState;

	public function new(blockKey:String, index:Int, block:CodexMarkdownBlock, signature:String,
			paletteBg:Int, paletteFg:Int, paletteLightSyntax:Bool, paletteStyleRevision:Int, textPrimaryRgba:Int,
			renderer:CodexMarkdownView, faces:MarkdownEmphasis, virtualState:MarkdownPreviewVirtualState) {
		this.blockKey = blockKey;
		this.index = index;
		this.block = block;
		this.signature = signature;
		this.paletteBg = paletteBg;
		this.paletteFg = paletteFg;
		this.paletteLightSyntax = paletteLightSyntax;
		this.paletteStyleRevision = paletteStyleRevision;
		this.textPrimaryRgba = textPrimaryRgba;
		this.renderer = renderer;
		this.faces = faces;
		this.virtualState = virtualState;
	}

	public function scopeKey():String
		return "md-block:" + blockKey;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is MarkdownPreviewBlock)) return false;
		var other:MarkdownPreviewBlock = cast previous;
		return blockKey == other.blockKey
			&& signature == other.signature
			&& paletteBg == other.paletteBg
			&& paletteFg == other.paletteFg
			&& paletteLightSyntax == other.paletteLightSyntax
			&& paletteStyleRevision == other.paletteStyleRevision
			&& textPrimaryRgba == other.textPrimaryRgba
			&& renderer == other.renderer;
	}

	public function body(context:BuildContext):ViewRoot {
		var idx = index;
		var sig = signature;
		var mod = new RootModifier();
		mod.onResolved(function(geometry) {
			var h = geometry.height;
			if (h > 0.0) virtualState.recordMeasuredHeight(idx, sig, h);
		});
		return context.build(new MarkdownSingleBlockView(blockKey, block, renderer, faces), mod);
	}
}

private class MarkdownSingleBlockView implements View {
	final blockKey:String;
	final block:CodexMarkdownBlock;
	final renderer:CodexMarkdownView;
	final faces:MarkdownEmphasis;

	public function new(blockKey:String, block:CodexMarkdownBlock, renderer:CodexMarkdownView, faces:MarkdownEmphasis) {
		this.blockKey = blockKey;
		this.block = block;
		this.renderer = renderer;
		this.faces = faces;
	}

	public function build(context:BuildContext):ViewRoot
		return renderer.buildSingleBlock(context, block, blockKey, faces);
}

/** Persistent parsed-block and height-estimate cache for virtualized Markdown previews. */
private class MarkdownPreviewVirtualState {
	public static inline final BLOCK_GAP:Float = 12.0;
	static inline final VIRTUALIZE_THRESHOLD:Int = 24;
	static inline final OVERSCAN_PX:Float = 450.0;

	public var blocks:Array<CodexMarkdownBlock> = [];
	public var blockSignatures:Array<String> = [];
	public var heights:Array<Float> = [];
	var measured:Array<Bool> = [];
	var parsedText:Null<String> = null;
	var lastContentWidth:Float = 600.0;

	public function new() {}

	public function clear():Void {
		if (parsedText == null && blocks.length == 0) return;
		parsedText = null;
		blocks = [];
		blockSignatures = [];
		heights = [];
		measured = [];
	}

	static function signatureFor(block:CodexMarkdownBlock):String
		return block.kind + "\x01" + (block.language == null ? "" : block.language) + "\x01"
			+ block.text + "\x01" + (block.source == null ? "" : block.source);

	static function estimateHeight(block:CodexMarkdownBlock, contentWidth:Float):Float {
		if (block.kind == "rule") return 13.0;
		if (block.kind == "image") return 240.0;
		var lines = block.text.split("\n");
		if (block.kind == "code") {
			return Math.max(82.0, lines.length * 21.0 + 62.0);
		}
		var firstLine = lines.length > 0 ? lines[0] : "";
		if (lines.length >= 2 && firstLine.indexOf("|") >= 0 && lines[1].indexOf("---") >= 0) {
			return Math.max(48.0, (lines.length - 1) * 34.0 + 8.0);
		}
		if (~/^ {0,3}#{1,6} +/.match(block.text)) {
			return StringTools.startsWith(StringTools.ltrim(block.text), "###") ? 36.0 : 48.0;
		}
		var charsPerLine = Math.max(24.0, contentWidth / 8.5);
		var wrappedLines = 0.0;
		for (line in lines) {
			wrappedLines += Math.max(1.0, Math.ceil(Math.max(1, line.length) / charsPerLine));
		}
		var h = wrappedLines * 22.0 + Math.max(0, lines.length - 1) * 3.0;
		if (StringTools.startsWith(StringTools.ltrim(firstLine), ">")) h += 16.0;
		return Math.max(22.0, h);
	}

	public function sync(text:String, contentWidth:Float):Void {
		var widthChanged = Math.abs(contentWidth - lastContentWidth) > 16.0;
		if (widthChanged) lastContentWidth = contentWidth;
		if (parsedText == text) {
			if (widthChanged) {
				for (i in 0...blocks.length) {
					heights[i] = estimateHeight(blocks[i], contentWidth);
					measured[i] = false;
				}
			}
			return;
		}
		parsedText = text;
		var prevSigs = blockSignatures;
		var prevHeights = heights;
		var prevMeasured = measured;
		blocks = CodexMarkdown.parse(text);
		blockSignatures = [];
		heights = [];
		measured = [];
		for (i in 0...blocks.length) {
			var sig = signatureFor(blocks[i]);
			blockSignatures.push(sig);
			if (!widthChanged && i < prevSigs.length && prevSigs[i] == sig && prevMeasured[i]) {
				heights.push(prevHeights[i]);
				measured.push(true);
			} else {
				heights.push(estimateHeight(blocks[i], contentWidth));
				measured.push(false);
			}
		}
	}

	public function recordMeasuredHeight(index:Int, signature:String, height:Float):Void {
		if (index < 0 || index >= blocks.length) return;
		if (blockSignatures[index] != signature) return;
		heights[index] = height;
		measured[index] = true;
	}

	public function visibleRange(offsetY:Float, viewportHeight:Float):{first:Int, last:Int, before:Float, after:Float} {
		var count = blocks.length;
		if (count <= VIRTUALIZE_THRESHOLD) {
			return { first: 0, last: count, before: 0.0, after: 0.0 };
		}
		var topTarget = Math.max(0.0, offsetY - OVERSCAN_PX);
		var bottomTarget = offsetY + Math.max(200.0, viewportHeight) + OVERSCAN_PX;
		var y = 0.0;
		var first = count;
		var last = count;
		var before = 0.0;
		var after = 0.0;
		for (i in 0...count) {
			var h = heights[i];
			var nextY = y + h + (i + 1 < count ? BLOCK_GAP : 0.0);
			if (first == count) {
				if (nextY >= topTarget) {
					first = i;
					before = y;
				}
			}
			if (first != count && last == count && y > bottomTarget) {
				last = i;
			}
			y = nextY;
		}
		if (first == count) {
			first = count > 0 ? count - 1 : 0;
			last = count;
			before = Math.max(0.0, y - heights[count - 1]);
			after = 0.0;
		} else {
			if (last <= first) last = Std.int(Math.min(count, first + 1));
			if (last < count) {
				var rem = 0.0;
				for (i in last...count) rem += heights[i] + (i + 1 < count ? BLOCK_GAP : 0.0);
				after = rem;
			}
		}
		// `before` includes the trailing gap before `block[first]`, which Column adds via childGap.
		// `after` already excludes the gap between `block[last - 1]` and `block[last]`.
		if (before > BLOCK_GAP) before -= BLOCK_GAP; else before = 0.0;
		return { first: first, last: last, before: before, after: after };
	}
}
