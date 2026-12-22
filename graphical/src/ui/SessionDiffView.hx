package ui;

import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.TextStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.style.StyleEnvironment.EnvironmentPointer;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.style.StyleType;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;
import workspace.client.SessionDiff;
import workspace.client.SessionDiff.SessionDiffFile;
import workspace.service.WorkspaceAgentProtocol.AgentFileChange;

/** Unified diff presentation; the raw input is retained for exact copying. */
class SessionDiffView implements Stateful<SessionDiffState> {
  static final Kind = StyleType("session-diff-view");
  var source:String;
  var copySource:String;
  var reportedFiles:Null<Array<AgentFileChange>>;
  final openLink:Null<String->Void>;
  final touch:Bool;
  public function new(source:String, ?openLink:String->Void, ?reportedFiles:Array<AgentFileChange>, ?copySource:String, touch:Bool = false) {
    this.source = source; this.copySource = copySource == null ? source : copySource; this.openLink = openLink; this.reportedFiles = reportedFiles; this.touch = touch;
  }
  public function update(source:String, ?reportedFiles:Array<AgentFileChange>, ?copySource:String):Void {
    this.source = source; this.copySource = copySource == null ? source : copySource; this.reportedFiles = reportedFiles;
  }
  public function kind():StyleType return Kind;
  public function createState(context:BuildContext):SessionDiffState return new SessionDiffState();

  static function action(label:String, handler:Void->Void, ?leadingIcon:IconName, ?iconSize:Float, ?accessibilityLabel:String,
      ?ellipsizeLabel:Bool, ?width:LayoutAxis, touch:Bool = false):Button {
    // A button's style is final: callers give its width here rather than editing it afterwards.
    var style = new LayoutStyle();
    style.height = LayoutAxis.fixed(touch ? 44 : 30);
    style.padding = new Insets(touch ? 10 : 8, 4, touch ? 10 : 8, 4);
    if (width != null) style.width = width;
    else if (touch && label == "") style.width = LayoutAxis.fixed(44);
    return new Button(label, style, handler, variant: ButtonVariant.Navigation, classes: [ExosuitPalette.ViewportToolClass],
      leadingIcon: leadingIcon, ellipsizeLabel: ellipsizeLabel, iconSize: iconSize == null ? null : Length.px(iconSize),
      accessibilityLabel: accessibilityLabel);
  }

  public function body(context:BuildContext, state:SessionDiffState):ViewRoot {
    var tokens = context.theme.tokens, rows:Array<Keyed> = [];
    var isTouch = touch || context.environment.pointer == EnvironmentPointer.Coarse;
    var isCopied = state.copied.value;
    var copy = action("", function() {
      context.clipboard.writeText(copySource);
      state.copied.value = true;
      state.copyTimer.schedule(context.animations, 2.0, function() state.copied.value = false);
    }, isCopied ? IconName.Check : IconName.Copy, 16, isCopied ? "Copied diff" : "Copy diff", null, null, isTouch);
    var top = new LayoutStyle(); top.width = LayoutAxis.grow(); top.childGap = 8;
    var title = new LayoutStyle(); title.width = LayoutAxis.grow();
    rows.push(new Keyed("heading", new Row([
      new Keyed("label", new Text("Changes", title, tokens.textSecondary, TextStyleOverride.text(Length.px(12)))),
      new Keyed("copy", copy)
    ], top)));
    var files:Array<SessionDiffFile> = [];
    var truncations:Array<Bool> = [];
    var invalidSlice = false;
    if (reportedFiles != null && reportedFiles.length > 0) {
      for (reported in reportedFiles) {
        if (reported.length == 0 && reported.truncated) continue;
        if (reported.offset < 0 || reported.length < 0 || reported.offset > source.length || reported.length > source.length - reported.offset) { invalidSlice = true; continue; }
        var lines:Array<workspace.client.SessionDiff.SessionDiffLine> = [];
        for (part in SessionDiff.parse(source.substring(reported.offset, reported.offset + reported.length)))
          for (line in part.lines) lines.push(line);
        var validPath = workspace.client.SessionLinkTarget.parse(reported.path) == null ? null : reported.path;
        files.push({title: reported.kind + " " + reported.path, path: validPath, lines: lines});
        truncations.push(reported.truncated);
      }
    }
    // Older or malformed metadata must never make the original patch disappear.
    if (files.length == 0) files = SessionDiff.parse(source);
    for (index in 0...files.length) {
      var file = files[index];
      var collapsed = state.collapsedSignal(index);
      var additions = 0, removals = 0;
      for (line in file.lines) { if (line.kind == "added") additions++; else if (line.kind == "removed") removals++; }
      var fileRows:Array<Keyed> = [];
      var fileHeader = new LayoutStyle(); fileHeader.width = LayoutAxis.grow(); fileHeader.childGap = 6;
      var toggle = action((collapsed.value ? "▸ " : "▾ ") + file.title, function() {
        collapsed.value = !collapsed.value;
      }, null, null, null, true, LayoutAxis.grow(), isTouch);
      var header:Array<Keyed> = [new Keyed("toggle", toggle),
        new Keyed("counts", new Text("+" + additions + "  −" + removals
          + (index < truncations.length && truncations[index] ? " · partial" : ""), null, tokens.textSecondary, TextStyleOverride.text(Length.px(12))))];
      if (file.path != null && openLink != null) {
        var path = file.path;
        var navigate:String->Void = cast openLink;
        header.push(new Keyed("open", action("Open file", function() navigate(path), null, null, null, null, null, isTouch)));
      }
      fileRows.push(new Keyed("header", new Row(header, fileHeader)));
      if (!collapsed.value) {
        var lineRows:Array<Keyed> = [], longest = 0;
        for (line in file.lines) if (line.text.length > longest) longest = line.text.length;
        var contentWidth = Math.max(320, longest * 8 + 95);
        var limit = Std.int(Math.min(file.lines.length, 500));
        for (lineIndex in 0...limit) {
          var line = file.lines[lineIndex];
          var color = line.kind == "added" ? tokens.success : line.kind == "removed" ? tokens.danger : tokens.textSecondary;
          var tint = line.kind == "added" || line.kind == "removed" ? Color.rgba(color.red, color.green, color.blue, 0.12) : tokens.surfaceSunken;
          var lineStyle = new LayoutStyle(); lineStyle.width = LayoutAxis.grow(contentWidth); lineStyle.height = LayoutAxis.fixed(24); lineStyle.background = tint;
          var numberStyle = new LayoutStyle(); numberStyle.width = LayoutAxis.fixed(72); numberStyle.padding = new Insets(6, 3, 4, 3);
          var lineTextStyle = new LayoutStyle(); lineTextStyle.width = LayoutAxis.grow(); lineTextStyle.height = LayoutAxis.fixed(24); lineTextStyle.padding = new Insets(2, 3, 4, 3); lineTextStyle.background = tint;
          var field = new TextField(line.text, null, lineTextStyle,
            "Diff line " + (lineIndex + 1), new TextStyle(13, FontFamily.Monospace), tokens.textPrimary, multiline:true, readOnly:true);
          lineRows.push(new Keyed("line-" + lineIndex, new Row([
            new Keyed("numbers", new Text((line.oldLine < 0 ? "" : Std.string(line.oldLine)) + "  " + (line.newLine < 0 ? "" : Std.string(line.newLine)), numberStyle, color, TextStyleOverride.text(Length.px(11), null, null, FontFamily.Monospace))),
            new Keyed("text", field)
          ], lineStyle)));
        }
        if (file.lines.length > limit) lineRows.push(new Keyed("limit", new Text("Additional lines are available by copying the diff.", null, tokens.textSecondary)));
        var body = new LayoutStyle(); body.width = LayoutAxis.grow(contentWidth); body.childGap = 0;
        var scroll = new LayoutStyle(); scroll.width = LayoutAxis.grow();
        scroll.height = LayoutAxis.fixed(Math.min(320, limit * 24 + (file.lines.length > limit ? 24 : 0)));
        var viewport = new ScrollView(new Column(lineRows, body), scroll, ScrollAxis.Both,
          fillViewport: true);
        fileRows.push(new Keyed("body", viewport));
        if (index < truncations.length && truncations[index]) fileRows.push(new Keyed("truncated", new Text("Diff preview truncated.", null, tokens.textSecondary)));
      }
      var fileStyle = new LayoutStyle(); fileStyle.width = LayoutAxis.grow(); fileStyle.childGap = 2;
      fileStyle.background = tokens.surfaceSunken;
      fileStyle.radius = CornerRadii.all(5);
      var frameStyle = new LayoutStyle(); frameStyle.width = LayoutAxis.grow();
      frameStyle.padding = new Insets(1, 1, 1, 1); frameStyle.background = WorkbenchBoundary.color(context);
      frameStyle.radius = CornerRadii.all(6);
      rows.push(new Keyed("file-" + index, new Column([
        new Keyed("content", new Column(fileRows, fileStyle))
      ], frameStyle)));
    }
    if (invalidSlice && truncations.length > 0) {
      rows.push(new Keyed("unassociated-label", new Text("Full patch · file metadata incomplete", null, tokens.textSecondary)));
      rows.push(new Keyed("unassociated-patch", new SessionDiffView(source, null, null, null, isTouch)));
    }
    var style = new LayoutStyle(); style.width = LayoutAxis.grow(); style.childGap = 4;
    return new Column(rows, style).build(context);
  }
}

private class SessionDiffState implements Disposable {
  public final copied = new std.reactive.Signal<Bool>(false);
  public final copyTimer = new OneShotUiTimer();
  final collapsed:Map<Int, std.reactive.Signal<Bool>> = [];
  public function new() {}
  public function collapsedSignal(index:Int):std.reactive.Signal<Bool> {
    var signal = collapsed.get(index);
    if (signal == null) {
      signal = new std.reactive.Signal<Bool>(false);
      collapsed.set(index, signal);
    }
    return signal;
  }
  public function dispose():Void copyTimer.cancel();
}
