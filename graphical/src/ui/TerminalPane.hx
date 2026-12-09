package ui;

import haxeon.platform.PlatformClock;
import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle.ParagraphStyle;
import haxeon.ui.Rect;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle.TextColorRange;
import haxeon.ui.TextStyle;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.Transform2D;
import haxeon.ui.animation.Animation;
import haxeon.ui.animation.Animation.DelayedAnimation;
import haxeon.ui.animation.AnimationScheduler.AnimationHandle;
import haxeon.ui.gestures.GestureRecognizer.VelocityTracker;
import haxe.io.Bytes;
import std.reactive.Signal;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.platform.input.TextEdit;
import nativekit.ffi.NativeKitTypes.TextEditAction;
import haxeon.ui.core.RenderNode.CachePolicy;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.View;
import haxeon.ui.widgets.CanvasView;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Stack;
import haxeon.ui.widgets.layout.Stack.StackChild;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import haxeon.ui.widgets.text.Text;
import sys.FileSystem;
import terminalsession.TerminalSession;
import terminalkit.CellRow;

private typedef TerminalBackground = {start:Int, end:Int, color:Color};
private typedef TerminalForeground = {start:Int, end:Int, packed:Int, background:Bool};
private typedef TerminalRow = {
	layout:TextLayout, text:String, fills:Array<TerminalBackground>, grid:Bool, selected:Bool,
	id:haxe.Int64, hash:haxe.Int64, reusable:Bool, serial:Int, paintRevision:Int, paintKey:String
};

/** Retained terminal rows; each row reuses a display list and shaped text. */
class TerminalPane implements AgentTerminalPanel {
	static inline final CONTROL_BAR_HEIGHT:Float = 26.0;
	static inline final TOUCH_CONTROL_BAR_HEIGHT:Float = 48.0;
	/** Height of the primary pinned touch-keys row (1dp top border + 50dp bar). */
	static inline final TOUCH_KEYS_BAR_HEIGHT:Float = 50.0;
	/** Height of the collapsible secondary touch-keys tray (1dp top border + 44dp tray). */
	static inline final TOUCH_KEYS_TRAY_HEIGHT:Float = 44.0;
	/** A finger moving this far (logical pixels) is a scroll, not a tap. */
	static inline final TOUCH_SLOP:Float = 10.0;
	static inline final CTRL_DOUBLE_TAP_SECONDS:Float = 0.40;
	static inline final LONG_PRESS_SECONDS:Float = 0.50;
	static inline final MIN_PINCH_FONT_SIZE:Float = 8.0;
	static inline final MAX_PINCH_FONT_SIZE:Float = 22.0;
	/**
		A touch host (a phone) has no Esc, Tab, Ctrl or arrows on its keyboard: this adds a 2-tier extra-keys bar
		under the grid, inertial touch scrolling, pinch-to-zoom, long-press selection, and tap-to-keyboard.
		Desktop panes leave it off and are unchanged.
	**/
	public var touchKeys:Bool = false;
	/** When true, an enclosing screen (such as TerminalScreen) renders the control notice externally. */
	public var externalControlStrip:Bool = false;
	/** Optional callback invoked when the touch bar's Hide KB button is pressed (e.g. to clear UI focus). */
	public var onHideKeyboard:Null<Void->Void> = null;
	/** The touch row's Enter key label (PhoneShell shows "Send"). */
	public var enterLabel:String = "\u23CE";
	/** Draw stand-ins for symbols the host's fonts lack (Android); see TerminalGlyphs. */
	public var substituteGlyphs:Bool = false;
	/** 0 = off, 1 = sticky one-shot, 2 = locked via double-tap. */
	var ctrlState:Int = 0;
	var lastCtrlTapAt:Float = 0.0;
	var altSticky:Bool = false;
	var touchKeysExpanded:Bool = false;
	/** Local signal for the touch-keys TrackedScope so toggling Ctrl/Alt/⋯ never calls requestFrame(). */
	final touchKeysRevision = new Signal<Int>(0);
	final touchKeysBody:TerminalTouchKeysBody;
	var composingText:String = "";
	var suppressedCommit:Null<String> = null;
	/** Touch pointer ids are negative (the platform's own), so a separate flag says a finger is down. */
	var touchActive:Bool = false;
	var touchPointer:Int = 0;
	var touchStartX:Float = 0.0;
	var touchStartY:Float = 0.0;
	var touchLastY:Float = 0.0;
	var touchRemainder:Float = 0.0;
	var touchMoved:Bool = false;
	var touchStoppedFling:Bool = false;
	final touchVelocity = new VelocityTracker();
	final flingAnimation:TerminalFlingAnimation;
	var flingHandle:Null<AnimationHandle> = null;
	/** Active touch pointers for 2-finger pinch-to-zoom. */
	final activeTouches:Map<Int, {x:Float, y:Float}> = [];
	var pinchActive:Bool = false;
	var pinchStartDist:Float = 0.0;
	var pinchStartFontSize:Float = 14.0;
	var pinchScale:Float = 1.0;
	var pinchPreviewFontSize:Int = 14;
	/** Long-press touch selection state. */
	final longPressAnimation:TerminalLongPressAnimation;
	var longPressHandle:Null<AnimationHandle> = null;
	var longPressLocalX:Float = 0.0;
	var longPressLocalY:Float = 0.0;
	var longPressTriggered:Bool = false;
	var touchSelectionActive:Bool = false;
	var touchSelectionAnchorCol:Int = 0;
	var touchSelectionAnchorRow:Int = 0;
	var touchSelectionExpandLevel:Int = 0;
	var paneNode:Null<RenderNode> = null;
	/** Which commands a key chord still runs while the terminal has focus; null: TerminalShortcutPolicy's defaults. */
	public var commandFilter:Null<String->Bool> = null;
	var pasteContext:Null<BuildContext> = null;
	public final session:TerminalSession;
	/**
		Rebuilds the whole application view: for what is built outside the rows (size, colors, control strip, touch keys)
		and for focus requests.
	**/
	final requestFrame:Void->Void;
	/**
		Bumped by every change only the rows show (output, cursor, selection, focus highlight, scrolling, font size). The
		rows read it in their own scope, which runs again by itself and asks for its frame: no root build.
	**/
	final changes = new Signal<Int>(0);
	/** What the rows' scope runs; a root build describes the scope again around it (see `rowsScope`). */
	final rowsBody:TerminalRowsBody;
	/** Publishes the IME caret at the cursor; made by the pane's build, run when the rows are laid out. */
	var textInputSync:Null<Void->Void> = null;
	final fonts:FontCollection;
	final renderedRows:Array<TerminalRow> = [];
	final revisions:Array<Int> = [];
	/** Reused for every row refreshRows rebuilds, so a repaint allocates nothing per cell. */
	final rowCells = new CellRow();
	final rowText = new TerminalRowText();
	final palette:TerminalPalette;
	final remoteBackend:Null<workspace.client.RpcTerminalBackend>;
	var showingControlNotice:Bool = false;
	var controlStatusText:String = "";
	var controlActionText:String = "";
	var controlDeclineText:String = "";
	var foreground:Color;
	var background:Color;
	var cellWidth:Float;
	var rowHeight:Float;
	/** Baseline of a primary-font row; every row's text is drawn onto it. */
	var gridBaseline:Float = 0.0;
	var fontSize:Float;
	var fontRevision:Int = 0;
	var rowSerial:Int = 0;
	var viewportWidth:Float = 0.0;
	var viewportHeight:Float = 0.0;
	var resolvedWidth:Float = 0.0;
	var resolvedHeight:Float = 0.0;
	var focusRequested:Bool = false;
	var focused:Bool = false;
	var synchronizedOutputSince:Float = -1;
	var synchronizedOutputGeneration:Int = 0;
	static inline final SYNCHRONIZED_OUTPUT_TIMEOUT:Float = 1.0;
	var focusGeneration:Int = 0;
	var closed:Bool = false;
	var selectionPointer:Int = -1;
	/** A drag the program would have copied itself, but this pane cannot send input: copy it here on release. */
	var selectionCopiesOnRelease = false;
	var selectionColumn:Int = 0;
	var selectionRow:Int = 0;
	var selectionMoved:Bool = false;
	final selectionGesture = new TerminalSelectionGesture();
	final selectionDrag = new TerminalSelectionDrag();
	var selectionScroll:Float = 0;
	var selectionColor:Color = Color.rgba(0.2, 0.43, 0.82, 0.55);
	var selectionPaintChanged:Bool = false;
	var hasSelection:Bool = false;
	var mouseButton:Int = -1;
	var mousePointer:Int = -1;
	var cursorRow:Int = -1;
	var cursorColumn:Int = -1;
	var cursorMode:Int = 1;
	var cursorOutlineColor:Color;
	var cursorOutlineWidth:Int = 1;

	static var sharedFonts:Null<FontCollection>;

	/**
		The fonts of every terminal without fonts of its own: one collection for all of them, kept for the process's life.
		The first monospace face on this host, then the symbol fallbacks (PlatformFonts), then the default fonts. Without
		the symbol font, the first character Consolas lacks (an agent CLI's ❯, ⏺ or ✻) sent the family to haxeon's
		registry fallback, which maps every "useful" system font (86 files) into the collection; with a collection per
		terminal that happened once per terminal (+860 MB working set for 4 agent terminals, evidence/t3-mem/runs).
	**/
	static function windowsConsolaFont():Null<String> {
		try {
			if (Sys.systemName() != "Windows") return null;
			var windir = Sys.getEnv("WINDIR");
			return (windir == null || windir == "" ? "C:/Windows" : windir) + "/Fonts/consola.ttf";
		} catch (_:Dynamic) {
			return null;
		}
	}

	static function terminalFonts():FontCollection {
		var fonts = sharedFonts;
		if (fonts != null && !fonts.isDisposed()) return fonts;
		fonts = FontCollection.create();
		// The first monospace face present on this host; system fallbacks are proportional.
		var envFont:Null<String> = null;
		try envFont = Sys.getEnv("EXOSUIT_TERMINAL_FONT") catch (_:Dynamic) {}
		var candidates:Array<Null<String>> = [envFont, "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
			"/System/Library/Fonts/Menlo.ttc", windowsConsolaFont(), "/system/fonts/DroidSansMono.ttf",
			"/system/fonts/CutiveMono.ttf"];
		for (mono in candidates) {
			if (mono == null || mono.length == 0) continue;
			var exists = false;
			try exists = FileSystem.exists(mono) && !FileSystem.isDirectory(mono) catch (_:Dynamic) {}
			if (!exists) continue;
			try {
				fonts.add(mono, FontFamily.Monospace);
				break;
			} catch (_:Dynamic) {}
		}
		for (symbols in PlatformFonts.symbolFallbacks()) {
			var exists = false;
			try exists = FileSystem.exists(symbols) && !FileSystem.isDirectory(symbols) catch (_:Dynamic) {}
			if (exists) try fonts.add(symbols, FontFamily.Monospace) catch (_:Dynamic) {}
		}
		fonts.addDefaultFonts();
		sharedFonts = fonts;
		return fonts;
	}

	public static function open(cwd:String, requestFrame:Void->Void, palette:TerminalPalette):TerminalPanel {
		var profile = terminalsession.TerminalProfile.shell(cwd);
		var backend = terminalsession.LocalPtyBackend.spawn(profile, 80, 24);
		try {
			var session = new TerminalSession(backend, terminalkit.Emulator.open(80, 24));
			try {
				return new TerminalPane(session, requestFrame, palette);
			} catch (error:Dynamic) {
				session.close();
				throw error;
			}
		} catch (error:Dynamic) {
			backend.close();
			throw error;
		}
	}

	public static function openRemote(provider:Void->Null<workspace.client.WorkspaceRpcEndpoint>, id:String, cwd:String, restored:Bool,
		requestFrame:Void->Void, palette:TerminalPalette, ?group:String, ?directory:String, ?providedFonts:FontCollection, autoClaimControl:Bool = false):TerminalPanel {
		var backend = new workspace.client.RpcTerminalBackend(provider,id,cwd,!restored,group,directory,autoClaimControl,true);
		var session = new TerminalSession(backend,terminalkit.Emulator.open(80,24,10000,"xterm-256color",false),false);
		try return new TerminalPane(session,requestFrame,palette,providedFonts,backend)
		catch (failure:Dynamic) { session.close(); throw failure; }
	}

	public function terminate(force:Bool):Void session.terminate(force);

	public function configureAgent(provider:String):Void {
		if (remoteBackend == null) throw "Agent CLIs require a workspace-owned terminal";
		remoteBackend.configureAgent(provider);
	}
	/** For a host on a slow link: see RpcTerminalBackend.recentHistoryBytes. Call right after opening. */
	public function recentHistoryOnly(bytes:Int):Void if (remoteBackend != null) remoteBackend.recentHistoryBytes = bytes;
	public function controlStatus():Null<String> return remoteBackend == null ? null : remoteBackend.controlStatus();
	/** A workspace terminal whose view holds the control lease. */
	public function controlling():Bool return remoteBackend != null && remoteBackend.isController();
	/** The view asks "Take control back?" instead of an observer's plain notice; see RpcTerminalBackend.offerControlBack. */
	public function offerControlBack():Void if (remoteBackend != null) remoteBackend.offerControlBack();
	/** The offer was made and the person has not answered it yet. */
	public function controlOfferOpen():Bool return remoteBackend != null && remoteBackend.controlOfferOpen();
	/** True when a remote terminal has been disconnected long enough to offer a 1-tap Reconnect. */
	public function canManualReconnect():Bool return remoteBackend != null && remoteBackend.canManualReconnect();
	/** Forces an immediate reconnect attempt on a remote terminal. */
	public function reconnectNow():Void {
		if (remoteBackend == null) return;
		remoteBackend.reconnectNow();
		syncControlLayout();
	}
	/** True when the remote terminal currently has a control/reconnect notice to surface. */
	public function needsControlNotice():Bool return showingControlNotice;
	/** Display label of the primary control action ("Take control", "Resume", "Restart", "Reconnect"), or "". */
	public function controlActionLabel():String {
		if (controlActionText.length == 0) return "";
		return controlActionText == "Restart Terminal" && remoteBackend != null
			? (remoteBackend.resumesConversation() ? "Resume" : "Restart") : controlActionText;
	}
	/** Display label of the secondary decline action ("Not now"), or "". */
	public function controlDeclineLabel():String return controlDeclineText;
	/** Triggers the primary control action (Take control / Resume / Restart / Reconnect) from an external header strip. */
	public function activateControl():Void {
		if (remoteBackend == null) return;
		remoteBackend.activateControl();
		syncControlLayout();
		if (pasteContext != null && paneNode != null) pasteContext.requestFocusAfterLayout(paneNode.id);
		requestFrame();
	}
	/** Triggers the secondary decline action ("Not now") from an external header strip. */
	public function declineControl():Void {
		if (remoteBackend == null) return;
		remoteBackend.declineControl();
		syncControlLayout();
		requestFrame();
	}
	/** The visible rows of the terminal as plain text, with trailing blank lines trimmed. */
	public function visibleText():String {
		var end = renderedRows.length;
		while (end > 0 && StringTools.rtrim(renderedRows[end - 1].text).length == 0) end--;
		var lines = [for (i in 0...end) StringTools.rtrim(renderedRows[i].text)];
		return lines.join("\n");
	}

	public function status():String
		return session.status;

	public function workspaceName():Null<String> return remoteBackend == null ? null : remoteBackend.name;

	/**
		Renderer state for lifecycle and acceptance diagnostics: `lines` holds every row of the screen (not the
		scrollback), so a check of the latest output finds it at the bottom of a tall terminal too.
	**/
	public function diagnosticState():Dynamic return {
		width: resolvedWidth, height: resolvedHeight,
		cellWidth: cellWidth, rowHeight: rowHeight,
		cursorColumn: cursorColumn, cursorRow: cursorRow,
		loading: remoteBackend != null && !remoteBackend.isSynchronized(),
		win32Input: !closed && session.emulator.win32InputMode(),
		lines: [for (row in renderedRows) StringTools.rtrim(row.text)]
	};

	public function columns():Int
		return session.emulator.columns();

	public function rows():Int
		return session.emulator.rows();

	public function new(session:TerminalSession, requestFrame:Void->Void, palette:TerminalPalette, ?providedFonts:FontCollection,
		?remoteBackend:workspace.client.RpcTerminalBackend) {
		this.session = session;
		this.requestFrame = requestFrame;
		this.palette = palette;
		this.remoteBackend = remoteBackend;
		rowsBody = new TerminalRowsBody(this);
		touchKeysBody = new TerminalTouchKeysBody(this);
		flingAnimation = new TerminalFlingAnimation(this);
		longPressAnimation = new TerminalLongPressAnimation(this);
		foreground = palette.foreground;
		background = palette.background;
		cursorOutlineColor = foreground;
		syncDefaultColors();
		fonts = providedFonts == null ? terminalFonts() : providedFonts;
		updateFontSize();
		if (remoteBackend != null) {
			remoteBackend.onControlChanged = function() {
				if (!closed) {
					syncControlLayout();
					requestFrame();
				}
			};
			syncControlLayout();
		}
		refreshRows(true);
	}

	function syncDefaultColors():Void {
		var fg = rgbColor(foreground), bg = rgbColor(background);
		session.emulator.setDefaultColors(fg, bg);
		if (remoteBackend != null) {
			// The service owns query replies and palette notifications for remote PTYs.
			session.emulator.takeReplies();
			remoteBackend.setDefaultColors(fg, bg);
		}
	}

	/** Rebuild the pane alone (contract C6). UI thread, outside any build. */
	public function invalidate():Void
		changes.value = changes.value + 1;

	static function rgbColor(color:Color):Int
		return (Math.round(color.red * 255) << 16) | (Math.round(color.green * 255) << 8) | Math.round(color.blue * 255);

	/**
		A workspace terminal opens once a layout gives it a grid. A window that draws no frames (macOS stops them while the
		screen is locked) never lays it out, so a program driving the window starts it at the emulator's grid instead; the
		first layout resizes it as usual, since the pane still has no viewport.
	**/
	public function sizeUnlaidOut():Void
		if (!closed && remoteBackend != null && viewportWidth <= 0.0) session.resize(session.emulator.columns(), session.emulator.rows());

	public function poll():Void {
		if (closed) return;
		if (inputFailure != null) {
			var failure = inputFailure;
			inputFailure = null;
			throw failure;
		}
		if (foreground != palette.foreground || background != palette.background) {
			foreground = palette.foreground;
			background = palette.background;
			cursorOutlineColor = foreground;
			syncDefaultColors();
			for (row in renderedRows) row.layout.setColor(foreground);
			refreshRows(true);
			// The backdrop and the control strip, outside the rows, take the new colors too.
			requestFrame();
		}
		if (fontSize != palette.fontSize) {
			updateFontSize();
			resizeToViewport(resolvedWidth, resolvedHeight);
			invalidate();
		}
		session.pollEvents();
		if (remoteBackend != null) syncControlLayout();
		// Shell echo and cursor motion arrive asynchronously, often after the
		// frame requested by the key itself. Schedule their presentation too.
		if (refreshRows(false)) invalidate();
	}

	inline function controlBarHeight():Float
		return touchKeys ? TOUCH_CONTROL_BAR_HEIGHT : CONTROL_BAR_HEIGHT;

	/** Keep the normal writable terminal quiet; show states that need attention. Cached atomically with its strings. */
	function showControlNotice():Bool
		return showingControlNotice && !externalControlStrip;

	function bumpTouchKeys():Void
		touchKeysRevision.value = touchKeysRevision.value + 1;

	/** The strip is built outside the rows' scope, so its changes rebuild the view. */
	function syncControlLayout():Void {
		if (remoteBackend == null) return;
		var showing = remoteBackend.needsControlNotice();
		var status = remoteBackend.controlStatus();
		var action = remoteBackend.controlAction();
		var decline = remoteBackend.controlDeclineAction();
		var changed = false;
		if (showing != showingControlNotice) {
			showingControlNotice = showing;
			viewportHeight = -1; // The notice can appear or disappear without a viewport resize.
			changed = true;
		}
		if (status != controlStatusText) {
			viewportHeight = -1;
			controlStatusText = status;
			changed = true;
		}
		if (action != controlActionText) {
			controlActionText = action;
			changed = true;
		}
		if (decline != controlDeclineText) {
			controlDeclineText = decline;
			changed = true;
		}
		if (changed) {
			if (touchKeys) bumpTouchKeys();
			requestFrame();
		}
	}

	/** Grid measurement and shaped rows must select the same fixed-pitch face. */
	function gridTextStyle():TextStyle return new TextStyle(fontSize, FontFamily.Monospace);

	function updateFontSize():Void {
		fontSize = palette.fontSize;
		var probe = TextLayout.create(fonts, "M", 64.0, gridTextStyle(), new ParagraphStyle(TextWrap.None));
		var metrics = probe.measure();
		cellWidth = Math.max(1.0, metrics.width);
		rowHeight = Math.max(1.0, Math.ceil(metrics.height + 2.0));
		gridBaseline = 0.0; // Measured from the new face on the next row paint.
		probe.dispose();
		for (revision in revisions) if (revision >= fontRevision) fontRevision = revision + 1;
		for (row in renderedRows) row.layout.dispose();
		viewportWidth = -1; viewportHeight = -1;
		renderedRows.truncate(0); revisions.truncate(0);
	}

	/** Move unchanged rows before recycling storage for newly visible content. */
	function relocateRows(nextCursorRow:Int, nextCursorMode:Int, focusChanged:Bool):Array<Int> {
		var emulator = session.emulator;
		var count = renderedRows.length;
		// Match all destinations before recycling layouts, so a new line cannot
		// overwrite a layout that a later viewport row still needs.
		var previous = renderedRows.copy();
		var byId:Map<String, Int> = new Map();
		for (index in 0...count) {
			var entry = previous[index];
			if (entry.reusable && entry.id != 0) byId.set(haxe.Int64.toStr(entry.id), index);
		}
		var sources:Array<Int> = [];
		var ids:Array<haxe.Int64> = [];
		var hashes:Array<haxe.Int64> = [];
		var used = [for (_ in 0...count) false];
		for (row in 0...count) {
			var id = emulator.rowId(row), hash = emulator.rowHash(row);
			ids.push(id); hashes.push(hash);
			var source = -1;
			var repaintCursor = focusChanged && (row == nextCursorRow || row == cursorRow);
			if (!repaintCursor && previous[row].id == id && previous[row].hash == hash
				&& !emulator.rowChanged(row)) source = row;
			else if (!repaintCursor && (nextCursorMode == 1 || row != nextCursorRow)) {
				var candidate = byId.get(haxe.Int64.toStr(id));
				if (candidate != null && !used[candidate] && previous[candidate].hash == hash) source = candidate;
			}
			if (source >= 0) used[source] = true;
			sources.push(source);
		}
		var recycle = 0;
		for (row in 0...count) {
			var source = sources[row];
			if (source < 0) {
				while (used[recycle]) recycle++;
				source = recycle++;
			}
			var entry = previous[source];
			renderedRows[row] = entry;
			entry.id = ids[row]; entry.hash = hashes[row];
			// An unfocused cursor repairs libtsm's swapped cell colors. Keep
			// cursor-bearing rows out of cross-position reuse in either focus mode.
			entry.reusable = nextCursorMode == 1 || row != nextCursorRow;
			if (sources[row] >= 0) {
				if (source != row) revisions[row]++;
			}
		}
		return sources;
	}

	function refreshRows(force:Bool, focusChanged:Bool = false):Bool {
		var emulator = session.emulator;
		// A redraw can span several PTY/RPC reads. Keep the retained rows and
		// cursor together until it completes, including while the viewport resizes.
		if (emulator.synchronizedOutput() && session.status == "running") {
			var now = Sys.time();
			var generation = emulator.synchronizedOutputGeneration();
			if (synchronizedOutputSince < 0 || generation != synchronizedOutputGeneration) {
				synchronizedOutputGeneration = generation;
				synchronizedOutputSince = now;
			}
			if (now - synchronizedOutputSince < SYNCHRONIZED_OUTPUT_TIMEOUT) return false;
		} else synchronizedOutputSince = -1;
		var changed = emulator.snapshot();
		var cursor = emulator.cursor();
		cursor.column = Std.int(Math.min(cursor.column, emulator.columns() - 1));
		cursor.row += emulator.scrollback(-1).current;
		var count = emulator.rows();
		if (!force && !focusChanged && !selectionPaintChanged && changed == 0 && count == renderedRows.length
			&& cursorRow == cursor.row && cursorColumn == cursor.column && cursorMode == cursor.mode) return false;
		while (renderedRows.length > count) {
			var row = renderedRows.pop();
			if (row != null) row.layout.dispose();
			revisions.pop();
		}
		while (renderedRows.length < count) {
			var layout = TextLayout.create(fonts, "", 8192.0, gridTextStyle(), new ParagraphStyle(TextWrap.None));
			layout.setColor(foreground);
			renderedRows.push({layout: layout, text: "", fills: [], grid: false, selected: false, id: 0, hash: 0, reusable: false, serial: ++rowSerial, paintRevision: 0, paintKey: ""});
			revisions.push(fontRevision);
			force = true;
		}
		var moved = false;
		if (!force) for (row in 0...count) {
			if (renderedRows[row].id != emulator.rowId(row)) { moved = true; break; }
		}
		var sources = moved ? relocateRows(cursor.row, cursor.mode, focusChanged) : null;
		for (row in 0...count) {
			var repaintCursor = focusChanged && (row == cursor.row || row == cursorRow);
			var repaintSelection = selectionPaintChanged && renderedRows[row].selected;
			if (sources != null) {
				if (sources[row] >= 0 && !repaintSelection) continue;
			} else if (!force && !repaintCursor && !repaintSelection && !emulator.rowChanged(row)) continue;
			var entry = renderedRows[row];
			entry.selected = false;
			entry.id = emulator.rowId(row); entry.hash = emulator.rowHash(row);
			entry.reusable = cursor.mode == 1 || row != cursor.row;
			var cells = emulator.readRow(row, rowCells);
			rowText.clear();
			var grid:Array<Float> = [];
			var gridRequired = false;
			var inkRuns:Array<TerminalForeground> = [];
			var fills:Array<TerminalBackground> = [];
			var offset = 0;
			for (column in 0...cells.length) {
				var width = cells.width(column);
				if (width == 0) continue;
				var count = rowText.addCell(cells, column, substituteGlyphs);
				if (!gridRequired && !cells.plainAscii(column)) {
					gridRequired = true;
					for (previous in 0...offset) grid.push(previous * cellWidth);
				}
				if (gridRequired) for (_ in 0...count) grid.push(column * cellWidth);
				var fg = cells.foreground(column);
				var bg = cells.background(column);
				if (!focused && cursor.mode != 1 && row == cursor.row && column == cursor.column) {
					// libtsm paints its block cursor by swapping cell colors. Decode
					// each packed color in its emitted role before undoing that swap;
					// this also preserves default colors and inverse-video content.
					var ink = TerminalColors.decode(bg, background, palette, true);
					var paper = TerminalColors.decode(fg, foreground, palette, false);
					appendForeground(inkRuns, offset, offset + count, bg, true);
					appendBackground(fills, column, column + width, paper);
					cursorOutlineColor = ink;
					cursorOutlineWidth = width;
				} else {
					if ((fg & 3) != 0) appendForeground(inkRuns, offset, offset + count, fg, false);
					if ((bg & 3) != 0) appendBackground(fills, column, column + width,
						TerminalColors.decode(bg, background, palette, true));
				}
				if ((fg & terminalkit.Emulator.SELECTED) != 0) {
					entry.selected = true;
					appendBackground(fills, column, column + width, selectionColor);
				}
				offset += count;
			}
			var next = rowText.toString();
			if (next != entry.text) entry.layout.setText(next);
			if (gridRequired) {
				grid.push(cells.length * cellWidth);
				entry.layout.setGridPositions(grid);
			} else if (entry.grid) entry.layout.setGridPositions([]);
			entry.grid = gridRequired;
			entry.layout.setColorRanges([for (run in inkRuns) new TextColorRange(run.start, run.end,
				TerminalColors.decode(run.packed, run.background ? background : foreground, palette, run.background))]);
			entry.text = next;
			entry.fills = fills;
			entry.paintRevision++;
			entry.paintKey = 'terminal-row-${entry.serial}-${entry.paintRevision}';
			revisions[row]++;
		}
		if (cursorRow != cursor.row || cursorColumn != cursor.column || cursorMode != cursor.mode) {
			if (cursorRow >= 0 && cursorRow < revisions.length) revisions[cursorRow]++;
			cursorRow = cursor.row;
			cursorColumn = cursor.column;
			cursorMode = cursor.mode;
			if (cursorRow >= 0 && cursorRow < revisions.length) revisions[cursorRow]++;
		}
		terminalsession.TerminalLatencyTrace.mark("terminal.rows.ready");
		selectionPaintChanged = false;
		return true;
	}

	/** Keep codepoint offsets and cursor color roles while decoding only once per run. */
	static function appendForeground(runs:Array<TerminalForeground>, start:Int, end:Int, packed:Int, background:Bool):Void {
		var previous = runs.length == 0 ? null : runs[runs.length - 1];
		if (previous != null && previous.end == start && previous.packed == packed && previous.background == background)
			previous.end = end;
		else runs.push({start: start, end: end, packed: packed, background: background});
	}

	/** One fill per color run avoids antialiased seams at fractional cell edges. */
	static function appendBackground(fills:Array<TerminalBackground>, start:Int, end:Int, color:Color):Void {
		var previous = fills.length == 0 ? null : fills[fills.length - 1];
		if (previous != null && previous.end == start && previous.color.red == color.red
			&& previous.color.green == color.green && previous.color.blue == color.blue && previous.color.alpha == color.alpha)
			previous.end = end;
		else fills.push({start: start, end: end, color: color});
	}

	function setFocused(value:Bool):Void {
		if (closed || focused == value) return;
		focused = value;
		focusGeneration++;
		session.emulator.focus(value);
		deliverInput(session.flushInput);
		refreshRows(false, true);
		invalidate();
	}

	/** Typed text follows the shell's input mode; ConPTY asks for Win32 key events. `exosuit.terminal.send` types this way. */
	/** Text for the program. Returns why it was refused (over the 1 MiB the emulator holds, say), or null when sent. */
	public function sendText(text:String):Null<String> {
		try session.input(Bytes.ofString(text), false) catch (error:Dynamic) return inputRefusal(error);
		return null;
	}

	/** A refusal in words for the status bar: the emulator refuses a paste or text whose encoding is over 1 MiB. */
	static function inputRefusal(error:Dynamic):String {
		var message = Std.string(error);
		return message.indexOf("pending input limit") >= 0 ? "Paste too large for the terminal (over 1 MiB)" : message;
	}

	/** Non-fatal input refusals that leave the terminal alive and usable. */
	static function isNonFatalInputRefusal(error:Dynamic):Bool {
		var message = Std.string(error);
		return message.indexOf("pending input limit") >= 0
			|| message == "Terminal input queue exceeds limit"
			|| message == "PTY input queue is full";
	}

	/** Maps one character (with Ctrl) to its ASCII control byte, or -1 if unmapped. */
	static function ctrlCharCode(ch:Int):Int {
		if (ch >= 65 && ch <= 90) return ch - 64; // A-Z
		if (ch >= 97 && ch <= 122) return ch - 96; // a-z
		return switch ch {
			case 32, 64, 50: 0;  // Space, @, 2 -> NUL
			case 91: 27;         // [ -> ESC
			case 92: 28;         // \ -> FS
			case 93: 29;         // ] -> GS
			case 94, 126, 54: 30; // ^, ~, 6 -> RS
			case 95, 47, 63: 31;  // _, /, ? -> US
			default: -1;
		};
	}

	/** Typed text; with sticky/locked Ctrl or sticky Alt of the extra-keys bar set, letters become control/Meta bytes. */
	function sendTyped(text:String):Void {
		if (ctrlState > 0) {
			if (ctrlState == 1) {
				ctrlState = 0;
				bumpTouchKeys();
			}
			// Mobile keyboards (Gboard) sometimes commit a letter with a trailing space ("c ").
			var trimmed = text.length == 2 && text.charCodeAt(1) == 32 ? text.substr(0, 1) : text;
			var mapped = trimmed.length == 1 ? ctrlCharCode(trimmed.charCodeAt(0)) : -1;
			if (mapped >= 0) {
				writeInput(Bytes.ofString(String.fromCharCode(mapped)));
				return;
			}
		} else if (altSticky) {
			altSticky = false;
			bumpTouchKeys();
			writeInput(Bytes.ofString("\x1b" + text));
			return;
		}
		try session.input(Bytes.ofString(text), false) catch (error:Dynamic) recordInputError(error);
	}

	/** Flushes any active IME composition to the PTY before sending a touch key (Enter, Tab, Esc, arrows, ^C). */
	function flushComposition():Void {
		if (composingText.length == 0) return;
		var pending = composingText;
		composingText = "";
		if (!canSendInput()) return;
		suppressedCommit = pending;
		prepareInput();
		sendTyped(pending);
		deliverInput(session.flushInput);
		if (pasteContext != null) pasteContext.textInput.resetPublished();
		var sync = textInputSync;
		if (sync != null) sync();
	}

	static function isTouch(event:UiEvent):Bool return Std.isOfType(event.data, haxeon.ui.core.UiEvent.UiTouchData);

	function bottomInset():Float {
		if (!touchKeys) return 0.0;
		var base = TOUCH_KEYS_BAR_HEIGHT + 1.0;
		return touchKeysExpanded ? base + TOUCH_KEYS_TRAY_HEIGHT + 1.0 : base;
	}

	/** A finger moved `lines` rows down (positive) or up: older output comes into view, or a wheel event goes to the program. */
	function touchScroll(lines:Int, event:UiEvent):Void {
		if (session.emulator.mouseMode() != 0 && canSendInput()) {
			for (_ in 0...Std.int(Math.min(5, Math.abs(lines)))) reportMouse(event, lines > 0 ? 64 : 65, 1);
			return;
		}
		var current = session.emulator.scrollback(-1).current;
		session.emulator.scrollback(Std.int(Math.max(0, current + lines)));
		refreshRows(false);
		invalidate();
	}

	function stopFling():Void {
		flingAnimation.stop();
		if (flingHandle != null) {
			flingHandle.cancel();
			flingHandle = null;
		}
	}

	function cancelLongPress():Void {
		longPressAnimation.stop();
		if (longPressHandle != null) {
			longPressHandle.cancel();
			longPressHandle = null;
		}
	}

	function clearTouchSelection():Void {
		touchSelectionActive = false;
		touchSelectionExpandLevel = 0;
		clearSelection();
		invalidate();
	}

	function triggerLongPressSelection():Void {
		if (closed || !touchActive || touchMoved || pinchActive) return;
		longPressTriggered = true;
		touchSelectionActive = true;
		var cell = cellAt(longPressLocalX, longPressLocalY);
		touchSelectionAnchorCol = cell.column;
		touchSelectionAnchorRow = cell.row;
		touchSelectionExpandLevel = 0;
		session.emulator.selectionWord(cell.column, cell.row);
		hasSelection = true;
		if (pasteContext != null) pasteContext.textInput.deactivate();
		setFocused(false);
		refreshRows(false);
		invalidate();
	}

	function expandTouchSelection():Void {
		if (closed || !touchSelectionActive) return;
		touchSelectionExpandLevel++;
		if (touchSelectionExpandLevel == 1) {
			session.emulator.selectionLine(touchSelectionAnchorCol, touchSelectionAnchorRow);
		} else {
			var span = touchSelectionExpandLevel - 1;
			var topRow = Std.int(Math.max(0, touchSelectionAnchorRow - span));
			var bottomRow = Std.int(Math.min(session.emulator.rows() - 1, touchSelectionAnchorRow + span));
			session.emulator.selectionStart(0, topRow);
			session.emulator.selectionTarget(Std.int(Math.max(0, session.emulator.columns() - 1)), bottomRow);
		}
		hasSelection = true;
		refreshRows(false);
		invalidate();
	}

	function copyTouchLine(clipboard:haxeon.ui.core.ClipboardService):Void {
		if (closed) return;
		session.emulator.selectionLine(touchSelectionAnchorCol, touchSelectionAnchorRow);
		hasSelection = true;
		copySelection(clipboard);
		clearTouchSelection();
	}

	function makeTouchKey(context:BuildContext, id:String, label:String, accessibilityLabel:String,
			active:Bool = false, primary:Bool = false, repeatable:Bool = false, ?onLongPress:Void->Void,
			enabled:Bool = true, minWidth:Float = 44.0):KeyedView {
		var tokens = context.theme.tokens;
		var style = new LayoutStyle();
		style.width = LayoutAxis.fit(minWidth);
		style.height = LayoutAxis.fixed(44.0);
		style.padding = new Insets(10.0, 0.0, 10.0, 0.0);
		style.radiusTopLeft = style.radiusTopRight = style.radiusBottomLeft = style.radiusBottomRight = 8.0;
		var usePrimary = primary || active;
		var textColor = !enabled ? tokens.textDisabled : (usePrimary ? tokens.textOnAccent : tokens.textPrimary);
		var labelView = new Text(label, null, textColor,
			new haxeon.ui.core.TextStyleOverride(null, 13, null, TextWrap.None, haxeon.ui.TextStyle.TextAlignment.Center, null, null, textColor));
		var keyId = id;
		var button = new TouchKeyButton(label, style, function() touchKey(keyId), "touch-key-" + keyId, active, labelView,
			accessibilityLabel, repeatable, onLongPress, usePrimary ? ButtonVariant.Primary : ButtonVariant.Secondary, enabled);
		return new KeyedView(keyId, button);
	}

	/** 2-tier touch-keys bar built inside its own TrackedScope so toggles never trigger requestFrame(). */
	function buildTouchKeys(context:BuildContext):ViewRoot {
		var tokens = context.theme.tokens;
		var borderColor = tokens.border;
		var barBg = tokens.surface;
		var trayBg = tokens.surfaceSunken;
		var writable = canSendInput();
		var rows:Array<KeyedView> = [];

		if (touchKeysExpanded) {
			var topRule = new LayoutStyle();
			topRule.width = LayoutAxis.stretch();
			topRule.height = LayoutAxis.fixed(1.0);
			topRule.background = borderColor;
			rows.push(new KeyedView("tray-rule", new Column("touch-keys-tray-rule", [], topRule)));

			var trayKeys:Array<KeyedView> = [
				makeTouchKey(context, "shift-tab", "S-Tab", "Shift Tab"),
				makeTouchKey(context, "paste", "Paste", "Paste"),
				makeTouchKey(context, "left", "\u2190", "\u2190", false, false, true),
				makeTouchKey(context, "right", "\u2192", "\u2192", false, false, true),
				makeTouchKey(context, "alt", "Alt", "Alt", altSticky),
				makeTouchKey(context, "ctrl-d", "^D", "Ctrl D"),
				makeTouchKey(context, "ctrl-l", "^L", "Ctrl L"),
				makeTouchKey(context, "slash", "/", "/"),
				makeTouchKey(context, "pipe", "|", "|"),
				makeTouchKey(context, "dash", "-", "-"),
				makeTouchKey(context, "tilde", "~", "~"),
				makeTouchKey(context, "hide-kb", "Hide KB", "Hide keyboard")
			];
			var trayRowStyle = new LayoutStyle();
			trayRowStyle.width = LayoutAxis.fit();
			trayRowStyle.height = LayoutAxis.fixed(TOUCH_KEYS_TRAY_HEIGHT);
			trayRowStyle.direction = haxeon.ui.LayoutStyle.LayoutDirection.LeftToRight;
			trayRowStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
			trayRowStyle.childGap = 5.0;
			trayRowStyle.padding = new Insets(6.0, 0.0, 6.0, 0.0);
			var trayScrollStyle = new LayoutStyle();
			trayScrollStyle.width = LayoutAxis.stretch();
			trayScrollStyle.height = LayoutAxis.fixed(TOUCH_KEYS_TRAY_HEIGHT);
			trayScrollStyle.background = trayBg;
			rows.push(new KeyedView("tray", new ScrollView("terminal-touch-keys-tray",
				new Row("terminal-touch-keys-tray-row", trayKeys, trayRowStyle), trayScrollStyle, ScrollAxis.Horizontal, null, null, false)));
		}

		var barRule = new LayoutStyle();
		barRule.width = LayoutAxis.stretch();
		barRule.height = LayoutAxis.fixed(1.0);
		barRule.background = borderColor;
		rows.push(new KeyedView("bar-rule", new Column("touch-keys-bar-rule", [], barRule)));

		var ctrlLabel = ctrlState == 2 ? "Ctrl \u2022" : "Ctrl";
		var leftKeys:Array<KeyedView> = [
			makeTouchKey(context, "esc", "Esc", "Esc"),
			makeTouchKey(context, "tab", "Tab", "Tab", false, false, false, function() touchKey("shift-tab")),
			makeTouchKey(context, "ctrl", ctrlLabel, "Ctrl", ctrlState > 0),
			makeTouchKey(context, "ctrl-c", "^C", "Ctrl C"),
			makeTouchKey(context, "up", "\u2191", "\u2191", false, false, true),
			makeTouchKey(context, "down", "\u2193", "\u2193", false, false, true),
			makeTouchKey(context, "more", "\u22EF", "More keys", touchKeysExpanded)
		];
		var leftRowStyle = new LayoutStyle();
		leftRowStyle.width = LayoutAxis.fit();
		leftRowStyle.height = LayoutAxis.fixed(44.0);
		leftRowStyle.direction = haxeon.ui.LayoutStyle.LayoutDirection.LeftToRight;
		leftRowStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
		leftRowStyle.childGap = 5.0;
		var leftScrollStyle = new LayoutStyle();
		leftScrollStyle.width = LayoutAxis.grow();
		leftScrollStyle.height = LayoutAxis.fixed(44.0);
		var leftScroll = new ScrollView("terminal-touch-keys-scroll",
			new Row("terminal-touch-keys", leftKeys, leftRowStyle), leftScrollStyle, ScrollAxis.Horizontal, null, null, false);

		var sendKey = makeTouchKey(context, "enter", enterLabel, enterLabel, false, true, false, null, writable, 56.0);
		var barStyle = new LayoutStyle();
		barStyle.width = LayoutAxis.stretch();
		barStyle.height = LayoutAxis.fixed(TOUCH_KEYS_BAR_HEIGHT);
		barStyle.direction = haxeon.ui.LayoutStyle.LayoutDirection.LeftToRight;
		barStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
		barStyle.childGap = 5.0;
		barStyle.padding = new Insets(6.0, 3.0, 6.0, 3.0);
		barStyle.background = barBg;
		rows.push(new KeyedView("bar", new Row("terminal-touch-keys-bar", [
			new KeyedView("left-keys", leftScroll),
			sendKey
		], barStyle)));

		var wrapperStyle = new LayoutStyle();
		wrapperStyle.width = LayoutAxis.stretch();
		wrapperStyle.height = LayoutAxis.fit();
		return new Column("terminal-touch-keys-root", rows, wrapperStyle).build(context);
	}

	function touchKeysScope():TrackedScope {
		var body = touchKeysBody, rev = touchKeysRevision;
		return new TrackedScope("terminal-touch-keys-scope", function():View {
			rev.value;
			return body;
		});
	}

	function touchKey(id:String):Void {
		if (id == "ctrl") {
			var now = Sys.time();
			if (ctrlState == 0) {
				ctrlState = 1;
				lastCtrlTapAt = now;
			} else if (ctrlState == 1) {
				ctrlState = (now - lastCtrlTapAt <= CTRL_DOUBLE_TAP_SECONDS) ? 2 : 0;
			} else {
				ctrlState = 0;
			}
			bumpTouchKeys();
			return;
		}
		if (id == "alt") {
			altSticky = !altSticky;
			bumpTouchKeys();
			return;
		}
		if (id == "more") {
			touchKeysExpanded = !touchKeysExpanded;
			viewportHeight = -1;
			resizeToViewport(resolvedWidth, resolvedHeight);
			bumpTouchKeys();
			invalidate();
			return;
		}
		if (id == "hide-kb") {
			if (pasteContext != null) pasteContext.textInput.deactivate();
			setFocused(false);
			if (onHideKeyboard != null) onHideKeyboard();
			return;
		}
		flushComposition();
		if (id == "paste") {
			pasteClipboard(false);
			return;
		}
		var targetNode = paneNode;
		if (!canSendInput() || targetNode == null) return;
		if (id == "ctrl-c" || id == "ctrl-d" || id == "ctrl-l") {
			if (ctrlState == 1) { ctrlState = 0; bumpTouchKeys(); }
			if (altSticky) { altSticky = false; bumpTouchKeys(); }
			prepareInput();
			var byte = id == "ctrl-c" ? "\x03" : id == "ctrl-d" ? "\x04" : "\x0c";
			writeInput(Bytes.ofString(byte));
			deliverInput(session.flushInput);
			invalidate();
			return;
		}
		if (id == "slash" || id == "pipe" || id == "dash" || id == "tilde") {
			var ch = switch id {
				case "slash": "/";
				case "pipe": "|";
				case "dash": "-";
				default: "~";
			};
			prepareInput();
			sendTyped(ch);
			deliverInput(session.flushInput);
			invalidate();
			return;
		}
		var modifiers = UiModifier.empty();
		if (ctrlState > 0) modifiers |= UiModifier.Control;
		if (altSticky) modifiers |= UiModifier.Alt;
		var stateChanged = false;
		if (ctrlState == 1) { ctrlState = 0; stateChanged = true; }
		if (altSticky) { altSticky = false; stateChanged = true; }
		if (stateChanged) bumpTouchKeys();
		if (id == "shift-tab") {
			// The terminfo back-tab, sent as is so no emulator mapping can turn it into a plain Tab.
			prepareInput();
			writeInput(Bytes.ofString("\x1b[Z"));
			deliverInput(session.flushInput);
			invalidate();
			return;
		}
		var key = switch id {
			case "esc": UiKey.Escape;
			case "tab": UiKey.Tab;
			case "left": UiKey.Left;
			case "down": UiKey.Down;
			case "up": UiKey.Up;
			case "right": UiKey.Right;
			default: UiKey.Enter;
		};
		handleKey(new UiEvent(UiEventKind.KeyDown, targetNode.id, 0.0, 0.0, 0.0, 0.0, 0, key, modifiers));
		deliverInput(session.flushInput);
		invalidate();
	}

	/** Reads the clipboard and pastes it (bracketed when the program asked for that); with no text it passes ^V on when asked. */
	function pasteClipboard(passControlV:Bool):Void {
		var reader = pasteContext;
		if (reader == null) return;
		pasteFromClipboard(reader.clipboard, passControlV);
	}

	function pasteFromClipboard(clipboard:haxeon.ui.core.ClipboardService, passControlV:Bool):Void {
		if (!canSendInput()) return;
		// The clipboard is read now, when the key arrives. The key was delivered to this
		// terminal, so the paste belongs here even if focus flickers before completion.
		try clipboard.readText(function(answer) {
			// A read that failed or was cancelled pastes nothing and passes nothing on.
			var text = switch answer {
				case Ok(text): text;
				case Err(_): return;
			};
			pasteText(text, passControlV);
		}) catch (e:Dynamic) {}
	}

	function pasteText(text:String, passControlV:Bool):Void {
		if (closed || session.status != "running" || !canSendInput()) return;
		if (text.length == 0 && !passControlV) return;
		if (text.length > 0) {
			var sent = false;
			try {
				session.input(Bytes.ofString(text), true);
				sent = true;
			} catch (error:Dynamic) {
				recordInputError(error);
			}
			if (!sent) return;
			prepareInput();
			// session.input already flushed encoded paste bytes; poll once for immediate echo/events.
			deliverInput(session.pollEvents);
		} else {
			// No text (an image, say): pass ^V through so programs read the clipboard themselves.
			var sent = false;
			try {
				session.write(Bytes.ofString("\x16"));
				sent = true;
			} catch (error:Dynamic) {
				recordInputError(error);
			}
			if (!sent) return;
			prepareInput();
			deliverInput(session.pollEvents);
		}
		invalidate();
	}

	/** The scope's body: the rows as they are now. Reads only what invalidate() covers, plus what a root build changes. */
	function buildRows(context:BuildContext):ViewRoot {
		var highlight = focused ? context.theme.textSelection : context.theme.textSelectionInactive;
		if (selectionColor != highlight) { selectionColor = highlight; selectionPaintChanged = true; refreshRows(false); }
		var terminalTop = showControlNotice() ? controlBarHeight() + 4.0 : 4.0;
		var rows:Array<StackChild> = [];
		// Remote observers retain the sender's grid; build only rows intersecting our viewport.
		var visibleRows = resolvedHeight > 0 && (remoteBackend == null || remoteBackend.isSynchronized())
			? Std.int(Math.min(renderedRows.length, Math.max(0, Math.ceil((resolvedHeight - terminalTop - bottomInset()) / rowHeight))))
			: 0;
		if (gridBaseline <= 0.0) {
			var baselineProbe = TextLayout.create(fonts, "M", 64.0, gridTextStyle(), new ParagraphStyle(TextWrap.None));
			// A row is the line plus at least 2 px. Split that spare space above and below the text, so glyphs sit
			// in the middle of the cell their background and the cursor fill; whole pixels keep glyphs crisp.
			var spare = Math.max(0.0, rowHeight - baselineProbe.measure().height);
			gridBaseline = baselineProbe.caret(new haxeon.ui.TextLayout.TextPosition(0, 0)).y + Math.round(spare / 2.0);
			baselineProbe.dispose();
		}
		// Row display lists and glyphs are already retained. An extra raster target
		// per row adds offscreen rendering and compositing work during updates.
		for (row in 0...visibleRows) {
			var index = row;
			var rowStyle = new LayoutStyle();
			rowStyle.width = LayoutAxis.grow();
			rowStyle.height = LayoutAxis.fixed(rowHeight);
			var entry = renderedRows[index];
			var serial = entry.serial;
			// Follow row storage through scrolling so its encoded paint survives moves.
			// Storage IDs keep UI/style identities bounded as new lines arrive.
			var key = entry.paintKey;
			if (index == cursorRow && cursorMode != 1) key += '-cursor-$cursorColumn-$cursorMode-$focusGeneration';
			var view = new CanvasView('terminal-row-$serial', function(canvas:Canvas, geometry) {
				// Rows tile the grid without overlapping: nothing a row draws (cell
				// backgrounds, glyph ink taller than a cell, cursor) may reach another
				// row, whatever order the rows are composited in.
				canvas.save();
				canvas.clip(new Rect(0.0, 0.0, geometry.width, rowHeight));
				canvas.fillRectIfPositive(new Rect(0.0, 0.0, geometry.width, rowHeight), background);
				for (fill in renderedRows[index].fills) canvas.fillRectIfPositive(new Rect(8.0 + fill.start * cellWidth,
					0.0, (fill.end - fill.start) * cellWidth, rowHeight), fill.color);
				// A line's height and baseline follow the tallest font it uses, so a
				// fallback glyph (spinner, arrow, ellipsis) pushes the whole row's text
				// down past its cell, where the next row's background covers it. Put
				// every row on the grid baseline measured from the primary face.
				var layout = renderedRows[index].layout;
				canvas.drawText(layout, 8.0, gridBaseline - layout.caret(new haxeon.ui.TextLayout.TextPosition(0, 0)).y);
				if (index == cursorRow && cursorMode != 1) {
					var x = 8.0 + cursorColumn * cellWidth;
					if (focused)
						canvas.fillRectIfPositive(new Rect(x, rowHeight - 2.0, cellWidth, 2.0), palette.cursor);
					else {
						var width = cursorOutlineWidth * cellWidth;
						canvas.fillRectIfPositive(new Rect(x, 0.0, width, 1.0), cursorOutlineColor);
						canvas.fillRectIfPositive(new Rect(x, rowHeight - 1.0, width, 1.0), cursorOutlineColor);
						canvas.fillRectIfPositive(new Rect(x, 1.0, 1.0, rowHeight - 2.0), cursorOutlineColor);
						canvas.fillRectIfPositive(new Rect(x + width - 1.0, 1.0, 1.0, rowHeight - 2.0), cursorOutlineColor);
					}
				}
				canvas.restore();
			}, rowStyle, null, false, CachePolicy.None, key);
			rows.push(new StackChild('row-$serial', view, 0.0, index * rowHeight,
				0, LayoutAxis.grow(), LayoutAxis.fixed(rowHeight)));
		}
		var gridStyle = new LayoutStyle();
		gridStyle.width = LayoutAxis.grow();
		gridStyle.height = LayoutAxis.grow();
		if (pinchActive && pinchScale != 1.0) {
			gridStyle.transform = Transform2D.scale(pinchScale, pinchScale);
			gridStyle.transformOriginX = 0.0;
			gridStyle.transformOriginY = 0.0;
		}
		var layers:Array<StackChild> = [
			new StackChild("grid", new Stack("terminal-rows-grid", rows, gridStyle), 0.0, 0.0, 0, LayoutAxis.grow(), LayoutAxis.grow())
		];
		var tokens = context.theme.tokens;
		// Floating Jump-to-Bottom FAB whenever scrolled up in scrollback (rows scope only, zero requestFrame).
		if (!closed && session.emulator.scrollback(-1).current > 0) {
			var fabStyle = new LayoutStyle();
			fabStyle.width = LayoutAxis.fit(88.0);
			fabStyle.height = LayoutAxis.fixed(44.0);
			fabStyle.padding = new Insets(14.0, 0.0, 14.0, 0.0);
			fabStyle.radiusTopLeft = fabStyle.radiusTopRight = fabStyle.radiusBottomLeft = fabStyle.radiusBottomRight = 22.0;
			var fabLabel = new Text("\u2193 Latest", null, tokens.textOnAccent,
				new haxeon.ui.core.TextStyleOverride(null, 13, null, TextWrap.None, haxeon.ui.TextStyle.TextAlignment.Center, null, null, tokens.textOnAccent));
			var fab = new TouchKeyButton("\u2193 Latest", fabStyle, function() {
				stopFling();
				session.emulator.scrollback(0);
				refreshRows(false);
				invalidate();
			}, "terminal-jump-latest", false, fabLabel, "Jump to latest", false, null, ButtonVariant.Primary, true);
			var stopBubble = new RootModifier();
			stopBubble.on(UiEventKind.PointerDown, function(e) e.stopPropagation());
			var holderStyle = new LayoutStyle();
			holderStyle.width = LayoutAxis.stretch();
			holderStyle.height = LayoutAxis.stretch();
			holderStyle.childAlignX = haxeon.ui.LayoutStyle.LayoutAlignmentX.End;
			holderStyle.childDistribution = haxeon.ui.LayoutStyle.LayoutDistribution.End;
			holderStyle.padding = new Insets(0.0, 0.0, 12.0, 12.0);
			var passthrough = new RootModifier();
			passthrough.hitTestSelf = false;
			layers.push(new StackChild("jump-latest",
				passthrough.modify(new Column("terminal-jump-latest-holder", [new KeyedView("fab", stopBubble.modify(fab))], holderStyle)),
				0.0, 0.0, 5, LayoutAxis.grow(), LayoutAxis.grow()));
		}
		// Transient pinch-to-zoom HUD pill ("13 pt").
		if (pinchActive) {
			var pillStyle = new LayoutStyle();
			pillStyle.padding = new Insets(14.0, 8.0, 14.0, 8.0);
			pillStyle.background = Color.rgba(0.08, 0.09, 0.11, 0.88);
			pillStyle.radiusTopLeft = pillStyle.radiusTopRight = pillStyle.radiusBottomLeft = pillStyle.radiusBottomRight = 18.0;
			var hudLabel = new Text(pinchPreviewFontSize + " pt", pillStyle, Color.rgba(1.0, 1.0, 1.0, 1.0),
				new haxeon.ui.core.TextStyleOverride(null, 15, null, TextWrap.None, haxeon.ui.TextStyle.TextAlignment.Center, null, null, Color.rgba(1.0, 1.0, 1.0, 1.0)));
			var centerStyle = new LayoutStyle();
			centerStyle.width = LayoutAxis.stretch();
			centerStyle.height = LayoutAxis.stretch();
			centerStyle.childAlignX = haxeon.ui.LayoutStyle.LayoutAlignmentX.Center;
			centerStyle.childDistribution = haxeon.ui.LayoutStyle.LayoutDistribution.Center;
			var passthrough = new RootModifier();
			passthrough.hitTestSelf = false;
			layers.push(new StackChild("pinch-hud",
				passthrough.modify(new Column("terminal-pinch-hud", [new KeyedView("pill", hudLabel)], centerStyle)),
				0.0, 0.0, 8, LayoutAxis.grow(), LayoutAxis.grow()));
		}
		// Long-press touch selection action bar (Copy | Copy line | Expand | Cancel).
		if (touchSelectionActive && hasSelection) {
			function selButton(btnKey:String, btnLabel:String, primaryBtn:Bool, action:Void->Void):KeyedView {
				var st = new LayoutStyle();
				st.width = LayoutAxis.fit(56.0);
				st.height = LayoutAxis.fixed(44.0);
				st.padding = new Insets(12.0, 0.0, 12.0, 0.0);
				st.radiusTopLeft = st.radiusTopRight = st.radiusBottomLeft = st.radiusBottomRight = 8.0;
				var tc = primaryBtn ? tokens.textOnAccent : tokens.textPrimary;
				var lv = new Text(btnLabel, null, tc,
					new haxeon.ui.core.TextStyleOverride(null, 13, null, TextWrap.None, haxeon.ui.TextStyle.TextAlignment.Center, null, null, tc));
				return new KeyedView(btnKey, new TouchKeyButton(btnLabel, st, action, "terminal-sel-" + btnKey, false, lv, btnLabel,
					false, null, primaryBtn ? ButtonVariant.Primary : ButtonVariant.Secondary, true));
			}
			var barStyle = new LayoutStyle();
			barStyle.width = LayoutAxis.fit();
			barStyle.height = LayoutAxis.fixed(52.0);
			barStyle.padding = new Insets(6.0, 4.0, 6.0, 4.0);
			barStyle.childGap = 6.0;
			barStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
			barStyle.background = tokens.surfaceRaised;
			barStyle.radiusTopLeft = barStyle.radiusTopRight = barStyle.radiusBottomLeft = barStyle.radiusBottomRight = 12.0;
			var selBar = new Row("terminal-selection-bar", [
				selButton("copy", "Copy", true, function() { copySelection(context.clipboard); clearTouchSelection(); }),
				selButton("copy-line", "Copy line", false, function() copyTouchLine(context.clipboard)),
				selButton("expand", "Expand", false, expandTouchSelection),
				selButton("cancel", "Cancel", false, clearTouchSelection)
			], barStyle);
			var stopBubble = new RootModifier();
			stopBubble.on(UiEventKind.PointerDown, function(e) e.stopPropagation());
			var holderStyle = new LayoutStyle();
			holderStyle.width = LayoutAxis.stretch();
			holderStyle.height = LayoutAxis.stretch();
			holderStyle.childAlignX = haxeon.ui.LayoutStyle.LayoutAlignmentX.Center;
			holderStyle.childDistribution = haxeon.ui.LayoutStyle.LayoutDistribution.Start;
			holderStyle.padding = new Insets(8.0, 8.0, 8.0, 0.0);
			var passthrough = new RootModifier();
			passthrough.hitTestSelf = false;
			layers.push(new StackChild("selection-bar",
				passthrough.modify(new Column("terminal-selection-bar-holder", [new KeyedView("bar", stopBubble.modify(selBar))], holderStyle)),
				0.0, 0.0, 10, LayoutAxis.grow(), LayoutAxis.grow()));
		}
		var fill = new LayoutStyle();
		fill.width = LayoutAxis.grow();
		fill.height = LayoutAxis.grow();
		// The IME caret follows the cursor, which moves with the rows alone.
		var caret = new RootModifier();
		caret.onResolved(function(_) {
			var sync = textInputSync;
			if (sync != null) sync();
		});
		return context.build(new Stack("terminal-rows", layers, fill), caret);
	}

	/**
		The rows' scope, described again by each root build with a new body function, so the scope runs again with the
		root build: haxeon main keeps the body of a scope described again with equal inputs (29980765e), and the rows read
		what a root build changes without tracking it (focus, size, control strip). Between root builds `invalidate` runs
		the scope alone.
	**/
	function rowsScope():TrackedScope {
		var body = rowsBody, changes = this.changes;
		return new TrackedScope("terminal-rows-scope", function():View {
			// The read is the subscription: invalidate() runs this scope again.
			changes.value;
			return body;
		});
	}

	/**
		The pane's frame, its control strip and touch keys, and its input handlers: built by the enclosing build. The rows
		are a scope inside it (see `rowsScope`); everything else changes through `requestFrame()`.
	**/
	public function body(context:BuildContext):ViewRoot {
		// Resize before creating row painters; painting must not invalidate this frame.
		resizeToViewport(resolvedWidth, resolvedHeight);
		var fill = new LayoutStyle();
		fill.width = LayoutAxis.grow();
		fill.height = LayoutAxis.grow();
		fill.background = background;
		var terminalNode:Null<RenderNode> = null;
		var columnItems:Array<KeyedView> = [];
		var barHeight = controlBarHeight();
		if (showControlNotice()) {
			var controlStyle = new LayoutStyle();
			controlStyle.width = LayoutAxis.stretch();
			controlStyle.height = LayoutAxis.fixed(barHeight);
			controlStyle.direction = haxeon.ui.LayoutStyle.LayoutDirection.LeftToRight;
			controlStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
			controlStyle.childGap = 8;
			controlStyle.padding = new haxeon.ui.Insets(8, 2, 8, 2);
			controlStyle.background = Color.rgba(palette.cursor.red, palette.cursor.green, palette.cursor.blue, 0.12);
			var status = new haxeon.ui.widgets.text.MiddleEllipsisText("terminal-control-status",controlStatusText,false,
				haxeon.ui.core.TextStyleOverride.text(ExosuitPalette.WORKBENCH_TEXT_SIZE));
			var hint = new haxeon.ui.widgets.overlays.Tooltip("terminal-control-status-tip",status,
				new haxeon.ui.widgets.text.Text(controlStatusText), placement: haxeon.ui.widgets.overlays.Tooltip.TooltipPlacement.Below,
				fillAnchor: true, showWhen: function() return status.truncated);
			var controls:Array<KeyedView> = [new KeyedView("status",hint)];
			if (controlActionText.length > 0) {
				var buttonStyle = new LayoutStyle();
				buttonStyle.height = LayoutAxis.fixed(touchKeys ? 44.0 : CONTROL_BAR_HEIGHT - 2);
				buttonStyle.padding = new haxeon.ui.Insets(touchKeys ? 12 : 8, 0, touchKeys ? 12 : 8, 0);
				var action = new haxeon.ui.widgets.controls.Button(controlActionText == "Restart Terminal" ? (remoteBackend.resumesConversation() ? "Resume" : "Restart") : controlActionText,buttonStyle,function() {
					remoteBackend.activateControl();syncControlLayout();
					// A focus request is applied by a full build only.
					if (terminalNode != null) context.requestFocusAfterLayout(terminalNode.id);
					requestFrame();
				},"terminal-control-action",null,haxeon.ui.widgets.controls.Button.ButtonVariant.Secondary,null,null,null,null,null,null,null,null,null,controlActionText);
				controls.push(new KeyedView("action",action));
				if (controlDeclineText.length > 0) {
					var decline = new haxeon.ui.widgets.controls.Button(controlDeclineText,buttonStyle,function() {
						remoteBackend.declineControl();syncControlLayout();requestFrame();
					},"terminal-control-decline",null,haxeon.ui.widgets.controls.Button.ButtonVariant.Secondary,null,null,null,null,null,null,null,null,null,controlDeclineText);
					controls.push(new KeyedView("decline",decline));
				}
			}
			columnItems.push(new KeyedView("control-strip", new haxeon.ui.widgets.layout.Row("terminal-control-strip",controls,controlStyle)));
		}
		var rowsAreaStyle = new LayoutStyle();
		rowsAreaStyle.width = LayoutAxis.grow();
		rowsAreaStyle.height = LayoutAxis.grow();
		var backdrop = new CanvasView("terminal-backdrop", function(canvas:Canvas, geometry) {
			canvas.fillRectIfPositive(new Rect(0.0, 0.0, geometry.width, geometry.height), background);
		}, rowsAreaStyle, "Terminal", true);
		var rowsStack = new Stack("terminal-rows-area", [
			new StackChild("background", backdrop, 0.0, 0.0, 0, LayoutAxis.grow(), LayoutAxis.grow()),
			new StackChild("rows", rowsScope(), 0.0, 4.0, 1, LayoutAxis.grow(), LayoutAxis.grow())
		], rowsAreaStyle);
		columnItems.push(new KeyedView("rows-area", rowsStack));
		var terminalTop = showControlNotice() ? barHeight + 4.0 : 4.0;
		pasteContext = context;
		if (touchKeys) {
			columnItems.push(new KeyedView("touch-keys", touchKeysScope()));
		}
		// The pane's own root, around its column: the focus target, which carries the shortcut filter and the input
		// handlers (a Column's root is the Column's to change).
		var node = context.createNode(context.rootId("terminal-pane-root"), haxeon.ui.LayoutNode.LayoutVisualKind.Box, fill);
		node.add(new Column("terminal-pane", columnItems, fill).build(context));
		terminalNode = node;
		paneNode = node;
		var filter = commandFilter;
		node.commandShortcutFilter = filter != null ? filter : function(id) return TerminalShortcutPolicy.allows(id);
		// A terminal is an input stream, not an editable copy of its screen. publishCaret publishes an empty
		// surrounding document, so IME edits cannot target the last editor, with the cursor cell as the IME caret.
		var syncTextInput = function() {
			if (!focused) return;
			var bounds = node.globalBounds();
			context.textInput.publishCaret(node.id,
				new Rect(bounds.x + 8 + Math.max(0, cursorColumn) * cellWidth,
					bounds.y + terminalTop + Math.max(0, cursorRow) * rowHeight,
					cellWidth, rowHeight));
		};
		textInputSync = syncTextInput;
		node.onResolved(function(_) {
			selectionDrag.layoutResolved();
			// A pane built this frame is not focusable until the frame is published: requestFocus from here is refused
			// then, so the pane asks once for focus after layout, which the publish applies (and dispatches Focus outside
			// the build, where its handlers may write tracked state).
			if (!focusRequested) { focusRequested = true; context.requestFocusAfterLayout(node.id); }
			syncTextInput();
			var bounds = node.globalBounds();
			if (bounds.width != resolvedWidth || bounds.height != resolvedHeight) {
				resolvedWidth = bounds.width;
				resolvedHeight = bounds.height;
				// The new size is applied by this build (resizeToViewport) and the rows count by the scope it mounts.
				requestFrame();
			}
		});
		node.focusable = true;
		selectionDrag.configureAdapter(context.animations, function() return !closed && selectionPointer >= 0,
			function() return node.resolved, function(x, y) {
				var point = node.globalToLocal(new haxeon.ui.Point(x, y));
				updateSelectionAt(point.x, point.y);
			}, function(delta) {
				selectionScroll += delta / rowHeight;
				var lines = Std.int(selectionScroll);
				if (lines == 0) return true;
				selectionScroll -= lines;
				var before = session.emulator.scrollback(-1).current;
				var after = session.emulator.scrollback(Std.int(Math.max(0, before - lines))).current;
				if (before == after) return false;
				selectionMoved = true; refreshRows(false); invalidate(); return true;
			});
		node.on(UiEventKind.PointerDown, function(event) {
			if (closed) return;
			if (showControlNotice() && event.localY >= 0 && event.localY < controlBarHeight()) return;
			if (bottomInset() > 0 && event.localY >= resolvedHeight - bottomInset()) return;
			if (isTouch(event)) {
				var wasFlinging = flingAnimation.active;
				if (wasFlinging) stopFling();
				cancelLongPress();
				activeTouches.set(event.pointerId, {x: event.x, y: event.y});
				var touchCount = 0;
				var p1:Null<{x:Float, y:Float}> = null;
				var p2:Null<{x:Float, y:Float}> = null;
				for (pt in activeTouches) {
					touchCount++;
					if (p1 == null) p1 = pt; else if (p2 == null) p2 = pt;
				}
				if (touchCount >= 2 && p1 != null && p2 != null) {
					// Transition to 2-finger pinch-to-zoom.
					touchActive = false;
					touchMoved = false;
					touchStoppedFling = false;
					var dx = p2.x - p1.x, dy = p2.y - p1.y;
					var dist = Math.sqrt(dx * dx + dy * dy);
					if (dist >= 10.0) {
						pinchActive = true;
						pinchStartDist = dist;
						pinchStartFontSize = fontSize;
						pinchScale = 1.0;
						pinchPreviewFontSize = Math.round(fontSize);
						invalidate();
					}
					event.capturePointer();
					event.preventDefault();
					return;
				}
				if (!touchActive && !pinchActive) {
					touchActive = true;
					touchPointer = event.pointerId;
					touchStartX = event.x;
					touchStartY = touchLastY = event.y;
					touchRemainder = 0.0;
					touchMoved = false;
					touchStoppedFling = wasFlinging;
					longPressLocalX = event.localX;
					longPressLocalY = event.localY;
					longPressTriggered = false;
					touchVelocity.reset();
					touchVelocity.add(PlatformClock.now(), event.x, event.y);
					if (!wasFlinging) {
						longPressAnimation.start(LONG_PRESS_SECONDS);
						longPressHandle = context.animations.track(longPressAnimation);
					}
					event.capturePointer();
				}
				event.preventDefault();
				return;
			}
			context.requestFocus(node.id);
			// A read-only pane cannot report the mouse, so a drag selects locally even when the program tracks it.
			if (event.modifiers.contains(UiModifier.Shift) || session.emulator.mouseMode() == 0 || !canSendInput()) {
				if (event.button != 0 || selectionPointer >= 0) return;
				selectionCopiesOnRelease = session.emulator.mouseMode() != 0 && !event.modifiers.contains(UiModifier.Shift);
				var cell = pointerCell(event);
				selectionPointer = event.pointerId;
				selectionColumn = cell.column;
				selectionRow = cell.row;
				selectionScroll = 0;
				// With mouse tracking Shift means "select locally"; outside a TUI it extends the anchor.
				var extend = event.modifiers.contains(UiModifier.Shift) && session.emulator.mouseMode() == 0 && hasSelection;
				if (extend) selectionGesture.cancel();
				// Row identity plus shared pixel slop tolerates clicks straddling a cell edge.
				var clicks = extend ? 1 : selectionGesture.register(haxe.Int64.toStr(session.emulator.rowId(cell.row)),
					context.gestures.timeSeconds(), event.x, event.y);
				selectionGesture.granularity = clicks;
				selectionMoved = clicks > 1 || extend;
				if (extend) session.emulator.selectionExtend(cell.column, cell.row);
				else if (clicks == 2) session.emulator.selectionWord(cell.column, cell.row);
				else if (clicks == 3) session.emulator.selectionLine(cell.column, cell.row);
				else session.emulator.selectionStart(cell.column, cell.row);
				hasSelection = true;
				refreshRows(false);
				invalidate();
				event.capturePointer();
				event.preventDefault();
				event.stopPropagation();
				return;
			}
			var button = switch event.button {
				case 0: 0;
				case 1: 2;
				case 2: 1;
				default: -1;
			};
			if (button < 0 || mouseButton >= 0) return;
			if (button == 0) {
				selectionGesture.cancel();
				clearSelection();
			}
			if (reportMouse(event, button, 1)) {
				mouseButton = button;
				mousePointer = event.pointerId;
				event.capturePointer();
			}
		});
		node.on(UiEventKind.PointerMove, function(event) {
			if (isTouch(event) && activeTouches.exists(event.pointerId)) {
				activeTouches.set(event.pointerId, {x: event.x, y: event.y});
			}
			if (pinchActive) {
				if (closed) return;
				var p1:Null<{x:Float, y:Float}> = null;
				var p2:Null<{x:Float, y:Float}> = null;
				for (pt in activeTouches) {
					if (p1 == null) p1 = pt; else if (p2 == null) { p2 = pt; break; }
				}
				if (p1 != null && p2 != null && pinchStartDist >= 10.0) {
					var dx = p2.x - p1.x, dy = p2.y - p1.y;
					var dist = Math.sqrt(dx * dx + dy * dy);
					var target = Math.max(MIN_PINCH_FONT_SIZE, Math.min(MAX_PINCH_FONT_SIZE, pinchStartFontSize * (dist / pinchStartDist)));
					pinchScale = target / pinchStartFontSize;
					pinchPreviewFontSize = Math.round(target);
					invalidate();
				}
				event.preventDefault();
				return;
			}
			if (touchActive) {
				if (event.pointerId != touchPointer || closed) return;
				if (longPressTriggered) {
					updateSelectionAt(event.localX, event.localY);
					event.preventDefault();
					return;
				}
				var dx = event.x - touchStartX;
				var dy = event.y - touchStartY;
				if (!touchMoved && (dx * dx + dy * dy) >= TOUCH_SLOP * TOUCH_SLOP) {
					touchMoved = true;
					cancelLongPress();
				}
				touchVelocity.add(PlatformClock.now(), event.x, event.y);
				if (touchMoved) {
					touchRemainder += event.y - touchLastY;
					var lines = Std.int(touchRemainder / rowHeight);
					if (lines != 0) {
						touchRemainder -= lines * rowHeight;
						touchScroll(lines, event);
					}
				}
				touchLastY = event.y;
				event.preventDefault();
				return;
			}
			if (selectionPointer >= 0) {
				if (event.pointerId != selectionPointer || closed) return;
				selectionGesture.cancelIfMoved(event.x, event.y);
				updateSelection(event);
				selectionDrag.update(event.x, event.y);
				return;
			}
			if (mouseButton >= 0 && event.pointerId != mousePointer) return;
			if (event.modifiers.contains(UiModifier.Shift) && mouseButton < 0) return;
			if (!closed && session.emulator.mouseMode() != 0)
				reportMouse(event, mouseButton >= 0 ? mouseButton + 32 : 0, 4);
		});
		var releaseMouse = function(event:UiEvent) {
			if (activeTouches.exists(event.pointerId)) activeTouches.remove(event.pointerId);
			if (pinchActive) {
				var remaining = 0;
				for (_ in activeTouches) remaining++;
				if (remaining < 2) {
					pinchActive = false;
					var committed:Float = Math.max(MIN_PINCH_FONT_SIZE, Math.min(MAX_PINCH_FONT_SIZE, Math.round(pinchStartFontSize * pinchScale)));
					pinchScale = 1.0;
					if (!closed && committed != fontSize) {
						palette.fontSize = committed;
						updateFontSize();
						resizeToViewport(resolvedWidth, resolvedHeight);
					}
					invalidate();
				}
				event.releasePointer();
				event.preventDefault();
				return;
			}
			if (touchActive && touchPointer == event.pointerId) {
				cancelLongPress();
				var wasMoved = touchMoved;
				var wasLongPress = longPressTriggered;
				var stoppedFling = touchStoppedFling;
				var isUp = event.kind == UiEventKind.PointerUp;
				touchActive = false;
				touchMoved = false;
				longPressTriggered = false;
				touchStoppedFling = false;
				event.releasePointer();
				event.preventDefault();
				if (wasLongPress) return;
				if (wasMoved && isUp && !closed && session.emulator.mouseMode() == 0) {
					var now = PlatformClock.now();
					touchVelocity.add(now, event.x, event.y);
					touchVelocity.compute(now);
					if (Math.abs(touchVelocity.velocityY) >= TerminalFlingAnimation.MIN_VELOCITY) {
						flingAnimation.start(touchVelocity.velocityY);
						flingHandle = context.animations.track(flingAnimation);
					}
					return;
				}
				if (!wasMoved && isUp) {
					if (touchSelectionActive) {
						clearTouchSelection();
						return;
					}
					// Tapping to stop an active fling must not pop the keyboard.
					if (!stoppedFling) {
						context.requestFocus(node.id);
						context.textInput.activate(node.id);
					}
				}
				return;
			}
			if (selectionPointer == event.pointerId) {
				if (!closed && event.kind != UiEventKind.PointerCancel) updateSelection(event);
				selectionDrag.stop();
				if (event.kind == UiEventKind.PointerCancel) selectionGesture.cancel();
				else selectionGesture.complete(event.x, event.y);
				selectionPointer = -1;
				if (!selectionMoved) clearSelection();
				else if (selectionCopiesOnRelease) {
					var selected = session.emulator.selectionText();
					if (selected != null && selected.length > 0) context.clipboard.writeText(selected);
				}
				selectionCopiesOnRelease = false;
				event.releasePointer();
				event.preventDefault();
				event.stopPropagation();
				return;
			}
			if (mouseButton < 0 || event.pointerId != mousePointer) return;
			if (!closed) reportMouse(event, mouseButton, 2);
			mouseButton = -1;
			mousePointer = -1;
			event.releasePointer();
		};
		node.on(UiEventKind.PointerUp, releaseMouse);
		node.on(UiEventKind.PointerCancel, releaseMouse);
		node.on(UiEventKind.TextInput, function(event:UiEvent) {
			if (event.target != node.id) return;
			if (event.text != null && event.text.length > 0) {
				if (!canSendInput()) { event.preventDefault(); return; }
				suppressedCommit = null;
				prepareInput();
				sendTyped(event.text);
				event.preventDefault();
			}
		});
		node.on(UiEventKind.TextEdit, function(event:UiEvent) {
			var edit:TextEdit = cast event.data;
			if (edit != null) {
				if (edit.action == TextEditAction.Compose) {
					composingText = edit.text == null ? "" : edit.text;
					suppressedCommit = null;
				} else if (edit.action == TextEditAction.FinishComposition) {
					if (composingText.length > 0 && canSendInput()) {
						var pending = composingText;
						composingText = "";
						suppressedCommit = null;
						prepareInput();
						sendTyped(pending);
						sendInput();
					} else {
						composingText = "";
					}
				} else if (edit.action == TextEditAction.Commit) {
					composingText = "";
					if (edit.text != null && edit.text.length > 0) {
						if (suppressedCommit != null && suppressedCommit == edit.text) {
							suppressedCommit = null;
						} else if (canSendInput()) {
							suppressedCommit = null;
							prepareInput();
							sendTyped(edit.text);
						}
					}
				} else if (edit.action == TextEditAction.Delete) {
					composingText = "";
					suppressedCommit = null;
					if (canSendInput()) {
						var count = edit.replaceEnd - edit.replaceStart;
						if (count < 1) count = 1;
						if (count > 64) count = 64;
						prepareInput();
						var del = Bytes.alloc(count);
						for (i in 0...count) del.set(i, 0x7f);
						writeInput(del);
						sendInput();
					}
				}
			}
			event.preventDefault();
		});
		node.on(UiEventKind.KeyDown, function(event) {
			if (event.target != node.id) return;
			if (event.key == UiKey.C &&
				(event.modifiers & (UiModifier.Control | UiModifier.Shift)) ==
				(UiModifier.Control | UiModifier.Shift)) {
				var selected = session.emulator.selectionText();
				if (selected != null && selected.length > 0) context.clipboard.writeText(selected);
				event.preventDefault();
				return;
			}
			var chord = event.modifiers & (UiModifier.Control | UiModifier.Shift | UiModifier.Alt | UiModifier.Super);
			// A terminal that takes no input (ended, read only) has no use for ^C: copy instead.
			if (event.key == UiKey.C && chord == UiModifier.Control && (!canSendInput() || session.status != "running")) {
				copySelection(context.clipboard);
				event.preventDefault();
				return;
			}
			// Ctrl+Shift+V always pastes. On Windows plain Ctrl+V pastes too, as in Windows
			// Terminal; Win+V clipboard history also lands here as an injected Ctrl+V.
			var controlV = event.key == UiKey.V && chord == UiModifier.Control && Sys.systemName() == "Windows";
			var paste = event.key == UiKey.V &&
				(controlV || chord == (UiModifier.Control | UiModifier.Shift));
			if (paste) {
				event.preventDefault();
				pasteFromClipboard(context.clipboard, controlV);
			} else handleKey(event);
		});
		node.on(UiEventKind.KeyRepeat, function(event) { if (event.target == node.id) handleKey(event); });
		node.on(UiEventKind.Focus, function(_) {
			setFocused(true);
			context.textInput.activate(node.id);
			syncTextInput();
		});
		var blur = function(_:UiEvent):Void {
			composingText = "";
			suppressedCommit = null;
			setFocused(false);
			context.textInput.deactivate(node.id);
		};
		node.on(UiEventKind.Blur, blur);
		node.on(UiEventKind.FocusLost, blur);
		node.on(UiEventKind.Scroll, function(event:UiEvent) {
			if (event.deltaY == 0 || closed) return;
			if (!event.modifiers.contains(UiModifier.Shift)) {
				var button = event.deltaY < 0 ? 64 : 65;
				if (reportMouse(event, button, 1)) return;
			}
			var current = session.emulator.scrollback(-1).current;
			var step = Std.int(Math.round(event.deltaY / rowHeight * 3.0));
			if (step == 0) step = event.deltaY > 0 ? 1 : -1;
			session.emulator.scrollback(current + step);
			refreshRows(false);
			invalidate();
			event.preventDefault();
		});
		return node;
	}

	function pointerCell(event:UiEvent):{column:Int, row:Int} return cellAt(event.localX, event.localY);

	function cellAt(x:Float, y:Float):{column:Int, row:Int} {
		var column = Std.int(Math.floor((x - 8.0) / cellWidth));
		var top = showControlNotice() ? controlBarHeight() + 4.0 : 4.0;
		var row = Std.int(Math.floor((y - top) / rowHeight));
		column = Std.int(Math.max(0, Math.min(session.emulator.columns() - 1, column)));
		row = Std.int(Math.max(0, Math.min(session.emulator.rows() - 1, row)));
		return {column: column, row: row};
	}

	function prepareInput():Void {
		selectionGesture.cancel();
		clearSelection();
		if (session.emulator.scrollback(-1).current == 0) return;
		session.emulator.scrollback(0);
		refreshRows(false);
		invalidate();
	}

	function clearSelection():Void {
		if (!hasSelection || closed) return;
		session.emulator.selectionClear();
		hasSelection = false;
		refreshRows(false);
		invalidate();
	}

	function updateSelection(event:UiEvent):Void {
		updateSelectionAt(event.localX, event.localY);
		event.preventDefault();
		event.stopPropagation();
	}

	function updateSelectionAt(x:Float, y:Float):Void {
		var cell = cellAt(x, y);
		if (cell.column != selectionColumn || cell.row != selectionRow) selectionMoved = true;
		session.emulator.selectionTarget(cell.column, cell.row);
		refreshRows(false);
		invalidate();
	}

	/**
		A terminal's failure surfaces once, from poll(), where TerminalTabs shows it. Input runs in event handlers
		and clipboard callbacks, where an exception ends the window, so the failure waits there for the next poll.
	**/
	var inputFailure:Null<Dynamic> = null;
	/** Optional immediate callback for non-fatal input notices (e.g. a refused >1 MiB paste). */
	public var onNotice:Null<String->Void> = null;
	/** Pending non-fatal input notice when `onNotice` is not set, drained by the host on poll. */
	var inputNotice:Null<String> = null;

	/** Returns and clears any pending non-fatal input notice (such as an oversized paste refusal). */
	public function takeInputNotice():Null<String> {
		var notice = inputNotice;
		inputNotice = null;
		return notice;
	}

	function recordInputError(error:Dynamic):Void {
		if (isNonFatalInputRefusal(error)) {
			reportInputNotice(inputRefusal(error));
		} else if (inputFailure == null) {
			inputFailure = error;
		}
	}

	function reportInputNotice(message:String):Void {
		var notify = onNotice;
		if (notify != null) notify(message);
		else if (inputNotice == null) inputNotice = message;
		requestFrame();
	}

	function sendInput():Void
		deliverInput(function() {
			session.flushInput();
			session.pollEvents();
		});

	function writeInput(bytes:Bytes):Void
		deliverInput(() -> session.write(bytes));

	function deliverInput(send:() -> Void):Void {
		try send() catch (error:Dynamic) recordInputError(error);
	}

	/** UIKit button/modifier values differ from the terminal wire protocol. */
	function reportMouse(event:UiEvent, button:Int, kind:Int):Bool {
		if (!canSendInput()) return false;
		var cell = pointerCell(event);
		var modifiers = 0;
		if (event.modifiers.contains(UiModifier.Shift)) modifiers |= 4;
		if (event.modifiers.contains(UiModifier.Alt)) modifiers |= 8;
		if (event.modifiers.contains(UiModifier.Control)) modifiers |= 16;
		if (!session.emulator.mouse(cell.column, cell.row, button, kind, modifiers)) return false;
		sendInput();
		event.preventDefault();
		event.stopPropagation();
		invalidate();
		return true;
	}

	/** UiModifier bits as the terminal emulator wants them: Shift 1, Control 4, Alt 8, Super 16. */
	static function terminalModifiers(modifiers:UiModifier):Int
		return (modifiers.contains(UiModifier.Shift) ? 1 : 0) | (modifiers.contains(UiModifier.Control) ? 4 : 0)
			| (modifiers.contains(UiModifier.Alt) ? 8 : 0) | (modifiers.contains(UiModifier.Super) ? 16 : 0);

	/**
		Bytes for a cursor, editing or function key, as xterm sends them, or null for any other key. With Shift, Alt or
		Control held the key carries a parameter, 1 + Shift 1 + Alt 2 + Control 4: arrows, Home, End and F1-F4 become
		`ESC [ 1 ; <m> <final>`, the others `ESC [ <n> ; <m> ~`. Programs read Ctrl+Left and Ctrl+Right as word jumps
		from this.
	**/
	static function encodeKey(key:UiKey, modifiers:UiModifier):Null<String> {
		var parameter = 1 + (modifiers.contains(UiModifier.Shift) ? 1 : 0) + (modifiers.contains(UiModifier.Alt) ? 2 : 0)
			+ (modifiers.contains(UiModifier.Control) ? 4 : 0);
		var letter = switch key {
			case UiKey.Up: "A";
			case UiKey.Down: "B";
			case UiKey.Right: "C";
			case UiKey.Left: "D";
			case UiKey.Home: "H";
			case UiKey.End: "F";
			case UiKey.F1: "P";
			case UiKey.F2: "Q";
			case UiKey.F3: "R";
			case UiKey.F4: "S";
			default: null;
		};
		if (letter != null) {
			if (parameter > 1) return "\x1b[1;" + parameter + letter;
			var function1To4 = key == UiKey.F1 || key == UiKey.F2 || key == UiKey.F3 || key == UiKey.F4;
			return function1To4 ? "\x1bO" + letter : "\x1b[" + letter;
		}
		var number = switch key {
			case UiKey.Insert: 2;
			case UiKey.Delete: 3;
			case UiKey.PageUp: 5;
			case UiKey.PageDown: 6;
			case UiKey.F5: 15;
			case UiKey.F6: 17;
			case UiKey.F7: 18;
			case UiKey.F8: 19;
			case UiKey.F9: 20;
			case UiKey.F10: 21;
			case UiKey.F11: 23;
			case UiKey.F12: 24;
			default: 0;
		};
		if (number == 0) return null;
		return "\x1b[" + number + (parameter > 1 ? ";" + parameter : "") + "~";
	}

	/** A to Z, which NativeKit numbers as their capital letters. */
	static inline function isLetter(key:UiKey):Bool
		return key.rawValue >= UiKey.A.rawValue && key.rawValue <= UiKey.Z.rawValue;

	function handleKey(event:UiEvent):Void {
		suppressedCommit = null;
		if (!canSendInput()) { event.preventDefault(); return; }
		// Ctrl+Backspace deletes a word. Plain Backspace is DEL (0x7f), so it must differ: as Windows Terminal does, a
		// Win32 key record with Ctrl held while ConPTY asked for those (DECSET 9001), else BS (0x08), as xterm sends it.
		if (event.key == UiKey.Backspace
				&& (event.modifiers & (UiModifier.Control | UiModifier.Shift | UiModifier.Alt | UiModifier.Super)) == UiModifier.Control) {
			prepareInput();
			// ESC [ Vk ; Sc ; Uc ; Kd ; Cs ; Rc _ : VK_BACK, scan code 14, char 0x7f, down then up, LEFT_CTRL_PRESSED.
			writeInput(Bytes.ofString(session.emulator.win32InputMode() ? "\x1b[8;14;127;1;8;1_\x1b[8;14;127;0;8;1_" : "\x08"));
			event.preventDefault();
			return;
		}
		// Escape under DECSET 9001 goes as a Win32 key record, as Windows Terminal sends it. A bare ESC byte can be
		// held as the start of a sequence, and a kitty CSI 27 u (when the program asked for disambiguated keys) is
		// not input ConPTY parses; either way the program, e.g. a Claude Code dialog, never saw Escape. Num Lock and
		// Caps Lock arrive as modifiers too, so only Ctrl, Shift, Alt and Super make it a different key.
		if (event.key == UiKey.Escape && (event.modifiers & (UiModifier.Control | UiModifier.Shift | UiModifier.Alt | UiModifier.Super)).isEmpty()
				&& session.emulator.win32InputMode()) {
			prepareInput();
			// VK_ESCAPE, scan code 1, char 0x1b, down then up, no modifiers.
			writeInput(Bytes.ofString("\x1b[27;1;27;1;0;1_\x1b[27;1;27;0;0;1_"));
			event.preventDefault();
			return;
		}
		if ((event.key == UiKey.V || event.key == UiKey.C) &&
			(event.modifiers & (UiModifier.Control | UiModifier.Shift)) ==
			(UiModifier.Control | UiModifier.Shift)) {
			event.preventDefault();
			return;
		}
		var name = switch event.key {
			case UiKey.Enter: "enter";
			case UiKey.Backspace: "backspace";
			case UiKey.Tab: "tab";
			case UiKey.Escape: "escape";
			case UiKey.Up: "up";
			case UiKey.Down: "down";
			case UiKey.Left: "left";
			case UiKey.Right: "right";
			case UiKey.Home: "home";
			case UiKey.End: "end";
			case UiKey.PageUp: "pageup";
			case UiKey.PageDown: "pagedown";
			case UiKey.Delete: "delete";
			default: null;
		};
		if (name != null) prepareInput();
		if (name != null && session.emulator.key(name, terminalModifiers(event.modifiers))) {
			sendInput();
			event.preventDefault();
			return;
		}
		var bytes = switch event.key {
			case UiKey.Enter: "\r";
			case UiKey.Backspace: "\x7f";
			case UiKey.Tab: "\t";
			case UiKey.Escape: "\x1b";
			default: encodeKey(event.key, event.modifiers);
		};
		if (bytes == null && event.modifiers.contains(UiModifier.Control)) {
			if (isLetter(event.key))
				bytes = String.fromCharCode(event.key.rawValue - UiKey.A.rawValue + 1);
			else {
				var mapped = switch (event.key.rawValue) {
					case 32, 50: 0;   // Ctrl+Space / Ctrl+2 -> NUL
					case 91: 27;      // Ctrl+[ -> ESC
					case 92: 28;      // Ctrl+\ -> FS
					case 93: 29;      // Ctrl+] -> GS
					case 54: 30;      // Ctrl+6 / Ctrl+^ -> RS
					case 45, 47: 31;  // Ctrl+- / Ctrl+_ / Ctrl+/ -> US
					default: -1;
				};
				if (mapped >= 0) bytes = String.fromCharCode(mapped);
			}
		}
		// Alt+letter is Meta: ESC, then the letter, as xterm sends it (Alt+V pastes an image in Claude Code,
		// Alt+B/F move by word). Not with Ctrl (AltGr types characters on some layouts), and not on macOS,
		// where Option types characters.
		if (bytes == null && (event.modifiers & (UiModifier.Alt | UiModifier.Control | UiModifier.Super)) == UiModifier.Alt
			&& isLetter(event.key) && Sys.systemName() != "Mac")
			bytes = "\x1b" + String.fromCharCode((event.modifiers.contains(UiModifier.Shift) ? 65 : 97) + event.key.rawValue - UiKey.A.rawValue);
		if (bytes != null) {
			prepareInput();
			writeInput(Bytes.ofString(bytes));
			event.preventDefault();
		}
	}

	function resizeToViewport(width:Float, height:Float):Void {
		var topInset = (showControlNotice() ? controlBarHeight() + 8.0 : 8.0) + bottomInset();
		if (closed || width < 16.0 + cellWidth || height < topInset + rowHeight) return;
		if (width == viewportWidth && height == viewportHeight) return;
		viewportWidth = width;
		viewportHeight = height;
		var columns = Std.int(Math.max(1.0, Math.min(512.0, Math.floor((width - 16.0) / cellWidth))));
		var rows = Std.int(Math.max(1.0, Math.min(256.0, Math.floor((height - topInset) / rowHeight))));
		// Desired geometry also seeds OPEN and is retained while observing another controller.
		if (remoteBackend == null && columns == session.emulator.columns() && rows == session.emulator.rows()) return;
		session.resize(columns, rows);
		if (remoteBackend == null) {
			// Consume the local backend's ordered geometry event before rebuilding row painters.
			// A geometry-only change must not wait for the background output poll.
			session.pollEvents();
			// Re-render all rows now; waiting for PTY output leaves stale/missing rows while dragging. The build that
			// called this paints them; poll(), the other caller, invalidates the pane itself.
			refreshRows(true);
		}
	}

	/**
		Input before a remote terminal attaches is queued; a failed one keeps what is typed on screen as not sent and
		never sends it (Workbench design Q11).
	**/
	function canSendInput():Bool
		return !closed && (remoteBackend == null || remoteBackend.isAvailable() && (!remoteBackend.isAttached() || remoteBackend.canControl())
			|| remoteBackend.keepsUnsentInput());

	/** The selected text, or null when nothing is selected. */
	public function selectedText():Null<String> {
		if (closed) return null;
		var selected = session.emulator.selectionText();
		return selected == null || selected.length == 0 ? null : selected;
	}

	/** Copies the selection to the clipboard; false when nothing is selected. */
	public function copySelection(clipboard:haxeon.ui.core.ClipboardService):Bool {
		var selected = selectedText();
		if (selected == null) return false;
		clipboard.writeText(selected);
		return true;
	}

	public function close():Void {
		if (closed) return;
		if (remoteBackend != null) remoteBackend.onControlChanged = null;
		stopFling();
		cancelLongPress();
		selectionDrag.dispose();
		closed = true;
		inputFailure = null;
		inputNotice = null;
		for (row in renderedRows) row.layout.dispose();
		renderedRows.truncate(0);
		session.close();
	}
}

/** The body a TerminalPane's scope runs: its rows, read under the scope's tracking. */
@:access(ui.TerminalPane)
private class TerminalRowsBody implements View {
	final pane:TerminalPane;

	public function new(pane:TerminalPane)
		this.pane = pane;

	public function body(context:BuildContext):ViewRoot
		return pane.buildRows(context);
}

/** The body of the touch-keys TrackedScope: toggling Ctrl/Alt/⋯ rebuilds only the bar. */
@:access(ui.TerminalPane)
private class TerminalTouchKeysBody implements View {
	final pane:TerminalPane;

	public function new(pane:TerminalPane)
		this.pane = pane;

	public function body(context:BuildContext):ViewRoot
		return pane.buildTouchKeys(context);
}

/** Inertial touch-scroll fling animation matching Haxeon's ScrollController friction curve. */
@:access(ui.TerminalPane)
private class TerminalFlingAnimation implements Animation {
	public static inline final FLING_FRICTION:Float = 0.135;
	public static inline final MIN_VELOCITY:Float = 30.0;

	final pane:TerminalPane;
	public var active(default, null):Bool = false;
	var velocityY:Float = 0.0;
	var remainder:Float = 0.0;

	public function new(pane:TerminalPane)
		this.pane = pane;

	public function start(initialVelocityY:Float):Void {
		velocityY = initialVelocityY;
		remainder = 0.0;
		active = Math.abs(velocityY) >= MIN_VELOCITY;
	}

	public function stop():Void {
		active = false;
		velocityY = 0.0;
		remainder = 0.0;
	}

	public function advance(deltaSeconds:Float):Bool {
		if (!active || pane.closed || pane.session.emulator.mouseMode() != 0) {
			stop();
			return false;
		}
		if (deltaSeconds <= 0.0) return true;
		var decay = Math.pow(FLING_FRICTION, deltaSeconds);
		var travel = (1.0 - decay) / -Math.log(FLING_FRICTION);
		remainder += velocityY * travel;
		var lines = Std.int(remainder / pane.rowHeight);
		if (lines != 0) {
			remainder -= lines * pane.rowHeight;
			var before = pane.session.emulator.scrollback(-1).current;
			var after = pane.session.emulator.scrollback(Std.int(Math.max(0, before + lines))).current;
			if (after != before) {
				pane.refreshRows(false);
				pane.invalidate();
			}
			// Stop cleanly when reaching the top or bottom of scrollback.
			if ((velocityY < 0.0 && after == 0) || (velocityY > 0.0 && after == before && lines > 0)) {
				stop();
				return false;
			}
		}
		velocityY *= decay;
		if (Math.abs(velocityY) < MIN_VELOCITY) {
			stop();
			return false;
		}
		return true;
	}
}

/** One-shot 500ms timer for touch long-press word selection. */
@:access(ui.TerminalPane)
private class TerminalLongPressAnimation implements DelayedAnimation {
	final pane:TerminalPane;
	var active:Bool = false;
	var remaining:Float = 0.0;

	public function new(pane:TerminalPane)
		this.pane = pane;

	public function start(delay:Float):Void {
		remaining = delay;
		active = true;
	}

	public function stop():Void {
		active = false;
		remaining = 0.0;
	}

	public function delaySeconds():Float
		return active && remaining > 0.0 ? remaining : 0.0;

	public function advance(deltaSeconds:Float):Bool {
		if (!active || pane.closed) {
			stop();
			return false;
		}
		remaining -= deltaSeconds;
		if (remaining > 0.0) return true;
		active = false;
		remaining = 0.0;
		pane.triggerLongPressSelection();
		return false;
	}
}
