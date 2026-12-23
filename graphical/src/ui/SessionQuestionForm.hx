package ui;

import haxe.Json;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.core.BuildContext;
import haxeon.ui.style.StyleEnvironment.EnvironmentPointer;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Checkbox;
import haxeon.ui.widgets.controls.Radio;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;
import workspace.service.WorkspaceAgentProtocol.AgentQuestion;

private typedef QuestionDraft = { var selected:Array<String>; var other:Bool; var custom:String; }

/** Request-scoped answers are independent of the ordinary message composer. */
class SessionQuestionForm implements View {
 final key:String; final frame:Void->Void; final submit:String->Void; final provider:String; final touch:Bool;
 var questions:Array<AgentQuestion>; var enabled:Bool;
 var drafts:Map<String,QuestionDraft> = [];
 var signature:String;
 var oversized:Bool=false; var commaRestricted:Bool=false;
 public function new(key:String, questions:Array<AgentQuestion>, enabled:Bool, frame:Void->Void, submit:String->Void, ?provider:String, touch:Bool=false) {
  this.provider=provider; this.key=key; this.frame=frame; this.submit=submit; this.questions=questions; this.enabled=enabled; this.touch=touch;
  signature=Json.stringify(questions); initialize();
 }
 public function update(questions:Array<AgentQuestion>, enabled:Bool):Void {
  var next=Json.stringify(questions);
  if (next != signature) { signature=next; this.questions=questions; drafts=[]; initialize(); }
  else this.questions=questions;
  this.enabled=enabled;
 }
 function initialize():Void {
  if (questions == null) return;
  for (question in questions) drafts.set(question.id,{selected:[],other:question.options.length == 0,custom:""});
 }
 function payload():Null<String> {
  oversized=false; commaRestricted=false;
  if (!enabled || questions == null || questions.length == 0) return null;
  var result:Array<{id:String,answers:Array<String>}> = [];
  for (question in questions) {
   if (question.secret) return null;
   var draft=drafts.get(question.id);
   if (draft == null) return null;
   var answers:Array<String> = [];
   for (option in question.options) if (draft.selected.indexOf(option.label) >= 0) answers.push(option.label);
   if (draft.other && question.allowOther && StringTools.trim(draft.custom) != "") answers.push(draft.custom);
   if (answers.length == 0 || (!question.multiple && answers.length != 1)) return null;
   if (provider == "claude" && question.multiple) for (answer in answers) if (answer.indexOf(",") >= 0) {
    commaRestricted=true; return null;
   }
   result.push({id:question.id,answers:answers});
  }
  var encoded=Json.stringify(result);
  if (haxe.io.Bytes.ofString(encoded).length > 8192) { oversized=true; return null; }
  return encoded;
 }
 public function build(context:BuildContext):ViewRoot {
  var tokens=context.theme.tokens, rows:Array<Keyed> = [];
  var isTouch = touch || context.environment.pointer == EnvironmentPointer.Coarse;
  var optionStyle:Null<LayoutStyle> = null;
  if (isTouch) {
   var s = new LayoutStyle();
   s.width = LayoutAxis.grow();
   s.height = LayoutAxis.fit(context.rem(2.75));
   s.padding = new Insets(context.rem(0.25), context.rem(0.375), context.rem(0.25), context.rem(0.375));
   optionStyle = s;
  }
  if (questions != null) for (index in 0...questions.length) {
   var question=questions[index], draft:QuestionDraft=cast drafts.get(question.id);
   var children:Array<Keyed> = [];
   if (question.header != "") children.push(new Keyed("header",new Text(question.header,null,tokens.textSecondary,TextStyleOverride.text(Length.rem(0.75)))));
   var questionStyle=new LayoutStyle(); questionStyle.width=LayoutAxis.grow();
   children.push(new Keyed("question",new Text(question.question,questionStyle,tokens.textPrimary)));
   if (question.secret) children.push(new Keyed("secret",new Text("Secret answers require a client with a protected input field.",questionStyle,tokens.textSecondary)));
   else {
    for (optionIndex in 0...question.options.length) {
     var option=question.options[optionIndex], selected=draft.selected.indexOf(option.label) >= 0;
     if (question.multiple) {
      var check=new Checkbox(option.label,selected,function(value) {
       if (value && draft.selected.indexOf(option.label) < 0) draft.selected.push(option.label);
       else if (!value) draft.selected.remove(option.label);
       frame();
      }, optionStyle, enabled:enabled);
      children.push(new Keyed("option-"+optionIndex,check));
     } else {
      var radio=new Radio(option.label,option.label,selected,
       function(_) { draft.selected=[option.label]; draft.other=false; frame(); },optionStyle,enabled);
      children.push(new Keyed("option-"+optionIndex,radio));
     }
     if (option.description != "") {
      var description=new LayoutStyle(); description.width=LayoutAxis.grow(); description.padding=new Insets(context.rem(30.0 / 16.0),0,0,context.rem(0.25));
      children.push(new Keyed("description-"+optionIndex,new Text(option.description,description,tokens.textSecondary,TextStyleOverride.text(Length.rem(0.75)))));
     }
    }
    if (question.allowOther) {
     if (question.options.length > 0) {
      if (question.multiple) {
       var other=new Checkbox("Other",draft.other,function(value) { draft.other=value; frame(); },
        optionStyle, enabled:enabled);
       children.push(new Keyed("other",other));
      } else {
       var other=new Radio("Other","other",draft.other,
        function(_) { draft.selected=[]; draft.other=true; frame(); },optionStyle,enabled);
       children.push(new Keyed("other",other));
      }
     }
     if (question.options.length == 0 || draft.other) {
      var inputStyle=new LayoutStyle(); inputStyle.width=LayoutAxis.grow(); inputStyle.height=LayoutAxis.fixed(isTouch ? context.rem(2.75) : context.rem(2.25));
      var input=new TextField(draft.custom,function(value) { draft.custom=value; frame(); },inputStyle,
       "Answer for "+(question.header == "" ? question.question : question.header),placeholder:"Type your answer",enabled:enabled);
      children.push(new Keyed("custom",input));
     }
    }
   }
   var questionLayout=new LayoutStyle(); questionLayout.width=LayoutAxis.grow(); questionLayout.childGap=isTouch ? context.rem(0.375) : context.rem(3.0 / 16.0);
   children.push(new Keyed("space",new Text("")));
   rows.push(new Keyed("question-"+index,new Column(children,questionLayout)));
  }
  var answer=payload();
  var submitStyle:Null<LayoutStyle> = null;
  if (isTouch) {
   var s = new LayoutStyle();
   s.width = LayoutAxis.grow();
   s.height = LayoutAxis.fixed(context.rem(2.75));
   submitStyle = s;
  }
  var button=new Button("Submit answers",submitStyle,function() { var current=payload(); if (current != null) submit(current); }, enabled: answer != null);
  rows.push(new Keyed("submit",button));
  if (enabled && answer == null) rows.push(new Keyed("hint",new Text(oversized ? "Answers exceed the 8 KiB limit." : commaRestricted ? "Claude multiple-choice answers cannot contain commas." : "Answer each question to continue.",null,tokens.textSecondary,TextStyleOverride.text(Length.rem(0.75)))));
  var layout=new LayoutStyle(); layout.width=LayoutAxis.grow(); layout.childGap=context.rem(0.5);
  return new Column(rows,layout).build(context);
 }
}
