package ui;

import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.TextStyle.ParagraphStyle;
import haxeon.ui.TextLayout;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextStyle;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleType;

/** Shared real font faces; mounted Markdown views hold leases and release the pool on unmount. */
class MarkdownEmphasis {
 static var leases:Int = 0;
 static var faces:Map<String, FontCollection> = [];
 static var unavailable:Map<String, Bool> = [];
 public static function acquire():MarkdownEmphasis { leases++; return new MarkdownEmphasis(); }
 function new() {}
 public function dispose():Void {
  leases--;
  if (leases == 0) { for (face in faces) face.dispose(); faces = []; unavailable = []; }
 }
 public function face(bold:Bool, italic:Bool):Null<FontCollection> {
  var key = (bold ? "bold" : "") + (italic ? "italic" : "");
  if (key == "" || unavailable.exists(key)) return null;
  var cached = faces.get(key); if (cached != null) return cached;
  var name = bold && italic ? "Bold Italic" : bold ? "Bold" : "Italic";
  var candidates:Array<String> = [];
  try candidates = switch Sys.systemName() {
   case "Windows":
    var windir = Sys.getEnv("WINDIR"); if (windir == null || windir == "") windir = "C:/Windows";
    [windir + "/Fonts/" + (bold && italic ? "segoeuiz.ttf" : bold ? "segoeuib.ttf" : "segoeuii.ttf")];
   case "Mac": ["/System/Library/Fonts/Supplemental/Arial " + name + ".ttf"];
   default: ["/usr/share/fonts/truetype/dejavu/DejaVuSans-" + (bold && italic ? "BoldOblique" : bold ? "Bold" : "Oblique") + ".ttf"];
  } catch (_:Dynamic) { unavailable.set(key, true); return null; }
  for (path in candidates) {
   var exists = false;
   try exists = sys.FileSystem.exists(path) catch (_:Dynamic) {}
   if (!exists) continue;
   var fonts:Null<FontCollection> = null;
   try {
    fonts = FontCollection.create(); fonts.add(path);
    // A symbol face keeps arrows and shapes in emphasized text from loading every system font (see PlatformFonts).
    for (symbols in PlatformFonts.symbolFallbacks()) if (sys.FileSystem.exists(symbols)) fonts.add(symbols);
    fonts.addDefaultFonts(); faces.set(key, fonts); return fonts;
   }
   catch (_:Dynamic) { if (fonts != null) fonts.dispose(); }
  }
  unavailable.set(key, true); return null;
 }
}

/** A measured, accessible text run using an isolated emphasized font collection. */
class MarkdownEmphasisText implements Stateful<MarkdownRunState> {
 public static final Kind = new StyleType("markdown-emphasis-text");
 final text:String; final size:Float; final color:Color; final fonts:FontCollection; final variant:String;
 public function new(text:String, size:Float, color:Color, fonts:FontCollection, variant:String) {
  this.text=text; this.size=size; this.color=color; this.fonts=fonts; this.variant=variant;
 }
 public function kind():StyleType return Kind;
 public function createState(context:BuildContext):MarkdownRunState return new MarkdownRunState();
 public function body(context:BuildContext, state:MarkdownRunState):ViewRoot {
  var signature = variant + ":" + text + "\x01" + size + ":" + color.red + ":" + color.green + ":" + color.blue + ":" + color.alpha;
  if (state.signature != signature || state.fonts != fonts) {
   state.dispose(); state.signature=signature; state.fonts=fonts;
   var created=TextLayout.create(fonts,text,100000,new TextStyle(size),new ParagraphStyle(TextWrap.None));
   state.layout=created;
   created.setColor(color);
   var bytes=haxe.io.Bytes.ofString(text), count=0;
   for (index in 0...bytes.length) if ((bytes.get(index) & 0xc0) != 0x80) count++;
   var minX=0.0, maxX=0.0;
   for (index in 0...count + 1) {
    var x=created.caret(new TextPosition(index,0)).x;
    minX=Math.min(minX,x); maxX=Math.max(maxX,x);
   }
   state.offset=minX; state.width=Math.max(0,maxX-minX);
  }
  var layout:TextLayout = cast state.layout, metrics=layout.measure();
  var offset = state.offset;
  var style=new LayoutStyle(); style.width=LayoutAxis.fixed(state.width); style.height=LayoutAxis.fixed(metrics.height);
  var node=context.createNode(context.rootId("emphasis-text"),LayoutVisualKind.Custom,style);
  node.setStyleIdentity(new haxeon.ui.style.StyleIdentity(new haxeon.ui.style.StyleType("markdown-emphasis"),null,[new haxeon.ui.style.StyleClass("markdown-emphasis")]));
  node.semantics=new Semantics(AccessibilityRole.Text,text);
  node.onPaint(function(canvas,_) canvas.drawText(layout,-offset,0));
  return node;
 }
}

private class MarkdownRunState implements Disposable {
 public var signature:String = "";
 public var fonts:Null<FontCollection>;
 public var layout:Null<TextLayout>;
 public var offset:Float = 0;
 public var width:Float = 0;
 public function new() {}
 public function dispose():Void { if (layout != null) layout.dispose(); layout=null; fonts=null; signature=""; }
}
