package ui;

import haxe.io.Bytes;
import haxeon.ui.Image;
import haxeon.ui.Image.ImageFormat;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.ImageView;
import haxeon.ui.widgets.ImageView.ImageFit;

/** The keyed UI resource owns the decoded texture until this draft leaves the tree. */
class SessionDraftThumbnail implements Stateful<SessionDraftThumbnailState> {
 static final Kind = StyleType("session-draft-thumbnail");
 final key:String; final name:String; final bytes:Bytes;
 public function new(key:String, name:String, bytes:Bytes) { this.key=key; this.name=name; this.bytes=bytes; }
 public function kind():StyleType return Kind;
 public function createState(context:BuildContext):SessionDraftThumbnailState return new SessionDraftThumbnailState(bytes);
 public function body(context:BuildContext, state:SessionDraftThumbnailState):ViewRoot {
  var style = new LayoutStyle(); style.width = LayoutAxis.fixed(48); style.height = LayoutAxis.fixed(48);
  style.background = context.theme.tokens.surfaceSunken;
  if (state.image == null) return context.createNode(context.rootId("thumbnail-unavailable"), LayoutVisualKind.Box, style);
  var view = new ImageView(cast state.image, name + " preview", style, ImageFit.Contain);
  return view.build(context);
 }
}
private class SessionDraftThumbnailState implements Disposable {
 public var image:Null<Image>;
 public function new(bytes:Bytes) {
  if (SessionImageProbe.dimensions(bytes) == null) return;
  if (SessionImageProbe.nativeDecoderAvailable()) {
   var pixels = Bytes.alloc(96 * 96 * 4);
   var size = 0;
   var nativeCalled = false;
   try {
    size = decodeDraftThumbnail(DraftThumbnailBytes.data(bytes), bytes.length, DraftThumbnailBytes.data(pixels), pixels.length);
    nativeCalled = true;
   } catch (_:Dynamic) {
    SessionImageProbe.markNativeDecoderUnavailable();
   }
   if (nativeCalled) {
    var width = size >>> 16, height = size & 65535;
    if (width > 0 && height > 0 && width <= 96 && height <= 96)
     image = Image.create(width, height, ImageFormat.Rgba8, pixels.sub(0, width * height * 4));
    return;
   }
  }
  image = SessionImageProbe.decode(bytes);
 }
 public function dispose():Void { if (image != null) image.dispose(); image = null; }
}
@:cNative("exosuit_clipboard", "exosuit_image_thumbnail", "11,5,11,5>5")
extern function decodeDraftThumbnail(input:hl.Bytes, length:Int, output:hl.Bytes, capacity:Int):Int;
private extern class DraftThumbnailBytes {
 @:hlNative("haxeon_runtime", "__bytes_get_data") public static function data(value:Bytes):hl.Bytes;
}
