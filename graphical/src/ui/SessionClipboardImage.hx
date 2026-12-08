package ui;

import haxe.io.Bytes;

/** Reads an image without changing the system clipboard; bitmap PNG encoding runs off the UI thread. */
class SessionClipboardImage {
  static inline final MAX_BYTES = 2 * 1024 * 1024;
  static inline final STATUS_PENDING = -3;
  static var pendingCallback:Null<(Null<Bytes>, Null<String>)->Void> = null;
  static var pendingGeneration:Int = 0;
  static var pollBuffer:Null<Bytes> = null;

  /** Fast check without allocating or disturbing any in-flight encode. */
  public static function hasImage():Bool return clipboardHasImage() != 0;

  /** True while a background bitmap PNG encode is waiting to deliver its result. */
  public static function hasPending():Bool return pendingCallback != null;

  /** Cancels any pending background bitmap encode and notifies its caller so it never wedges. */
  public static function cancel():Void {
    var prev = pendingCallback;
    if (prev == null && pollBuffer == null) return;
    pendingGeneration++;
    pendingCallback = null;
    pollBuffer = null;
    clipboardImageCancel();
    if (prev != null) prev(null, null);
  }

  public static function read():{bytes:Null<Bytes>, error:Null<String>, ?pending:Null<((Null<Bytes>, Null<String>)->Void)->Void>, ?cancel:Null<Void->Void>} {
    // Fast check before allocating a 2 MiB buffer: plain-text Ctrl+V allocates nothing.
    if (clipboardHasImage() == 0) return {bytes:null, error:null};
    var buffer = Bytes.alloc(MAX_BYTES);
    var count = clipboardImageBegin(ClipboardBytes.data(buffer), buffer.length);
    if (count == 0) return {bytes:null, error:null};
    if (count == STATUS_PENDING) {
      var prev = pendingCallback;
      var generation = ++pendingGeneration;
      pendingCallback = null;
      pollBuffer = buffer;
      if (prev != null) prev(null, null);
      return {
        bytes: null,
        error: null,
        pending: function(done) {
          if (generation == pendingGeneration) {
            var displaced = pendingCallback;
            pendingCallback = done;
            if (displaced != null) displaced(null, null);
          } else if (done != null) {
            done(null, null);
          }
        },
        cancel: function() {
          if (generation == pendingGeneration) {
            pendingGeneration++;
            var displaced = pendingCallback;
            pendingCallback = null;
            pollBuffer = null;
            clipboardImageCancel();
            if (displaced != null) displaced(null, null);
          }
        }
      };
    }
    if (count < 0) return {bytes:null, error:count == -1 ? "Clipboard image exceeds the supported size" : "Could not read clipboard image"};
    return {bytes:buffer.sub(0, count), error:null};
  }

  /** Delivers a completed background bitmap PNG encode on the UI thread; zero work when idle. */
  public static function poll():Void {
    var callback = pendingCallback;
    if (callback == null) return;
    var buffer = pollBuffer != null ? pollBuffer : (pollBuffer = Bytes.alloc(MAX_BYTES));
    var count = clipboardImagePoll(ClipboardBytes.data(buffer), buffer.length);
    if (count == STATUS_PENDING) return;
    pendingCallback = null;
    pollBuffer = null;
    if (count == 0) callback(null, null);
    else if (count < 0) callback(null, count == -1 ? "Clipboard image exceeds the supported size" : "Could not read clipboard image");
    else callback(buffer.sub(0, count), null);
  }
}

@:cNative("exosuit_clipboard", "exosuit_clipboard_has_image", ">5")
extern function clipboardHasImage():Int;
@:cNative("exosuit_clipboard", "exosuit_clipboard_image_begin", "11,5>5")
extern function clipboardImageBegin(output:hl.Bytes, capacity:Int):Int;
@:cNative("exosuit_clipboard", "exosuit_clipboard_image_poll", "11,5>5")
extern function clipboardImagePoll(output:hl.Bytes, capacity:Int):Int;
@:cNative("exosuit_clipboard", "exosuit_clipboard_image_cancel", ">0")
extern function clipboardImageCancel():Void;
private extern class ClipboardBytes {
  @:hlNative("haxeon_runtime", "__bytes_get_data") public static function data(value:Bytes):hl.Bytes;
}
