package ui;

import haxe.io.Bytes;
import haxeon.ui.Image;
import haxeon.ui.Image.ImageFormat;

/** Bounded header probe before asking the native decoder to allocate pixels. */
class SessionImageProbe {
 public static inline final MAX_BYTES = 4 * 1024 * 1024;
 public static inline final MAX_DIMENSION = 4096;
 /** Max decoded pixel count (~4 MiB RGBA) for preview/thumbnail fallback when native downscaling is unavailable. */
 public static inline final MAX_FALLBACK_PREVIEW_PIXELS = 1024 * 1024;
 static var nativeDecoderState:Int = 0; // 0 = unknown, 1 = available, -1 = unavailable
 static var nativeDecoderUnavailable:Bool = false;
 @:allow(ui)
 static function nativeDecoderAvailable():Bool {
  if (nativeDecoderUnavailable) return false;
  if (nativeDecoderState != 0) return nativeDecoderState > 0;
  try {
   var probe = Bytes.alloc(1);
   var ptr = SessionImageBytes.data(probe);
   decodeSessionPreview(ptr, 0, ptr, 0);
   nativeDecoderState = 1;
  } catch (_:Dynamic) {
   nativeDecoderState = -1;
   nativeDecoderUnavailable = true;
  }
  return nativeDecoderState > 0;
 }
 @:allow(ui)
 static function markNativeDecoderUnavailable():Void {
  nativeDecoderState = -1;
  nativeDecoderUnavailable = true;
 }
 /** Decode a bounded data URL only when the user requests a preview. */
 public static function dataUrl(value:String):Null<Bytes> {
  if (value == null || value.length > 5592440) return null;
  var comma=value.indexOf(","); if (comma < 0) return null;
  var header=value.substring(0,comma).toLowerCase();
  if (header != "data:image/png;base64" && header != "data:image/jpeg;base64" && header != "data:image/gif;base64") return null;
  var encoded=value.substr(comma+1);
  if (encoded.length == 0 || encoded.length % 4 != 0 || encoded.length > 5592408) return null;
  var bytes:Bytes;
  try { bytes=haxe.crypto.Base64.decode(encoded); } catch (_:Dynamic) return null;
  if (bytes.length == 0 || bytes.length > MAX_BYTES || haxe.crypto.Base64.encode(bytes) != encoded || dimensions(bytes) == null) return null;
  if (header == "data:image/png;base64" && bytes.get(0) != 137) return null;
  if (header == "data:image/jpeg;base64" && bytes.get(0) != 255) return null;
  if (header == "data:image/gif;base64" && bytes.get(0) != 71) return null;
  return bytes;
 }
 /** Decode bounded raster bytes in memory; falls back to UIKit's bundled decoder if libexosuit_clipboard is absent (e.g. Android). */
 public static function decode(bytes:Bytes):Null<Image> {
  var probed = dimensions(bytes);
  if (probed == null) return null;
  if (nativeDecoderAvailable()) {
   var pixels = Bytes.alloc(512 * 512 * 4);
   var size = 0;
   var nativeCalled = false;
   try {
    size = decodeSessionPreview(SessionImageBytes.data(bytes), bytes.length, SessionImageBytes.data(pixels), pixels.length);
    nativeCalled = true;
   } catch (_:Dynamic) {
    markNativeDecoderUnavailable();
   }
   if (nativeCalled) {
    var width = size >>> 16, height = size & 65535;
    if (width > 0 && height > 0 && width <= 512 && height <= 512)
     return Image.create(width, height, ImageFormat.Rgba8, pixels.sub(0, width * height * 4));
    return null;
   }
  }
  return decodeViaUiKit(bytes, probed, MAX_FALLBACK_PREVIEW_PIXELS);
 }
 /** Decode an original-resolution bounded image for the workspace editor; falls back to UIKit's bundled decoder if needed. */
 public static function decodeFull(bytes:Bytes):Null<Image> {
  var size = dimensions(bytes); if (size == null) return null;
  if (nativeDecoderAvailable()) {
   var pixels = Bytes.alloc(size.width * size.height * 4);
   var actual = 0;
   var nativeCalled = false;
   try {
    actual = decodeSessionFull(SessionImageBytes.data(bytes), bytes.length, SessionImageBytes.data(pixels), pixels.length);
    nativeCalled = true;
   } catch (_:Dynamic) {
    markNativeDecoderUnavailable();
   }
   if (nativeCalled) {
    if ((actual >>> 16) == size.width && (actual & 65535) == size.height)
     return Image.create(size.width, size.height, ImageFormat.Rgba8, pixels);
    return null;
   }
  }
  return decodeViaUiKit(bytes, size, MAX_DIMENSION * MAX_DIMENSION);
 }
 static var fallbackSequence = 0;
 /** Fallback using UIKit's bundled stb_image decoder via a short-lived private temp file when libexosuit_clipboard is unavailable. */
 static function decodeViaUiKit(bytes:Bytes, size:{width:Int, height:Int}, maxPixels:Int):Null<Image> {
  if (size == null) return null;
  if (size.width <= 0 || size.height <= 0 || size.width > MAX_DIMENSION || size.height > MAX_DIMENSION) return null;
  if (size.width * size.height > maxPixels) return null;
  var dir = Sys.getEnv("PRAGTICAL_PORTABLE");
  if (dir == null || dir == "") dir = Sys.getEnv("TEMP");
  if (dir == null || dir == "") dir = Sys.getEnv("TMPDIR");
  if (dir == null || dir == "") dir = "/tmp";
  var path = dir + "/exosuit-img-decode-" + Sys.getPid() + "-" + (++fallbackSequence) + ".bin";
  var loaded:Null<Image> = null;
  try {
   sys.io.File.saveBytes(path, bytes);
   loaded = Image.loadFile(path);
   if (loaded != null && (loaded.width != size.width || loaded.height != size.height
     || loaded.width <= 0 || loaded.height <= 0 || loaded.width > MAX_DIMENSION || loaded.height > MAX_DIMENSION
     || loaded.width * loaded.height > maxPixels)) {
    loaded.dispose();
    loaded = null;
   }
  } catch (_:Dynamic) {
   if (loaded != null) { loaded.dispose(); loaded = null; }
  }
  try { if (sys.FileSystem.exists(path)) sys.FileSystem.deleteFile(path); } catch (_:Dynamic) {}
  return loaded;
 }
 public static function readBounded(path:String):Null<Bytes> {
  var metadata = core.LocalFiles.metadata(path);
  if (metadata == null || metadata.size <= 0 || metadata.size > MAX_BYTES) return null;
  // Haxeon's file API supplies whole-file reads. Check both before and after
  // reading; the native decoder is never asked to decode oversized input.
  var bytes = sys.io.File.getBytes(path);
  return bytes.length > MAX_BYTES ? null : bytes;
 }
 public static function dimensions(bytes:Bytes):Null<{width:Int, height:Int}> {
  if (bytes == null || bytes.length > MAX_BYTES || bytes.length < 10) return null;
  var w = 0, h = 0;
  if (bytes.length >= 24 && bytes.get(0) == 137 && bytes.get(1) == 80 && bytes.get(2) == 78 && bytes.get(3) == 71
      && bytes.get(4) == 13 && bytes.get(5) == 10 && bytes.get(6) == 26 && bytes.get(7) == 10
      && bytes.getString(12, 4) == "IHDR") {
   w = be32(bytes, 16); h = be32(bytes, 20);
  } else if ((bytes.getString(0, 6) == "GIF87a" || bytes.getString(0, 6) == "GIF89a")) {
   w = bytes.get(6) | (bytes.get(7) << 8); h = bytes.get(8) | (bytes.get(9) << 8);
  } else if (bytes.get(0) == 255 && bytes.get(1) == 216) {
   var p = 2;
   while (p + 3 < bytes.length) {
    if (bytes.get(p++) != 255) return null;
    while (p < bytes.length && bytes.get(p) == 255) p++;
    if (p >= bytes.length) return null;
    var marker = bytes.get(p++);
    if (marker == 217 || marker == 218) break;
    if (marker == 1 || (marker >= 208 && marker <= 215)) continue;
    if (p + 1 >= bytes.length) return null;
    var len = (bytes.get(p) << 8) | bytes.get(p + 1);
    if (len < 2 || p + len > bytes.length) return null;
    if ((marker >= 192 && marker <= 195) || (marker >= 197 && marker <= 199)
       || (marker >= 201 && marker <= 203) || (marker >= 205 && marker <= 207)) {
     if (len < 7) return null;
     h = (bytes.get(p + 3) << 8) | bytes.get(p + 4);
     w = (bytes.get(p + 5) << 8) | bytes.get(p + 6); break;
    }
    p += len;
   }
  }
  return w > 0 && h > 0 && w <= MAX_DIMENSION && h <= MAX_DIMENSION ? {width:w, height:h} : null;
 }
 static function be32(b:Bytes, p:Int):Int
  return (b.get(p) << 24) | (b.get(p + 1) << 16) | (b.get(p + 2) << 8) | b.get(p + 3);
}

@:cNative("exosuit_clipboard", "exosuit_image_preview", "11,5,11,5>5")
extern function decodeSessionPreview(input:hl.Bytes, length:Int, output:hl.Bytes, capacity:Int):Int;
@:cNative("exosuit_clipboard", "exosuit_image_full", "11,5,11,5>5")
extern function decodeSessionFull(input:hl.Bytes, length:Int, output:hl.Bytes, capacity:Int):Int;
private extern class SessionImageBytes {
 @:hlNative("haxeon_runtime", "__bytes_get_data") public static function data(value:Bytes):hl.Bytes;
}
