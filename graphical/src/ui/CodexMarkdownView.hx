package ui;

import workspace.client.CodexMarkdown;
import haxeon.ui.CornerRadii;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle.LayoutWrapMode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.Insets;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.StyledText;
import haxeon.ui.TextStyle;
import haxeon.ui.TextStyle.FontStyle;
import haxeon.ui.TextStyle.FontWeight;
import haxeon.ui.core.BuildContext;
import haxeon.ui.style.StyleEnvironment.EnvironmentPointer;
import haxeon.ui.style.StyleType;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.View;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics.AccessibilityAction;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import syntax.SyntaxRegistry;

/** Read-only Markdown projection using the editor's syntax engine and palette. */
class CodexMarkdownView implements View {
  var value:String;
  // The last parse, reused while the text is unchanged; a streaming transcript rebuilds every frame.
  var parsedValue:Null<String> = null;
  var parsedBlocks:Array<CodexMarkdownBlock> = [];
  final diffs:Map<String, SessionDiffView> = [];
  final palette:style.Theme;
  final syntaxes:SyntaxRegistry;
  final openLink:String->Void;
  final resolveImage:Null<String->Null<String>>;
  final frame:Void->Void;
  final previewArtifact:Null<(String, String)->Void>;
  final loadImage:Null<(String, (Null<haxe.io.Bytes>, Null<String>)->Void)->Void>;
  final touch:Bool;
  final documentMode:Bool;

  public function new(value:String, palette:style.Theme, syntaxes:SyntaxRegistry, ?openLink:String->Void,
      ?resolveImage:String->Null<String>, ?frame:Void->Void, ?previewArtifact:(String, String)->Void,
      ?loadImage:(String, (Null<haxe.io.Bytes>, Null<String>)->Void)->Void, touch:Bool = false, documentMode:Bool = false) {
    this.value = value;
    this.palette = palette;
    this.syntaxes = syntaxes;
    this.resolveImage = resolveImage;
    this.frame = frame == null ? function() {} : frame;
    this.previewArtifact = previewArtifact;
    this.loadImage = loadImage;
    this.touch = touch;
    this.documentMode = documentMode;
    this.openLink = openLink == null ? function(destination) {
      if (workspace.client.SessionLinkTarget.external(destination) && NativeKit.nk_shell_open_url(destination) != Result.Ok)
        throw "Unable to open link: " + NativeKit.nk_last_error();
    } : openLink;
  }

  public function update(value:String):Void this.value = value;

  static function tableCells(line:String):Array<String> {
    var value = StringTools.trim(line);
    if (StringTools.startsWith(value, "|")) value = value.substr(1);
    if (StringTools.endsWith(value, "|")) value = value.substr(0, value.length - 1);
    return [for (cell in value.split("|")) StringTools.trim(cell)];
  }

  static function isTable(text:String):Bool {
    var lines = text.split("\n");
    if (lines.length < 2 || lines[0].indexOf("|") < 0 || text.indexOf("\\|") >= 0) return false;
    var heading = tableCells(lines[0]), divider = tableCells(lines[1]);
    if (heading.length < 2 || heading.length != divider.length) return false;
    for (cell in divider) if (!~/^:?-{3,}:?$/.match(cell)) return false;
    for (index in 2...lines.length) if (tableCells(lines[index]).length != heading.length) return false;
    return true;
  }

  public function build(context:BuildContext):ViewRoot
    return buildBody(context);

  function buildBody(context:BuildContext):ViewRoot {
    var isTouch = touch || context.environment.pointer == EnvironmentPointer.Coarse;
    var actionHeight = isTouch ? 44.0 : 30.0;
    var rows:Array<Keyed> = [];
    var index = 0;
    if (parsedValue != value) {
      parsedBlocks = CodexMarkdown.parse(value);
      parsedValue = value;
      var activeDiffKeys:Map<String, Bool> = [];
      for (i in 0...parsedBlocks.length) {
        var b = parsedBlocks[i];
        if (b.kind == "code" && (b.language == "diff" || b.language == "patch")) activeDiffKeys.set("block-" + i, true);
      }
      for (k in [for (key in diffs.keys()) key]) if (!activeDiffKeys.exists(k)) diffs.remove(k);
    }
    for (block in parsedBlocks) {
      var key = "block-" + index++;
      appendBlock(context, block, key, isTouch, actionHeight, rows);
    }
    var layout = new LayoutStyle(); layout.width = LayoutAxis.grow(); layout.childGap = 12;
    return new Column(rows, layout).build(context);
  }

  /** Renders a single parsed Markdown block for virtualized document previews. */
  public function buildSingleBlock(context:BuildContext, block:CodexMarkdownBlock, key:String):ViewRoot {
    var isTouch = touch || context.environment.pointer == EnvironmentPointer.Coarse;
    var actionHeight = isTouch ? 44.0 : 30.0;
    var rows:Array<Keyed> = [];
    appendBlock(context, block, key, isTouch, actionHeight, rows);
    if (rows.length == 1) return context.build(rows[0].view.view);
    var layout = new LayoutStyle(); layout.width = LayoutAxis.grow(); layout.childGap = 12;
    return new Column(rows, layout).build(context);
  }

  function appendBlock(context:BuildContext, block:CodexMarkdownBlock, key:String,
      isTouch:Bool, actionHeight:Float, rows:Array<Keyed>):Void {
      if (block.kind == "rule") {
        var ruleWrap = new LayoutStyle();
        ruleWrap.width = LayoutAxis.grow();
        ruleWrap.padding = new Insets(0, 6, 0, 6);
        var line = new LayoutStyle();
        line.width = LayoutAxis.grow();
        line.height = LayoutAxis.fixed(1.0);
        line.background = WorkbenchBoundary.color(context);
        rows.push(new Keyed(key, new Column([
          new Keyed("line", new Column([], line))
        ], ruleWrap)));
        return;
      }
      if (block.kind == "code" && (block.language == "diff" || block.language == "patch")) {
        var diff = diffs.get(key);
        if (diff == null) { diff = new SessionDiffView(block.text, openLink, null, block.source, isTouch); diffs.set(key, diff); }
        diff.update(block.text, null, block.source);
        rows.push(new Keyed(key, diff));
      } else if (block.kind == "image") {
        rows.push(new Keyed(key, new SessionImageView(key, block.text, block.language, resolveImage, openLink, frame, loadImage)));
      } else if (block.kind == "code") {
        var artifact = documentMode ? null : workspace.client.SessionArtifact.label(block.language, block.text, block.closed == true);
        var raw = block.source == null ? block.text : block.source;
        rows.push(new Keyed(key, new CodexCodeBlockView(block, artifact, raw, palette, syntaxes, previewArtifact, isTouch, actionHeight)));
        if (artifact != null && block.language == "svg") rows.push(new Keyed(key + "-svg", new SessionSvgView(key + "-svg", raw, frame)));
      } else if (isTable(block.text)) {
        var tableRows:Array<Keyed> = [];
        var lines = block.text.split("\n");
        for (rowIndex in 0...lines.length) {
          if (rowIndex == 1) continue;
          var cells:Array<Keyed> = [];
          var values = tableCells(lines[rowIndex]);
          for (cellIndex in 0...values.length) {
            var cellStyle = new LayoutStyle(); cellStyle.width = LayoutAxis.fixed(180);
            cellStyle.padding = new Insets(10, 7, 10, 7);
            cells.push(new Keyed("cell-" + cellIndex, new Text(values[cellIndex], cellStyle,
              rowIndex == 0 ? context.theme.tokens.textPrimary : context.theme.tokens.textSecondary)));
          }
          var rowStyle = new LayoutStyle(); rowStyle.width = LayoutAxis.fit();
          rowStyle.background = rowIndex == 0 ? context.theme.tokens.surfaceRaised : context.theme.tokens.surfaceSunken;
          tableRows.push(new Keyed("row-" + rowIndex, new Row(cells, rowStyle)));
        }
        var tableStyle = new LayoutStyle(); tableStyle.width = LayoutAxis.fit(); tableStyle.childGap = 1;
        var tableScroll = new LayoutStyle(); tableScroll.width = LayoutAxis.grow(); tableScroll.height = LayoutAxis.fit();
        rows.push(new Keyed(key, new ScrollView(new Column(tableRows, tableStyle), tableScroll, ScrollAxis.Horizontal)));
      } else {
        var text = block.text;
        var quote = ~/^\s*> ?/;
        var quoted = true;
        for (line in text.split("\n")) if (!quote.match(line)) quoted = false;
        if (quoted) text = ~/^\s*> ?/gm.replace(text, "");
        var heading = ~/^ {0,3}(#{1,6}) +/;
        var headingLevel = 0;
        var size = 16.0;
        if (heading.match(text)) {
          headingLevel = heading.matched(1).length;
          size = documentMode ? (switch headingLevel {
            case 1: 28.0;
            case 2: 23.0;
            case 3: 19.0;
            case 4: 17.0;
            case 5: 15.0;
            default: 14.0;
          }) : (24.0 - headingLevel);
          text = heading.replace(text, "");
        }
        var prose = new LayoutStyle(); prose.width = LayoutAxis.grow();
        if (quoted) {
          prose.padding = new Insets(14, 8, 14, 8);
          prose.background = context.theme.tokens.surfaceRaised;
          prose.radius = CornerRadii.all(6);
        }
        text = ~/^[-*+] \[ \] /gm.replace(text, "☐ ");
        text = ~/^[-*+] \[[xX]\] /gm.replace(text, "☑ ");
        text = ~/^[-*+] /gm.replace(text, "• ");
        var headingBold = documentMode && headingLevel > 0;
        var paragraphStyle = TextStyleOverride.text(Length.px(size), null, null, null,
          headingBold ? FontWeight.Bold : null);
        var blockView:View;
        if (text.indexOf("`") < 0 && text.indexOf("](") < 0 && text.indexOf("*") < 0 && text.indexOf("_") < 0) {
          blockView = new Text(text, prose, null, paragraphStyle);
        } else {
          var styled = StyledText.of();
          var textLines = text.split("\n");
          for (lineIndex in 0...textLines.length) {
            if (lineIndex > 0) styled = styled.plain("\n");
            for (span in CodexMarkdown.inlineSpans(textLines[lineIndex])) {
              var isBold = span.bold == true;
              var isItalic = span.italic == true;
              if (span.destination != null) {
                var destination:String = span.destination;
                var isCode = span.kind == "code";
                var linkStyle:Null<TextStyleOverride> = (isCode || isBold || isItalic)
                  ? TextStyleOverride.text(isCode ? Length.px(size - 1) : null, null, null,
                    isCode ? FontFamily.Monospace : null,
                    isBold ? FontWeight.Bold : null,
                    isItalic ? FontStyle.Italic : null)
                  : null;
                styled = styled.link(span.text, destination, linkStyle);
              } else if (span.kind == "code") {
                var codeStyle = TextStyleOverride.text(Length.px(size - 1), null, null, null,
                  isBold ? FontWeight.Bold : null, isItalic ? FontStyle.Italic : null);
                styled = styled.span(Text.CodeClass, span.text, codeStyle);
              } else if (isBold && isItalic) {
                styled = styled.spanOf([Text.StrongClass, Text.EmphasisClass], span.text);
              } else if (isBold) {
                styled = styled.span(Text.StrongClass, span.text);
              } else if (isItalic) {
                styled = styled.span(Text.EmphasisClass, span.text);
              } else {
                styled = styled.plain(span.text);
              }
            }
          }
          blockView = styled.hasLinks()
            ? new CodexMarkdownParagraph(styled, prose, paragraphStyle, openLink)
            : new Text(styled, prose, null, paragraphStyle);
        }
        if (documentMode && quoted) {
          var barStyle = new LayoutStyle();
          barStyle.width = LayoutAxis.fixed(3.0);
          barStyle.height = LayoutAxis.stretch();
          barStyle.background = context.theme.tokens.accent;
          barStyle.radius = CornerRadii.left(3.0);
          var quoteRow = new LayoutStyle();
          quoteRow.width = LayoutAxis.grow();
          quoteRow.childGap = 0;
          rows.push(new Keyed(key, new Row([
            new Keyed("bar", new Column([], barStyle)),
            new Keyed("body", blockView)
          ], quoteRow)));
        } else if (documentMode && (headingLevel == 1 || headingLevel == 2)) {
          var dividerStyle = new LayoutStyle();
          dividerStyle.width = LayoutAxis.grow();
          dividerStyle.height = LayoutAxis.fixed(1.0);
          dividerStyle.background = WorkbenchBoundary.color(context);
          var headWrap = new LayoutStyle();
          headWrap.width = LayoutAxis.grow();
          headWrap.childGap = 6.0;
          headWrap.padding = new Insets(0, headingLevel == 1 ? 4 : 8, 0, 2);
          rows.push(new Keyed(key, new Column([
            new Keyed("text", blockView),
            new Keyed("divider", new Column([], dividerStyle))
          ], headWrap)));
        } else {
          rows.push(new Keyed(key, blockView));
        }
      }
  }
}

/** Stateful code block: owns copy feedback, artifact toggle, and native grammar scanner. */
private class CodexCodeBlockView implements Stateful<CodexCodeBlockState> {
  static final Kind = StyleType("codex-code-block");
  final block:CodexMarkdownBlock;
  final artifact:Null<String>;
  final raw:String;
  final palette:style.Theme;
  final syntaxes:SyntaxRegistry;
  final previewArtifact:Null<(String, String)->Void>;
  final isTouch:Bool;
  final actionHeight:Float;

  public function new(block:CodexMarkdownBlock, artifact:Null<String>, raw:String, palette:style.Theme,
      syntaxes:SyntaxRegistry, previewArtifact:Null<(String, String)->Void>, isTouch:Bool, actionHeight:Float) {
    this.block = block;
    this.artifact = artifact;
    this.raw = raw;
    this.palette = palette;
    this.syntaxes = syntaxes;
    this.previewArtifact = previewArtifact;
    this.isTouch = isTouch;
    this.actionHeight = actionHeight;
  }

  public function kind():StyleType return Kind;
  public function createState(context:BuildContext):CodexCodeBlockState return new CodexCodeBlockState();

  public function body(context:BuildContext, state:CodexCodeBlockState):ViewRoot {
    if (artifact != null && !state.shown.value) {
      var bar = new LayoutStyle(); bar.width = LayoutAxis.grow(); bar.childGap = 8; bar.wrapMode = LayoutWrapMode.Wrap;
      bar.padding = new Insets(12, 8, 12, 8); bar.background = context.theme.tokens.surfaceSunken;
      bar.radius = CornerRadii.all(6);
      var title = new LayoutStyle(); title.width = LayoutAxis.grow();
      var actionStyle = new LayoutStyle(); actionStyle.height = LayoutAxis.fixed(actionHeight); actionStyle.padding = new Insets(isTouch ? 10 : 6, 4, isTouch ? 10 : 6, 4);
      var copyBtnStyle = new LayoutStyle(); copyBtnStyle.height = LayoutAxis.fixed(actionHeight);
      if (isTouch) copyBtnStyle.width = LayoutAxis.fixed(44.0);
      copyBtnStyle.padding = new Insets(isTouch ? 10 : 6, 4, isTouch ? 10 : 6, 4);
      var show = new Button("Show source", actionStyle, function() state.shown.value = true, variant: ButtonVariant.Navigation);
      var isCopied = state.copied.value;
      var copy = new Button("", copyBtnStyle, function() {
        context.clipboard.writeText(raw);
        state.copied.value = true;
        state.copyTimer.schedule(context.animations, 2.0, function() state.copied.value = false);
      }, variant: ButtonVariant.Navigation, leadingIcon: isCopied ? IconName.Check : IconName.Copy,
        iconSize: Length.px(16), accessibilityLabel: isCopied ? "Copied source" : "Copy source");
      var controls:Array<Keyed> = [new Keyed("title", new Text(artifact, title, context.theme.tokens.textSecondary))];
      if (previewArtifact != null && (block.language == "html" || block.language == "htm" || block.language == "svg")) {
        var preview:(String, String)->Void = cast previewArtifact;
        var language = block.language;
        var button = new Button(language == "svg" ? "Open static SVG" : "Preview HTML", actionStyle, function() preview(language, raw),
          variant: ButtonVariant.Navigation);
        controls.push(new Keyed("preview", button));
      }
      controls.push(new Keyed("show", show)); controls.push(new Keyed("copy", copy));
      return new Row(controls, bar).build(context);
    }
    var model = state.model;
    var definition = syntaxes.findFence(block.language);
    if (model == null || model.buffer.text != block.text || model.syntax != definition) {
      state.disposeModel();
      model = new WorkspaceFileTextModel("snippet", block.text, syntaxes, palette, definition);
      state.model = model;
    }
    model.updateTheme(palette);
    var lines = block.text.split("\n"), longest = 0;
    for (line in lines) if (line.length > longest) longest = line.length;
    var body = new LayoutStyle();
    body.width = LayoutAxis.fixed(Math.max(280, longest * 10 + 32));
    body.height = LayoutAxis.fit();
    body.padding = new Insets(0, 4, 0, 4);
    var field = new TextField("", null, body,
      "Code block: " + (block.language == "" ? "plain text" : block.language), new TextStyle(15, FontFamily.Monospace), context.theme.tokens.textPrimary,
      multiline:true, document:model.document(), readOnly:true, presentationRevision:model.presentationRevision,
      paintRunProvider:model.foregroundProvider);
    var code = raw;
    var copyStyle = new LayoutStyle(); copyStyle.height = LayoutAxis.fixed(actionHeight);
    if (isTouch) copyStyle.width = LayoutAxis.fixed(44.0);
    copyStyle.padding = new Insets(isTouch ? 12 : 8, 4, isTouch ? 12 : 8, 4);
    var isCopied = state.copied.value;
    var copy = new Button("", copyStyle, function() {
      context.clipboard.writeText(code);
      state.copied.value = true;
      state.copyTimer.schedule(context.animations, 2.0, function() state.copied.value = false);
    }, variant: ButtonVariant.Navigation, classes: [ExosuitPalette.ViewportToolClass],
      leadingIcon: isCopied ? IconName.Check : IconName.Copy, iconSize: Length.px(16),
      accessibilityLabel: isCopied ? "Copied code" : "Copy code");
    var header = new LayoutStyle(); header.width = LayoutAxis.grow(); header.childGap = 8;
    header.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
    var label = new LayoutStyle(); label.width = LayoutAxis.grow();
    var scroll = new LayoutStyle(); scroll.width = LayoutAxis.grow(); scroll.height = body.height;
    var card = new LayoutStyle(); card.width = LayoutAxis.grow(); card.childGap = 12;
    card.padding = new Insets(12, 10, 12, 10); card.background = context.theme.tokens.surfaceSunken;
    card.radius = CornerRadii.all(7);
    var cardFrame = new LayoutStyle(); cardFrame.width = LayoutAxis.grow();
    cardFrame.padding = new Insets(1, 1, 1, 1); cardFrame.background = WorkbenchBoundary.color(context);
    cardFrame.radius = CornerRadii.all(8);
    var heading:Array<Keyed> = [new Keyed("language", new Text(artifact == null ? (block.language == "" ? "Code" : block.language) : artifact, label, context.theme.tokens.textSecondary))];
    if (artifact != null) {
      var hideStyle:Null<LayoutStyle> = null;
      if (isTouch) {
        var hs = new LayoutStyle(); hs.height = LayoutAxis.fixed(44.0); hs.padding = new Insets(10, 4, 10, 4);
        hideStyle = hs;
      }
      heading.push(new Keyed("hide", new Button("Hide source", hideStyle, function() state.shown.value = false)));
    }
    heading.push(new Keyed("copy", copy));
    return new Column([new Keyed("card", new Column([
      new Keyed("header", new Row(heading, header)),
      new Keyed("code", new ScrollView(field, scroll, ScrollAxis.Horizontal))
    ], card))], cardFrame).build(context);
  }
}

/** Native grammar scanners follow the lifetime of the displayed code block. */
private class CodexCodeBlockState implements Disposable {
  public final shown = new std.reactive.Signal<Bool>(false);
  public final copied = new std.reactive.Signal<Bool>(false);
  public final copyTimer = new OneShotUiTimer();
  public var model:Null<WorkspaceFileTextModel> = null;
  public function new() {}
  public function disposeModel():Void { if (model != null) { model.dispose(); model = null; } }
  public function dispose():Void { copyTimer.cancel(); disposeModel(); }
}

/** Single-paragraph styled text view that preserves link destination in AccessibilityRole.Link semantics. */
private class CodexMarkdownParagraph implements View {
  final value:StyledText;
  final style:LayoutStyle;
  final textStyle:TextStyleOverride;
  final openLink:String->Void;

  public function new(value:StyledText, style:LayoutStyle, textStyle:TextStyleOverride, openLink:String->Void) {
    this.value = value;
    this.style = style;
    this.textStyle = textStyle;
    this.openLink = openLink;
  }

  public function build(context:BuildContext):ViewRoot {
    var node = new Text(value, style, null, textStyle).makeNode(context, openLink);
    var spans = value.spans;
    if (spans != null) {
      var linkNodes = [for (child in node.children)
        if (child.semantics != null && child.semantics.role == AccessibilityRole.Link) child];
      var linkIndex = 0;
      for (span in spans) {
        var destination = span.link;
        if (destination == null) continue;
        if (linkIndex < linkNodes.length) {
          linkNodes[linkIndex].semantics = new Semantics(AccessibilityRole.Link, value.spanText(span), destination,
            actions: AccessibilityAction.Activate);
        }
        linkIndex++;
      }
    }
    return node;
  }
}
