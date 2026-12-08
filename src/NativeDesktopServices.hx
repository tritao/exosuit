import haxeon.ui.host.UiHostContext.DesktopUiHostContext;
import haxeon.platform.NativeKitError;
import haxeon.platform.dialog.FileDialogOptions;
import haxeon.platform.dialog.MessageDialogOptions;
import haxeon.platform.resource.Resource;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.DialogFlags;
import nativekit.ffi.NativeKitTypes.MessageButtons;
import nativekit.ffi.NativeKitTypes.MessageKind;
import nativekit.ffi.NativeKitTypes.MessageResult;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.async.Future;
import std.async.Outcome;
import haxe.io.Bytes;

private typedef PendingDialog = {
	/** Cancels the native dialog and settles its future as stopped, so its handler is not called. */
	var abandon:Void->Void;
}

/**
 * NativeKit-backed desktop services (file/folder dialogs, clipboard, and
 * shell) for the graphical application.
 *
 * NativeKit itself is owned and pumped by the `DesktopUiHost` the
 * application runs under, so this class does not call `nk_init`/`nk_shutdown`
 * or poll events on its own; it only issues requests through the host's
 * already-live `events.requests`, whose futures carry each dialog's answer.
 */
class NativeDesktopServices implements platform.HostFileDialogs {
	final host:DesktopUiHostContext;
	final pending:Array<PendingDialog> = [];

	public function new(host:DesktopUiHostContext) {
		this.host = host;
	}

	public function confirmSaveChanges(filename:String, handler:String->Void):Void {
		var options = new MessageDialogOptions('Do you want to save the changes you made to "' + filename + '"?\n\nYour changes will be lost if you don’t save them.');
		options.title = "exosuit";
		options.kind = MessageKind.Warning;
		options.buttons = MessageButtons.Save | MessageButtons.DontSave | MessageButtons.Cancel;
		dialog(host.events.requests.messageDialog(host.platformWindow, options), function(value) {
			var answer = switch value {
				case Ok(chosen): chosen.button == MessageResult.Yes ? "save" : chosen.button == MessageResult.No ? "discard" : "cancel";
				case _: "cancel";
			};
			handler(answer);
			host.requestFrame();
		});
	}

	public function confirmMoveToTrash(path:String, handler:(Bool, Bool)->Void):Void {
		var name = haxe.io.Path.withoutDirectory(path);
		var subject = sys.FileSystem.isDirectory(path) ? '"' + name + '" and its contents' : '"' + name + '"';
		var options = new MessageDialogOptions('Are you sure you want to delete ' + subject + '?\n\nYou can restore this from the Trash.');
		options.title = "exosuit";
		options.kind = MessageKind.Question;
		options.yesLabel = "Move to Trash";
		options.checkboxLabel = "Do not ask me again";
		options.buttons = MessageButtons.Yes | MessageButtons.Cancel;
		dialog(host.events.requests.messageDialog(host.platformWindow, options), function(value) {
			switch value {
				case Ok(chosen):
					var confirmed = chosen.button == MessageResult.Yes;
					handler(confirmed, confirmed && chosen.checkboxChecked);
				case _: handler(false, false);
			}
			host.requestFrame();
		});
	}

	/** Requests answer through futures, which expose no request id: these return 0, as `DrivenDialogs` does. */
	public function openFile(handler:Bool->Array<String>->Void, ?title:String,
			?initialPath:String, ?allowMultiple:Bool):haxe.Int64
		return chooseResource(false, title == null ? "Open" : title, null, initialPath,
			allowMultiple == true, handler);

	public function saveFile(handler:Bool->Array<String>->Void, ?title:String,
			?initialPath:String, ?suggestedName:String):haxe.Int64
		return chooseResource(true, title == null ? "Save" : title, suggestedName, initialPath,
			false, handler);

	public function selectDirectory(handler:Bool->Array<String>->Void, ?title:String,
			?initialPath:String):haxe.Int64 {
		var options = new FileDialogOptions();
		options.title = title == null ? "Select Folder" : title;
		if (initialPath != null) options.initialPath = initialPath;
		track(host.events.requests.selectResourceDirectory(host.platformWindow, options),
			function(paths) handler(paths != null, paths == null ? [] : paths));
		return 0;
	}

	function chooseResource(save:Bool, title:String, suggestedName:Null<String>,
			initialPath:Null<String>, allowMultiple:Bool, handler:Bool->Array<String>->Void):haxe.Int64 {
		var options = new FileDialogOptions();
		options.title = title;
		if (save) {
			options.flags = DialogFlags.ConfirmOverwrite;
			if (suggestedName != null) options.suggestedName = suggestedName;
		} else if (allowMultiple) options.flags = DialogFlags.AllowMultiple;
		if (initialPath != null) options.initialPath = initialPath;
		var requests = host.events.requests;
		var future = save ? requests.saveResource(host.platformWindow, options)
			: requests.openResource(host.platformWindow, options);
		track(future, function(paths) handler(paths != null, paths == null ? [] : paths));
		return 0;
	}

	/**
		Tracks a native dialog; `done` gets its answer, `Err(Cancelled)` when the user dismissed it. A dialog still open at
		shutdown is cancelled, and `done` is not called for it.
	**/
	function dialog<T>(future:Future<Result<T, NativeKitError>>, @:escaping done:Result<T, NativeKitError>->Void):Void {
		var entry:PendingDialog = {abandon: function() {
			future.cancel();
			future.stopObserving();
		}};
		pending.push(entry);
		future.onComplete(function(outcome) {
			pending.remove(entry);
			switch outcome {
				case Success(value): done(value);
				case Cancelled: done(Err(NativeKitError.Cancelled));
				case _:
			}
		});
	}

	function track(future:Future<Result<Array<Resource>, NativeKitError>>, @:escaping handler:Null<Array<String>>->Void):Void {
		dialog(future, function(value) {
			switch value {
				case Ok(items):
					if (items.length == 0) { handler(null); return; }
					var paths:Array<String> = [];
					for (item in items) {
						try paths.push(localPath(item.uri)) catch (_:Dynamic) {}
					}
					handler(paths.length == 0 ? null : paths);
				case _: handler(null);
			}
		});
	}

	public function readClipboardText(handler:String->Void):Void {
		host.events.requests.readClipboardText().onComplete(function(outcome) switch outcome {
			case Success(Ok(text)): handler(text);
			case Success(_): handler("");
			case _:
		});
	}

	public function writeClipboardText(text:String):Void
		require(NativeKit.nk_clipboard_set_text(text), "write clipboard text");

	public function openUrl(url:String):Void
		require(NativeKit.nk_shell_open_url(url), "open URL");

	public function openFileExternally(path:String):Void
		require(NativeKit.nk_shell_open_file(path), "open file");

	public function revealFile(path:String):Void
		require(NativeKit.nk_shell_reveal_file(path), "reveal file");

	public function shutdown():Void {
		for (entry in pending.copy())
			entry.abandon();
		pending.truncate(0);
	}

	static function require(result:NativeResult, operation:String):Void
		if (result != NativeResult.Ok)
			throw 'NativeKit could not $operation (${(cast result : Int)}): ${NativeKit.nk_last_error()}';

	/** Converts a `file://` resource URI to a local filesystem path. */
	public static function localPath(uri:String):String {
		if (!StringTools.startsWith(uri, "file://")) throw "Expected a local file URI";
		var encoded = uri.substr(7);
		if (StringTools.startsWith(encoded, "localhost/")) encoded = encoded.substr(9);
		if (!StringTools.startsWith(encoded, "/")) throw "Expected a local file URI";
		var source = Bytes.ofString(encoded);
		var output = Bytes.alloc(source.length);
		var count = 0;
		var i = 0;
		while (i < source.length) {
			var value = source.get(i++);
			if (value == 37) {
				if (i + 1 >= source.length) throw "Invalid file URI escape";
				var high = hex(source.get(i++));
				var low = hex(source.get(i++));
				if (high < 0 || low < 0) throw "Invalid file URI escape";
				value = high * 16 + low;
			}
			if (value == 0) throw "Invalid file URI";
			output.set(count++, value);
		}
		var path = output.sub(0, count).toString();
		if (Sys.systemName() == "Windows" && path.length > 2 && path.charAt(2) == ":") path = path.substr(1);
		return path;
	}

	static function hex(value:Int):Int {
		if (value >= 48 && value <= 57) return value - 48;
		if (value >= 65 && value <= 70) return value - 55;
		if (value >= 97 && value <= 102) return value - 87;
		return -1;
	}
}
