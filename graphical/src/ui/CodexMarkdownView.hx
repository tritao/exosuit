package ui;

import workspace.client.CodexMarkdown;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle.LayoutWrapMode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Insets;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.TextStyle;
import haxeon.ui.TextLayout;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.theme.TextRole;
import haxeon.ui.core.BuildContext;
import haxeon.ui.style.StyleEnvironment.EnvironmentPointer;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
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
import haxeon.ui.widgets.KeyedView;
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

  public function build(context:BuildContext):ViewRoot {
    var faces = context.resourceState(context.id("markdown-emphasis-faces"), MarkdownEmphasis.acquire, function(value) value.dispose()).value;
    var emphasisRuns = { value: 0 };
    var isTouch = touch || context.environment.pointer == EnvironmentPointer.Coarse;
    var actionHeight = isTouch ? 44.0 : 30.0;
    var rows:Array<KeyedView> = [];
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
    return new Column("codex-markdown", rows, layout).build(context);
  }

  /** Renders a single parsed Markdown block for virtualized document previews. */
  public function buildSingleBlock(context:BuildContext, block:CodexMarkdownBlock, key:String, faces:MarkdownEmphasis):ViewRoot {
    var isTouch = touch || context.environment.pointer == EnvironmentPointer.Coarse;
    var actionHeight = isTouch ? 44.0 : 30.0;
    var rows:Array<KeyedView> = [];
    appendBlock(context, block, key, faces, isTouch, actionHeight, { value: 0 }, rows);
    if (rows.length == 1) return rows[0].view.build(context);
    var layout = new LayoutStyle(); layout.width = LayoutAxis.grow(); layout.childGap = 12;
    return new Column(key + "-wrap", rows, layout).build(context);
  }

  function appendBlock(context:BuildContext, block:CodexMarkdownBlock, key:String, faces:MarkdownEmphasis,
      isTouch:Bool, actionHeight:Float, emphasisRuns:{value:Int}, rows:Array<KeyedView>):Void {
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
        rows.push(new KeyedView(key, new Column(key + "-rule-wrap", [
          new KeyedView("line", new Column(key + "-rule", [], line))
        ], ruleWrap)));
        return;
      }
      if (block.kind == "code" && (block.language == "diff" || block.language == "patch")) {
        var diff = diffs.get(key);
        if (diff == null) { diff = new SessionDiffView(block.text, openLink, null, block.source, isTouch); diffs.set(key, diff); }
        diff.update(block.text, null, block.source);
        rows.push(new KeyedView(key, diff));
      } else if (block.kind == "image") {
        rows.push(new KeyedView(key, new SessionImageView(key, block.text, block.language, resolveImage, openLink, frame, loadImage)));
      } else if (block.kind == "code") {
        var artifact = documentMode ? null : workspace.client.SessionArtifact.label(block.language, block.text, block.closed == true);
        var shown = context.state(context.id(key + "-artifact-open"), false);
        var copiedState = context.state(context.id(key + "-copied"), false);
        var copyTimer = context.resourceState(context.id(key + "-copy-timer"), function() return new OneShotUiTimer(), function(t) t.cancel()).value;
        var raw = block.source == null ? block.text : block.source;
        if (artifact != null && shown.value != true) {
          var bar = new LayoutStyle(); bar.width = LayoutAxis.grow(); bar.childGap = 8; bar.wrapMode = LayoutWrapMode.Wrap;
          bar.padding = new Insets(12, 8, 12, 8); bar.background = context.theme.tokens.surfaceSunken;
          bar.radiusTopLeft = bar.radiusTopRight = bar.radiusBottomLeft = bar.radiusBottomRight = 6;
          var title = new LayoutStyle(); title.width = LayoutAxis.grow();
          var actionStyle = new LayoutStyle(); actionStyle.height = LayoutAxis.fixed(actionHeight); actionStyle.padding = new Insets(isTouch ? 10 : 6, 4, isTouch ? 10 : 6, 4);
          var copyBtnStyle = new LayoutStyle(); copyBtnStyle.height = LayoutAxis.fixed(actionHeight);
          if (isTouch) copyBtnStyle.width = LayoutAxis.fixed(44.0);
          copyBtnStyle.padding = new Insets(isTouch ? 10 : 6, 4, isTouch ? 10 : 6, 4);
          var show = new Button("Show source", actionStyle, function() shown.update(true), key + "-show-source", null, ButtonVariant.Navigation);
          var isCopied = copiedState.value == true;
          var copy = new Button("", copyBtnStyle, function() {
            context.clipboard.writeText(raw);
            copiedState.update(true);
            copyTimer.schedule(context.animations, 2.0, function() copiedState.update(false));
          }, key + "-copy-source", null, ButtonVariant.Navigation,
            null, null, isCopied ? IconName.Check : IconName.Copy, null, null, null, null, null, 16, isCopied ? "Copied source" : "Copy source");
          var controls:Array<KeyedView> = [new KeyedView("title", new Text(artifact, title, context.theme.tokens.textSecondary))];
          if (previewArtifact != null && (block.language == "html" || block.language == "htm" || block.language == "svg")) {
            var preview:(String, String)->Void = cast previewArtifact;
            var language = block.language;
            var button = new Button(language == "svg" ? "Open static SVG" : "Preview HTML", actionStyle, function() preview(language, raw), key + "-render",
              null, ButtonVariant.Navigation);
            controls.push(new KeyedView("preview", button));
          }
          controls.push(new KeyedView("show", show)); controls.push(new KeyedView("copy", copy));
          rows.push(new KeyedView(key, new Row(key + "-artifact", controls, bar)));
          if (block.language == "svg") rows.push(new KeyedView(key + "-svg", new SessionSvgView(key + "-svg", raw, frame)));
          return;
        }
        var state = context.resourceState(context.id(key + "-code-model"), function() return new SessionCodeModelState(), function(value) value.dispose()).value;
        var model = state.model;
        var definition=syntaxes.findFence(block.language);
        if (model == null || model.buffer.text != block.text || model.syntax != definition) {
          state.dispose();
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
        var field = new TextField(key + "-code", "", null, body,
          "Code block: " + (block.language == "" ? "plain text" : block.language), new TextStyle(15, FontFamily.Monospace), context.theme.tokens.textPrimary,
          multiline:true, document:model.document(), readOnly:true, presentationRevision:model.presentationRevision,
          colorRangeProvider:model.foregroundProvider);
        var code = raw;
        var copyStyle = new LayoutStyle(); copyStyle.height = LayoutAxis.fixed(actionHeight);
        if (isTouch) copyStyle.width = LayoutAxis.fixed(44.0);
        copyStyle.padding = new Insets(isTouch ? 12 : 8, 4, isTouch ? 12 : 8, 4);
        var isCopied = copiedState.value == true;
        var copy = new Button("", copyStyle, function() {
          context.clipboard.writeText(code);
          copiedState.update(true);
          copyTimer.schedule(context.animations, 2.0, function() copiedState.update(false));
        }, key + "-copy", null, ButtonVariant.Navigation,
          null, [ExosuitPalette.ViewportToolClass], isCopied ? IconName.Check : IconName.Copy, null, null, null, null, null, 16, isCopied ? "Copied code" : "Copy code");
        var header = new LayoutStyle(); header.width = LayoutAxis.fit(); header.childGap = 8;
        header.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
        var label = new LayoutStyle(); label.width = LayoutAxis.fit();
        var scroll = new LayoutStyle(); scroll.width = LayoutAxis.grow(); scroll.height = body.height;
        var card = new LayoutStyle(); card.width = LayoutAxis.grow(); card.childGap = 12;
        card.padding = new Insets(12, 10, 12, 10); card.background = context.theme.tokens.surfaceSunken;
        card.radiusTopLeft = card.radiusTopRight = card.radiusBottomLeft = card.radiusBottomRight = 7;
        var cardFrame = new LayoutStyle(); cardFrame.width = LayoutAxis.grow();
        cardFrame.padding = new Insets(1, 1, 1, 1); cardFrame.background = WorkbenchBoundary.color(context);
        cardFrame.radiusTopLeft = cardFrame.radiusTopRight = cardFrame.radiusBottomLeft = cardFrame.radiusBottomRight = 8;
        header.width = LayoutAxis.grow();
        label.width = LayoutAxis.grow();
        var heading:Array<KeyedView> = [new KeyedView("language", new Text(artifact == null ? (block.language == "" ? "Code" : block.language) : artifact, label, context.theme.tokens.textSecondary))];
        if (artifact != null) {
          var hideStyle:Null<LayoutStyle> = null;
          if (isTouch) {
            var hs = new LayoutStyle(); hs.height = LayoutAxis.fixed(44.0); hs.padding = new Insets(10, 4, 10, 4);
            hideStyle = hs;
          }
          heading.push(new KeyedView("hide", new Button("Hide source", hideStyle, function() shown.update(false), key + "-hide-source")));
        }
        heading.push(new KeyedView("copy", copy));
        rows.push(new KeyedView(key, new Column(key + "-frame", [new KeyedView("card", new Column(key, [
          new KeyedView("header", new Row(key + "-header", heading, header)),
          new KeyedView("code", new ScrollView(key + "-scroll", field, scroll, ScrollAxis.Horizontal))
        ], card))], cardFrame)));
        if (artifact != null && block.language == "svg") rows.push(new KeyedView(key + "-svg", new SessionSvgView(key + "-svg", raw, frame)));
      } else if (isTable(block.text)) {
        var tableRows:Array<KeyedView> = [];
        var lines = block.text.split("\n");
        for (rowIndex in 0...lines.length) {
          if (rowIndex == 1) continue;
          var cells:Array<KeyedView> = [];
          var values = tableCells(lines[rowIndex]);
          for (cellIndex in 0...values.length) {
            var cellStyle = new LayoutStyle(); cellStyle.width = LayoutAxis.fixed(180);
            cellStyle.padding = new Insets(10, 7, 10, 7);
            cells.push(new KeyedView("cell-" + cellIndex, new Text(values[cellIndex], cellStyle,
              rowIndex == 0 ? context.theme.tokens.textPrimary : context.theme.tokens.textSecondary)));
          }
          var rowStyle = new LayoutStyle(); rowStyle.width = LayoutAxis.fit();
          rowStyle.background = rowIndex == 0 ? context.theme.tokens.surfaceRaised : context.theme.tokens.surfaceSunken;
          tableRows.push(new KeyedView("row-" + rowIndex, new Row(key + "-row-" + rowIndex, cells, rowStyle)));
        }
        var tableStyle = new LayoutStyle(); tableStyle.width = LayoutAxis.fit(); tableStyle.childGap = 1;
        var tableScroll = new LayoutStyle(); tableScroll.width = LayoutAxis.grow(); tableScroll.height = LayoutAxis.fit();
        rows.push(new KeyedView(key, new ScrollView(key + "-table-scroll", new Column(key + "-table", tableRows, tableStyle), tableScroll, ScrollAxis.Horizontal)));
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
          prose.radiusTopLeft = prose.radiusTopRight = prose.radiusBottomLeft = prose.radiusBottomRight = 6;
        }
        text = ~/^[-*+] \[ \] /gm.replace(text, "☐ ");
        text = ~/^[-*+] \[[xX]\] /gm.replace(text, "☑ ");
        text = ~/^[-*+] /gm.replace(text, "• ");
        var headingBold = documentMode && headingLevel > 0;
        var blockView:View;
        if (!headingBold && text.indexOf("`") < 0 && text.indexOf("](") < 0 && text.indexOf("*") < 0 && text.indexOf("_") < 0) {
          blockView = new Text(text, prose, null, TextStyleOverride.text(size));
        } else {
          var lines:Array<KeyedView> = [], lineIndex = 0;
          for (line in text.split("\n")) {
            var lineKey = key + "-line-" + lineIndex++;
            var pieces:Array<KeyedView> = [], word:Array<KeyedView> = [], part = 0;
            // Whitespace separates layout groups; adjacent punctuation and code
            // stay together. Trailing spaces on Text widgets are not measurable.
            function flushWord():Void {
              if (word.length == 0) return;
              if (word.length == 1) {
                pieces.push(word[0]);
              } else {
                var wordStyle = new LayoutStyle(); wordStyle.width = LayoutAxis.fit();
                pieces.push(new KeyedView("word-" + part++, new Row(lineKey + "-word-" + part, word, wordStyle)));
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
                  var run:View = face == null ? new Text(token, null, null, TextStyleOverride.text(size)) :
                    new ui.MarkdownEmphasis.MarkdownEmphasisText(token, size, context.theme.tokens.textPrimary, face, ((bold || headingBold) ? "b" : "") + (italic ? "i" : ""));
                  word.push(new KeyedView("text-" + part++, run));
                }
              }
            }
            for (span in CodexMarkdown.inlineSpans(line)) {
              if (span.kind == "text") appendText(span.text, span.bold == true, span.italic == true);
              else if (span.destination != null) word.push(new KeyedView("link-" + part++,
                new CodexMarkdownLink(span.text, span.destination, size, openLink,
                  span.kind == "code" ? null : emphasisFace(span.text, span.bold == true || headingBold, span.italic == true), span.kind == "code",
                  ((span.bold == true || headingBold) ? "b" : "") + (span.italic == true ? "i" : ""))));
              else {
                var chip = new LayoutStyle(); chip.padding = new Insets(4, 1, 4, 1); chip.background = context.theme.tokens.surfaceSunken;
                word.push(new KeyedView("inline-" + part++, new Text(span.text, chip, null,
                  TextStyleOverride.text(size - 1, null, null, FontFamily.Monospace))));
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
                var overrideStyle = TextStyleOverride.text(size);
                var probe = TextLayout.create(context.fonts, "x x", 1000,
                  overrideStyle.applyText(computed.textStyle()), overrideStyle.applyParagraph(computed.paragraphStyle()));
                spaceWidth = probe.caret(new TextPosition(2, 0)).x - probe.caret(new TextPosition(1, 0)).x;
                probe.dispose();
              }
              spaceWidths.set(spaceKey, spaceWidth);
            }
            var lineStyle = new LayoutStyle(); lineStyle.width = LayoutAxis.grow();
            lineStyle.childGap = spaceWidth;
            lineStyle.wrapMode = LayoutWrapMode.Wrap;
            lineStyle.rowGap = 3;
            lines.push(new KeyedView(lineKey, new Row(lineKey + "-inline", pieces, lineStyle)));
          }
          prose.childGap = 3;
          blockView = new Column(key + "-lines", lines, prose);
        }
        if (documentMode && quoted) {
          var barStyle = new LayoutStyle();
          barStyle.width = LayoutAxis.fixed(3.0);
          barStyle.height = LayoutAxis.stretch();
          barStyle.background = context.theme.tokens.accent;
          barStyle.radiusTopLeft = barStyle.radiusBottomLeft = 3.0;
          var quoteRow = new LayoutStyle();
          quoteRow.width = LayoutAxis.grow();
          quoteRow.childGap = 0;
          rows.push(new KeyedView(key, new Row(key + "-quote", [
            new KeyedView("bar", new Column(key + "-quote-bar", [], barStyle)),
            new KeyedView("body", blockView)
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
          rows.push(new KeyedView(key, new Column(key + "-heading", [
            new KeyedView("text", blockView),
            new KeyedView("divider", new Column(key + "-heading-rule", [], dividerStyle))
          ], headWrap)));
        } else {
          rows.push(new KeyedView(key, blockView));
        }
      }
  }
}

/** Native grammar scanners follow the lifetime of the displayed code block. */
private class SessionCodeModelState {
  public var model:Null<WorkspaceFileTextModel>;
  public function new() {}
  public function dispose():Void { if (model != null) model.dispose(); model = null; }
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
      TextStyleOverride.text(size, null, null, code ? FontFamily.Monospace : FontFamily.Default)) :
      new ui.MarkdownEmphasis.MarkdownEmphasisText(label, size, context.theme.tokens.accent, face, variant);
    var link = new RootModifier();
    link.focusable = true;
    link.cursor = CursorShape.Hand;
    var semantics = new Semantics(AccessibilityRole.Link, label, destination);
    semantics.actions = AccessibilityAction.Activate;
    link.semantics = semantics;
    link.on(UiEventKind.Click, function(_) openLink(destination));
    link.on(UiEventKind.Activate, function(_) openLink(destination));
    return context.build(view, link);
  }
}
