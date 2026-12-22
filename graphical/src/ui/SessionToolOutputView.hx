package ui;

import haxeon.ui.CornerRadii;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.Insets;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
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

/** Selectable, bounded output with a verbatim copy action. */
class SessionToolOutputView implements Stateful<SessionToolOutputState> {
 static final Kind = StyleType("session-tool-output");
 final key:String; final source:String; final partial:Bool; final copy:Null<String->Void>; final touch:Bool;
 public function new(key:String,source:String,partial:Bool,?copy:String->Void,touch:Bool=false) {
  this.key=key;this.source=source;this.partial=partial;this.copy=copy;this.touch=touch;
 }
 public function kind():StyleType return Kind;
 public function createState(context:BuildContext):SessionToolOutputState return new SessionToolOutputState();
 public function body(context:BuildContext, state:SessionToolOutputState):ViewRoot {
  var tokens=context.theme.tokens, copied=state.copied.value;
  var isTouch = touch || context.environment.pointer == EnvironmentPointer.Coarse;
  var actionStyle=new LayoutStyle();
  actionStyle.height=LayoutAxis.fixed(isTouch ? 44 : 30);
  if (isTouch) actionStyle.width=LayoutAxis.fixed(44);
  actionStyle.padding=new Insets(isTouch ? 12 : 8,4,isTouch ? 12 : 8,4);
  var action=new Button("",actionStyle,function() {
   if (copy == null) context.clipboard.writeText(source); else {var send:String->Void=cast copy;send(source);}
   state.copied.value = source;
  }, variant: ButtonVariant.Navigation, classes: [ExosuitPalette.ViewportToolClass],
   leadingIcon: copied==source ? IconName.Check : IconName.Copy, iconSize: Length.px(16),
   accessibilityLabel: copied==source ? "Copied output" : partial ? "Copy output preview" : "Copy output");
  var heading=new LayoutStyle();heading.width=LayoutAxis.grow();heading.childGap=8;heading.childAlignY=LayoutAlignmentY.Center;
  var label=new LayoutStyle();label.width=LayoutAxis.grow();
  var lines=source.split("\n"),longest=0;for (line in lines) if (line.length>longest) longest=line.length;
  var body=new LayoutStyle();body.width=LayoutAxis.fixed(Math.max(280,longest*8+24));
  body.height=LayoutAxis.fixed(Math.max(40,lines.length*21+12));body.padding=new Insets(8,6,8,6);
  var field=new TextField(source,null,body,"Tool output",new TextStyle(13,FontFamily.Monospace),tokens.textPrimary,multiline:true,readOnly:true);
  var viewport=new LayoutStyle();viewport.width=LayoutAxis.grow();viewport.height=LayoutAxis.fixed(Math.min(280,Math.max(40,lines.length*21+12)));
  var scroll=new ScrollView(field,viewport,ScrollAxis.Both,fillViewport:true);
  var card=new LayoutStyle();card.width=LayoutAxis.grow();card.childGap=4;card.padding=new Insets(8,6,8,6);card.background=tokens.surfaceSunken;
  card.radius=CornerRadii.all(5);
  var edge=new LayoutStyle();edge.width=LayoutAxis.grow();edge.padding=new Insets(1,1,1,1);edge.background=WorkbenchBoundary.color(context);
  edge.radius=CornerRadii.all(6);
  return new Column([new Keyed("card",new Column([
    new Keyed("heading",new Row([new Keyed("label",new Text(partial ? "Output · preview" : "Output",label,tokens.textSecondary,TextStyleOverride.text(Length.px(12)))),
      new Keyed("copy",action)],heading)),new Keyed("output",scroll)
  ],card))],edge).build(context);
 }
}
private class SessionToolOutputState {
 public final copied = new std.reactive.Signal<String>("");
 public function new() {}
}
