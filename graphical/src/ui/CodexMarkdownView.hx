package ui;

import workspace.client.CodexMarkdown;
import haxeon.ui.CornerRadii;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle.LayoutWrapMode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.Insets;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.TextStyle;
import haxeon.ui.TextLayout;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.theme.TextRole;
import haxeon.ui.core.BuildContext;
import haxeon.ui.style.StyleEnvironment.EnvironmentPointer;
import haxeon.ui.style.StyleType;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.View;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.RenderNode.CursorShape;
import haxeon.ui.core.UiEvent.UiEventKind;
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
  final spaceWidths:Map<String, Float> = [];
  var spaceWidthsFonts:Null<haxeon.ui.FontCollection> = null;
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
    return context.build(new CodexMarkdownHost(this, value));

  @:allow(ui._CodexMarkdownView.CodexMarkdownHost)
  function buildBody(context:BuildContext, state:CodexMarkdownState):ViewRoot {
    var faces = state.faces;
    var emphasisRuns = { value: 0 };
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
      appendBlock(context, block, key, faces, isTouch, actionHeight, emphasisRuns, rows);
    }
    var layout = new LayoutStyle(); layout.width = LayoutAxis.grow(); layout.childGap = 12;
    return new Column(rows, layout).build(context);
  }

  /** Renders a single parsed Markdown block for virtualized document previews. */
  public function buildSingleBlock(context:BuildContext, block:CodexMarkdownBlock, key:String, faces:MarkdownEmphasis):ViewRoot {
    var isTouch = touch || context.environment.pointer == EnvironmentPointer.Coarse;
    var actionHeight = isTouch ? 44.0 : 30.0;
    var rows:Array<Keyed> = [];
    appendBlock(context, block, key, faces, isTouch, actionHeight, { value: 0 }, rows);
    if (rows.length == 1) return context.build(rows[0].view.view);
    var layout = new LayoutStyle(); layout.width = LayoutAxis.grow(); layout.childGap = 12;
    return new Column(rows, layout).build(context);
  }

  function appendBlock(context:BuildContext, block:CodexMarkdownBlock, key:String, faces:MarkdownEmphasis,
      isTouch:Bool, actionHeight:Float, emphasisRuns:{value:Int}, rows:Array<Keyed>):Void {
    function emphasisFace(value:String, bold:Bool, italic:Bool):Null<haxeon.ui.FontCollection> {
      if ((!bold && !italic) || emphasisRuns.value >= 256 || haxe.io.Bytes.ofString(value).length > 512) return null;
      var face = faces.face(bold, italic);
      if (face != null) emphasisRuns.value++;
      return face;
    }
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
        var blockView:View;
        if (!headingBold && text.indexOf("`") < 0 && text.indexOf("](") < 0 && text.indexOf("*") < 0 && text.indexOf("_") < 0) {
          blockView = new Text(text, prose, null, TextStyleOverride.text(Length.px(size)));
        } else {
          var lines:Array<Keyed> = [], lineIndex = 0;
          for (line in text.split("\n")) {
            var lineKey = key + "-line-" + lineIndex++;
            var pieces:Array<Keyed> = [], word:Array<Keyed> = [], part = 0;
            // Whitespace separates layout groups; adjacent punctuation and code
            // stay together. Trailing spaces on Text widgets are not measurable.
            function flushWord():Void {
              if (word.length == 0) return;
              if (word.length == 1) {
                pieces.push(word[0]);
              } else {
                var wordStyle = new LayoutStyle(); wordStyle.width = LayoutAxis.fit();
                pieces.push(new Keyed("word-" + part++, new Row(word, wordStyle)));
              }
              word = [];
            }
            function appendText(value:String, bold:Bool, italic:Bool):Void {
              var tokens = ~/\s+|\S+/g, offset = 0;
              while (tokens.matchSub(value, offset)) {
                var token = tokens.matched(0), position = tokens.matchedPos();
                offset = position.pos + position.len;
                if (~/^\s/.match(token)) flushWord();
                else {
                  var face = emphasisFace(token, bold || headingBold, italic);
                  var run:View = face == null ? new Text(token, null, null, TextStyleOverride.text(Length.px(size))) :
                    new ui.MarkdownEmphasis.MarkdownEmphasisText(token, size, context.theme.tokens.textPrimary, face, ((bold || headingBold) ? "b" : "") + (italic ? "i" : ""));
                  word.push(new Keyed("text-" + part++, run));
                }
              }
            }
            for (span in CodexMarkdown.inlineSpans(line)) {
              if (span.kind == "text") appendText(span.text, span.bold == true, span.italic == true);
              else if (span.destination != null) word.push(new Keyed("link-" + part++,
                new CodexMarkdownLink(span.text, span.destination, size, openLink,
                  span.kind == "code" ? null : emphasisFace(span.text, span.bold == true || headingBold, span.italic == true), span.kind == "code",
                  ((span.bold == true || headingBold) ? "b" : "") + (span.italic == true ? "i" : ""))));
              else {
                var chip = new LayoutStyle(); chip.padding = new Insets(4, 1, 4, 1); chip.background = context.theme.tokens.surfaceSunken;
                word.push(new Keyed("inline-" + part++, new Text(span.text, chip, null,
                  TextStyleOverride.text(Length.px(size - 1), null, null, FontFamily.Monospace))));
              }
            }
            flushWord();
            if (spaceWidthsFonts != context.fonts) {
              spaceWidths.clear();
              spaceWidthsFonts = context.fonts;
            }
            var spaceKey = Std.string(size) + (context.fonts != null ? ":f" : ":n");
            var spaceWidth = spaceWidths.get(spaceKey);
            if (spaceWidth == null) {
              spaceWidth = size / 3;
              if (context.fonts != null) {
                var computed = context.resolveStyle(Text.roleTarget(TextRole.Body), null);
                var overrideStyle = TextStyleOverride.text(Length.px(size));
                var resolvedText = overrideStyle.applyText(computed.textStyle(), context.rootSize());
                var probe = TextLayout.create(context.fonts, "x x", 1000,
                  resolvedText, overrideStyle.applyParagraph(computed.paragraphStyle(), resolvedText.fontSize, context.rootSize()));
                spaceWidth = probe.caret(new TextPosition(2, 0)).x - probe.caret(new TextPosition(1, 0)).x;
                probe.dispose();
              }
              spaceWidths.set(spaceKey, spaceWidth);
            }
            var lineStyle = new LayoutStyle(); lineStyle.width = LayoutAxis.grow();
            lineStyle.childGap = spaceWidth;
            lineStyle.wrapMode = LayoutWrapMode.Wrap;
            lineStyle.rowGap = 3;
            lines.push(new Keyed(lineKey, new Row(pieces, lineStyle)));
          }
          prose.childGap = 3;
          blockView = new Column(lines, prose);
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

private class CodexMarkdownState implements Disposable {
  public final faces:MarkdownEmphasis;
  public function new(faces:MarkdownEmphasis) this.faces = faces;
  public function dispose():Void faces.dispose();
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

private class CodexMarkdownLink implements View {
  final label:String;
  final destination:String;
  final size:Float;
  final openLink:String->Void;
  final face:Null<haxeon.ui.FontCollection>;
  final code:Bool;
  final variant:String;

  public function new(label:String, destination:String, size:Float, openLink:String->Void, ?face:haxeon.ui.FontCollection, code:Bool = false, variant:String = "") {
    this.label = label; this.destination = destination; this.size = size; this.openLink = openLink; this.face = face; this.code = code; this.variant = variant;
  }

  public function build(context:BuildContext):ViewRoot {
    var layout = new LayoutStyle(); layout.width = LayoutAxis.fit();
    var view:View = face == null || code ? new Text(label, layout, context.theme.tokens.accent,
      TextStyleOverride.text(Length.px(size), null, null, code ? FontFamily.Monospace : FontFamily.Default)) :
      new ui.MarkdownEmphasis.MarkdownEmphasisText(label, size, context.theme.tokens.accent, face, variant);
    var link = new RootModifier();
    link.focusable = true;
    link.cursor = CursorShape.Hand;
    var semantics = new Semantics(AccessibilityRole.Link, label, destination, actions: AccessibilityAction.Activate);
    link.semantics = semantics;
    link.on(UiEventKind.Click, function(_) openLink(destination));
    link.on(UiEventKind.Activate, function(_) openLink(destination));
    return context.build(view, link);
  }
}

@:access(ui.CodexMarkdownView)
private struct CodexMarkdownHost implements Stateful<CodexMarkdownState> implements Equatable {
  static final Kind = StyleType("codex-markdown-view");
  final owner:haxeon.ui.core.Shared<CodexMarkdownView>;
  final text:String;
  public function new(owner:CodexMarkdownView, text:String) {
    this.owner = new haxeon.ui.core.Shared(owner);
    this.text = text;
  }
  public function kind():StyleType return Kind;
  public function createState(context:BuildContext):CodexMarkdownState
    return new CodexMarkdownState(MarkdownEmphasis.acquire());
  public function body(context:BuildContext, state:CodexMarkdownState):ViewRoot
    return owner.value.buildBody(context, state);
}
