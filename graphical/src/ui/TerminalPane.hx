package ui;

import haxeon.platform.app.PlatformClock;
import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.FontCollection;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutPlacer;
import haxeon.ui.LayoutPlacer.LayoutPlacement;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.TextStyle.ParagraphStyle;
import haxeon.ui.Rect;
import haxeon.ui.TextLayout;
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
import haxeon.ui.core.Shared;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.View;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.CanvasView;
import haxeon.ui.widgets.Keyed;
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
	layout:TextLayout, text:String, fills:Array<TerminalBackground>,
	grid:Bool, selected:Bool, id:haxe.Int64, hash:haxe.Int64,
	reusable:Bool, serial:Int, textOffsetY:Float, hadColorRanges:Bool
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
	static inline final UNDERLINE_BIT:Int = 32;
	/** Logical pixels per wheel notch when forwarding scroll to mouse-tracking TUIs (matches NativeKit WHEEL_DELTA). */
	static inline final MOUSE_WHEEL_NOTCH:Float = 40.0;
	/** Window after a forwarded TUI wheel event during which uniform band shifts smoothly interpolate. */
	static inline final TUI_WHEEL_WINDOW:Float = 0.35;
	static inline final MAX_TUI_EDGE_ROWS:Int = 12;
	static final EMPTY_FILLS:Array<TerminalBackground> = [];
	static final EMPTY_GRID:Array<Float> = [];
	static final EMPTY_PACKED_COLORS:Array<Int> = [];
	final scratchPackedColors:Array<Int> = [];
	/**
		A touch host (a phone) has no Esc, Tab, Ctrl or arrows on its keyboard: this adds a 2-tier extra-keys bar
		under the grid, inertial touch scrolling, pinch-to-zoom, long-press selection, and tap-to-keyboard.
		Desktop panes leave it off and are unchanged.
	**/
	public var touchKeys:Bool = false;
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
	final smoothScrollAnimation:TerminalSmoothScrollAnimation;
	var smoothScrollHandle:Null<AnimationHandle> = null;
	final flingAnimation:TerminalFlingAnimation;
	var flingHandle:Null<AnimationHandle> = null;
	final tuiBandAnimation:TerminalTuiBandAnimation;
	var tuiBandHandle:Null<AnimationHandle> = null;
	final gridPlacer:TerminalGridPlacer;
	final bandPlacer:TerminalBandPlacer;
	final scrollbarPlacer:TerminalScrollbarPlacer;
	/** Continuous logical pixels scrolled above live bottom, in [0, scrollTotal * rowHeight]. */
	var scrollPx:Float = 0.0;
	var targetScrollPx:Float = 0.0;
	/** Sub-row pixel offset applied by TerminalGridPlacer, always in (-rowHeight, 0.0]. */
	var subRowOffsetY:Float = 0.0;
	var scrollTotal:Int = 0;
	var lastScrollback:Int = 0;
	var renderedScrollback:Int = 0;
	/** Live bottom peek row read directly from libtsm (row index `count`) whenever scrollback > 0. */
	var bottomPeekRow:Null<TerminalRow> = null;
	var hasBottomPeek:Bool = false;
	/** Touchpad / fractional wheel accumulation and recent-wheel tracking for mouse-tracking TUIs. */
	var mouseWheelRemainder:Float = 0.0;
	var lastMouseWheelInputAt:Float = -10.0;
	var lastMouseWheelAt:Float = -10.0;
	var lastMouseWheelDir:Int = 0;
	/** Visual band-shift interpolation state for mouse-tracking TUIs (e.g. Claude Code). */
	var tuiBandTop:Int = 0;
	var tuiBandBottom:Int = -1;
	var tuiBandEdgeSide:Int = 0;
	var tuiEdgeCount:Int = 0;
	var tuiBandOffsetY:Float = 0.0;
	var tuiBandPadTop:Float = 0.0;
	var tuiBandCanvasHeight:Float = 0.0;
	final tuiEdgePool:Array<TerminalRow> = [];
	final tuiDeltaCounts:Array<Int> = [for (_ in 0...13) 0];
	var gridContentRevision:Int = 0;
	var visibleRowCount:Int = 0;
	var rowsDirtyForBuild:Bool = false;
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
	/** Pre-allocated scratch buffers for relocateRows() and refreshRows() to eliminate per-scroll GC churn. */
	final prevRows:Array<TerminalRow> = [];
	final relocById = new RowIdIndex(128);
	final relocByHash = new RowIdIndex(128);
	final relocHashNext:Array<Int> = [];
	final relocSources:Array<Int> = [];
	final relocIds:Array<haxe.Int64> = [];
	final relocHashes:Array<haxe.Int64> = [];
	final relocUsed:Array<Bool> = [];
	final scratchGrid:Array<Float> = [];
	final scratchInkRuns:Array<TerminalForeground> = [];
	/** Reused for every row refreshRows rebuilds, so a repaint allocates nothing per cell. */
	final rowCells = new CellRow();
	final rowText = new TerminalRowText();
	final palette:TerminalPalette;
	final remoteBackend:Null<workspace.client.RpcTerminalBackend>;
	var showingControlNotice:Bool = false;
	var controlStatusText:String = "";
	var controlActionText:String = "";
	var controlDeclineText:String = "";
	var controlActivityState:Null<String> = null;
	var controlCanControl:Bool = false;
	var controlTerminalStatus:String = "";
	var foreground:Color;
	var background:Color;
	var cursorColor:Color;
	var cellWidth:Float;
	var rowHeight:Float;
	/** Baseline of a primary-font row; every row's text is drawn onto it. */
	var gridBaseline:Float = 0.0;
	var fontSize:Float;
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
	/** Automatically copy highlighted terminal selections to the clipboard on pointer release (default on). */
	public var copyOnSelect:Bool = true;
	/** Optional test seam overriding clipboard writes without touching the system clipboard. */
	var copyWriter:Null<String->Void> = null;
	/** A drag the program would have copied itself, but this pane cannot send input: copy it here on release. */
	var selectionCopiesOnRelease = false;
	var selectionColumn:Int = 0;
	var selectionRow:Int = 0;
	var selectionMoved:Bool = false;
	final selectionGesture = new TerminalSelectionGesture();
	final selectionDrag = new TerminalSelectionDrag();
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

	public function configureAgent(provider:String, ?agentSession:String):Void {
		if (remoteBackend == null) throw "Agent CLIs require a workspace-owned terminal";
		remoteBackend.configureAgent(provider, agentSession);
	}
	public function configureParent(parentRef:String):Void {
		if (remoteBackend == null) throw "Child terminals require a workspace-owned terminal";
		remoteBackend.configureParent(parentRef);
	}
	/** For a host on a slow link: see RpcTerminalBackend.recentHistoryBytes. Call right after opening. */
	public function recentHistoryOnly(bytes:Int):Void if (remoteBackend != null) remoteBackend.recentHistoryBytes = bytes;
	public function controlStatus():Null<String> return remoteBackend == null ? null : remoteBackend.controlStatus();
	/** A workspace terminal whose view holds the control lease. */
	public function controlling():Bool return remoteBackend != null && remoteBackend.isController();
	/** Whether the shell shows this pane; a hidden one gives its control back. See RpcTerminalBackend.setShown. */
	public function setShown(shown:Bool):Void if (remoteBackend != null) remoteBackend.setShown(shown);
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
	function syncRowsForRead():Void {
		if (!closed && refreshRows(false)) rowsDirtyForBuild = true;
	}

	/** The visible rows of the terminal as plain text, with trailing blank lines trimmed. */
	public function visibleText():String {
		syncRowsForRead();
		var end = renderedRows.length;
		while (end > 0 && StringTools.rtrim(renderedRows[end - 1].text).length == 0) end--;
		var lines = [for (i in 0...end) StringTools.rtrim(renderedRows[i].text)];
		return lines.join("\n");
	}

	public function status():String
		return session.status;

	public function activity():Null<String>
		return remoteBackend == null ? null : remoteBackend.activity();

	public function workspaceName():Null<String> return remoteBackend == null ? null : remoteBackend.name;

	/**
		Renderer state for lifecycle and acceptance diagnostics: `lines` holds every row of the screen (not the
		scrollback), so a check of the latest output finds it at the bottom of a tall terminal too.
	**/
	public function diagnosticState():Dynamic {
		syncRowsForRead();
		return {
			width: resolvedWidth, height: resolvedHeight,
			cellWidth: cellWidth, rowHeight: rowHeight,
			cursorColumn: cursorColumn, cursorRow: cursorRow,
			loading: remoteBackend != null && !remoteBackend.isSynchronized(),
			win32Input: !closed && session.emulator.win32InputMode(),
			keyboardFlags: closed ? 0 : session.emulator.keyboardFlags(),
			lines: [for (row in renderedRows) StringTools.rtrim(row.text)]
		};
	}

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
		smoothScrollAnimation = new TerminalSmoothScrollAnimation(this);
		flingAnimation = new TerminalFlingAnimation(this);
		tuiBandAnimation = new TerminalTuiBandAnimation(this);
		longPressAnimation = new TerminalLongPressAnimation(this);
		gridPlacer = new TerminalGridPlacer(this);
		bandPlacer = new TerminalBandPlacer(this);
		scrollbarPlacer = new TerminalScrollbarPlacer(this);
		foreground = palette.foreground;
		background = palette.background;
		cursorColor = palette.cursor;
		cursorOutlineColor = foreground;
		syncDefaultColors();
		fonts = providedFonts == null ? terminalFonts() : providedFonts;
		updateFontSize();
		if (remoteBackend != null) {
			remoteBackend.onControlChanged = function() {
				if (!closed) syncControlLayout();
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
		if (foreground != palette.foreground || background != palette.background || cursorColor != palette.cursor) {
			var fgBgChanged = foreground != palette.foreground || background != palette.background;
			foreground = palette.foreground;
			background = palette.background;
			cursorColor = palette.cursor;
			cursorOutlineColor = foreground;
			if (fgBgChanged) {
				syncDefaultColors();
				for (row in renderedRows) row.layout.setColor(foreground);
				if (bottomPeekRow != null) bottomPeekRow.layout.setColor(foreground);
				for (row in tuiEdgePool) row.layout.setColor(foreground);
				stopTuiBand();
				refreshRows(true);
				// The backdrop and the control strip, outside the rows, take the new colors too.
				requestFrame();
			} else {
				gridContentRevision++;
				invalidate();
			}
		}
		if (fontSize != palette.fontSize) {
			updateFontSize();
			resizeToViewport(resolvedWidth, resolvedHeight);
			invalidate();
		}
		session.pollEvents();
		if (remoteBackend != null) syncControlLayout();
		syncScrollWithEmulator();
		// Shell echo and cursor motion arrive asynchronously, often after the
		// frame requested by the key itself. Schedule their presentation too.
		if (refreshRows(false) || rowsDirtyForBuild) {
			rowsDirtyForBuild = false;
			invalidate();
		}
	}

	function syncScrollWithEmulator():Void {
		if (closed) return;
		var prevTotal = scrollTotal;
		var prevPx = scrollPx;
		var prevSubY = subRowOffsetY;
		var sb = session.emulator.scrollback(-1);
		scrollTotal = sb.total;
		if (sb.current != lastScrollback) {
			var deltaLines = sb.current - lastScrollback;
			if (deltaLines > 0 && lastScrollback > 0) {
				var deltaPx = deltaLines * rowHeight;
				scrollPx += deltaPx;
				targetScrollPx += deltaPx;
				renderedScrollback += deltaLines;
			} else {
				stopSmoothScroll();
				stopFling();
				scrollPx = sb.current * rowHeight;
				targetScrollPx = scrollPx;
				subRowOffsetY = 0.0;
			}
			lastScrollback = sb.current;
		}
		var maxPx = scrollTotal * rowHeight;
		if (scrollTotal == 0) {
			stopSmoothScroll();
			stopFling();
			scrollPx = 0.0;
			targetScrollPx = 0.0;
			subRowOffsetY = 0.0;
			lastScrollback = 0;
		} else {
			if (scrollPx <= 0.0) {
				scrollPx = 0.0;
				subRowOffsetY = 0.0;
			} else if (scrollPx >= maxPx) {
				scrollPx = maxPx;
				subRowOffsetY = 0.0;
			}
			if (targetScrollPx < 0.0) targetScrollPx = 0.0 else if (targetScrollPx > maxPx) targetScrollPx = maxPx;
		}
		if (scrollTotal != prevTotal || scrollPx != prevPx || subRowOffsetY != prevSubY) {
			rowsDirtyForBuild = true;
		}
	}

	inline function controlBarHeight():Float
		return touchKeys ? TOUCH_CONTROL_BAR_HEIGHT : CONTROL_BAR_HEIGHT;

	/** Keep the normal writable terminal quiet; show states that need attention. Cached atomically with its strings. */
	function showControlNotice():Bool
		return showingControlNotice;

	function bumpTouchKeys():Void
		touchKeysRevision.value = touchKeysRevision.value + 1;

	/** The strip is built outside the rows' scope, so its changes rebuild the view. */
	function syncControlLayout():Void {
		if (remoteBackend == null) return;
		var showing = remoteBackend.needsControlNotice();
		var status = remoteBackend.controlStatus();
		var action = remoteBackend.controlAction();
		var decline = remoteBackend.controlDeclineAction();
		var activity = remoteBackend.activity();
		var canControl = remoteBackend.canControl();
		var terminalStatus = session.status;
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
		if (activity != controlActivityState) {
			controlActivityState = activity;
			changed = true;
		}
		if (canControl != controlCanControl) {
			controlCanControl = canControl;
			changed = true;
		}
		if (terminalStatus != controlTerminalStatus) {
			controlTerminalStatus = terminalStatus;
			changed = true;
		}
		if (changed) {
			if (touchKeys) bumpTouchKeys();
			requestFrame();
		}
	}

	/** Grid measurement and shaped rows must select the same fixed-pitch face. */
	function gridTextStyle():TextStyle return new TextStyle(fontSize, FontFamily.Monospace);

	function createEmptyRow():TerminalRow {
		var layout = TextLayout.create(fonts, "", 8192.0, gridTextStyle(), new ParagraphStyle(TextWrap.None));
		layout.setColor(foreground);
		return {
			layout: layout, text: "", fills: EMPTY_FILLS,
			grid: false, selected: false,
			id: 0, hash: 0, reusable: false, serial: ++rowSerial, textOffsetY: 0.0, hadColorRanges: false
		};
	}

	inline function tuiBandActive():Bool
		return tuiBandOffsetY != 0.0 && tuiBandBottom >= tuiBandTop;

	function stopTuiBand():Void {
		var wasActive = tuiBandOffsetY != 0.0 || tuiEdgeCount > 0;
		tuiBandAnimation.stop();
		if (tuiBandHandle != null) {
			tuiBandHandle.cancel();
			tuiBandHandle = null;
		}
		tuiBandOffsetY = 0.0;
		tuiBandPadTop = 0.0;
		tuiBandCanvasHeight = 0.0;
		tuiBandTop = 0;
		tuiBandBottom = -1;
		tuiBandEdgeSide = 0;
		tuiEdgeCount = 0;
		if (wasActive) gridContentRevision++;
	}

	function stopSmoothScroll():Void {
		smoothScrollAnimation.stop();
		if (smoothScrollHandle != null) {
			smoothScrollHandle.cancel();
			smoothScrollHandle = null;
		}
	}

	function resetScrollToBottom():Void {
		stopSmoothScroll();
		stopFling();
		stopTuiBand();
		var sb = session.emulator.scrollback(-1);
		scrollTotal = sb.total;
		var changed = sb.current != 0 || scrollPx != 0.0 || targetScrollPx != 0.0 || subRowOffsetY != 0.0;
		scrollPx = 0.0;
		targetScrollPx = 0.0;
		subRowOffsetY = 0.0;
		lastScrollback = 0;
		if (sb.current != 0) session.emulator.scrollback(0);
		if (changed) invalidate();
	}

	function applyScrollPx(nextPx:Float):Bool {
		if (closed || !Math.isFinite(nextPx)) return false;
		if (tuiBandActive()) stopTuiBand();
		var sb = session.emulator.scrollback(-1);
		scrollTotal = sb.total;
		var maxPx = scrollTotal * rowHeight;
		if (targetScrollPx < 0.0) targetScrollPx = 0.0 else if (targetScrollPx > maxPx) targetScrollPx = maxPx;
		var prevRenderedPx = Math.round(scrollPx);
		scrollPx = Math.max(0.0, Math.min(maxPx, nextPx));
		var renderedPx = Math.round(scrollPx);
		var topSb = Std.int(Math.min(scrollTotal, Math.ceil(renderedPx / rowHeight)));
		var nextSubY = renderedPx - topSb * rowHeight;
		if (topSb != sb.current) {
			var actual = session.emulator.scrollback(topSb);
			lastScrollback = actual.current;
			scrollTotal = actual.total;
			if (actual.current != topSb) {
				nextSubY = 0.0;
				scrollPx = actual.current * rowHeight;
				var actualMaxPx = scrollTotal * rowHeight;
				if (targetScrollPx > actualMaxPx) targetScrollPx = actualMaxPx;
			}
			subRowOffsetY = nextSubY;
			gridContentRevision++;
			invalidate();
			return true;
		}
		lastScrollback = sb.current;
		if (nextSubY != subRowOffsetY || (renderedPx != prevRenderedPx && scrollTotal > 0)) {
			subRowOffsetY = nextSubY;
			// Zero-GC / zero-repaint fast path: TerminalGridPlacer & TerminalScrollbarPlacer move in layout alone.
			var ctx = pasteContext;
			if (ctx != null) ctx.requestLayout();
			else invalidate();
			return true;
		}
		return false;
	}

	function updateFontSize():Void {
		fontSize = palette.fontSize;
		var probe = TextLayout.create(fonts, "M", 64.0, gridTextStyle(), new ParagraphStyle(TextWrap.None));
		var metrics = probe.measure();
		cellWidth = Math.max(1.0, metrics.width);
		rowHeight = Math.max(1.0, Math.ceil(metrics.height + 2.0));
		// A row is the line plus at least 2 px. Split that spare space above and below the text, so glyphs sit
		// in the middle of the cell their background and the cursor fill; whole pixels keep glyphs crisp.
		var spare = Math.max(0.0, rowHeight - metrics.height);
		gridBaseline = probe.caret(new haxeon.ui.TextLayout.TextPosition(0, 0)).y + Math.round(spare / 2.0);
		probe.dispose();
		for (row in renderedRows) row.layout.dispose();
		if (bottomPeekRow != null) {
			bottomPeekRow.layout.dispose();
			bottomPeekRow = null;
		}
		hasBottomPeek = false;
		stopTuiBand();
		for (row in tuiEdgePool) row.layout.dispose();
		tuiEdgePool.truncate(0);
		stopSmoothScroll();
		stopFling();
		var sb = session.emulator.scrollback(-1);
		lastScrollback = sb.current;
		renderedScrollback = sb.current;
		scrollTotal = sb.total;
		scrollPx = targetScrollPx = sb.current * rowHeight;
		subRowOffsetY = 0.0;
		viewportWidth = -1; viewportHeight = -1;
		renderedRows.truncate(0);
		gridContentRevision++;
	}

	/** Ensure `tuiEdgePool` holds at least `needed` lazily created rows. */
	function ensureTuiEdgePool(needed:Int):Void {
		while (tuiEdgePool.length < needed) tuiEdgePool.push(createEmptyRow());
	}

	/**
		Detects a uniform vertical band shift inside a mouse-tracking TUI (e.g. Claude Code scrolling rows 1..72 in-place)
		right after a forwarded wheel notch, swaps departing edge rows into `tuiEdgePool` without reshaping, and starts
		the zero-repaint `TerminalBandPlacer` glide animation.
	**/
	function captureTuiBandShift(count:Int):Bool {
		var ctx = pasteContext;
		var limit = visibleRowCount > 0 && visibleRowCount < count ? visibleRowCount : count;
		if (ctx == null || limit < 6 || lastMouseWheelDir == 0) return false;
		if (PlatformClock.now() - lastMouseWheelAt > TUI_WHEEL_WINDOW) return false;
		var wantUp = lastMouseWheelDir < 0; // wheel UP -> content moves DOWN (row - source > 0)
		for (i in 0...tuiDeltaCounts.length) tuiDeltaCounts[i] = 0;
		for (row in 0...limit) {
			var src = relocSources[row];
			if (src < 0 || src >= limit || src == row) continue;
			if (prevRows[src].text.length == 0) continue;
			var delta = row - src;
			if (wantUp) {
				if (delta >= 1 && delta <= MAX_TUI_EDGE_ROWS) tuiDeltaCounts[delta]++;
			} else {
				if (delta <= -1 && delta >= -MAX_TUI_EDGE_ROWS) tuiDeltaCounts[-delta]++;
			}
		}
		var bestAbs = 0;
		var bestCount = 0;
		for (d in 1...MAX_TUI_EDGE_ROWS + 1) {
			if (tuiDeltaCounts[d] > bestCount) {
				bestCount = tuiDeltaCounts[d];
				bestAbs = d;
			}
		}
		if (bestCount < 4 || bestAbs <= 0) return false;
		var shift = wantUp ? bestAbs : -bestAbs;
		var firstMatched = -1;
		var lastMatched = -1;
		for (row in 0...limit) {
			var src = relocSources[row];
			if (src >= 0 && src < limit && row - src == shift && prevRows[src].text.length > 0) {
				if (firstMatched < 0) firstMatched = row;
				lastMatched = row;
			}
		}
		if (firstMatched < 0) return false;
		var topBoundary = -1;
		var scan = (shift > 0 ? firstMatched - shift : firstMatched) - 1;
		while (scan >= 0) {
			if (relocSources[scan] == scan && prevRows[scan].text.length > 0) {
				topBoundary = scan;
				break;
			}
			scan--;
		}
		var botBoundary = limit;
		scan = (shift < 0 ? lastMatched - shift : lastMatched) + 1;
		while (scan < limit) {
			if (relocSources[scan] == scan && prevRows[scan].text.length > 0) {
				botBoundary = scan;
				break;
			}
			scan++;
		}
		var bandTop:Int;
		var bandBottom:Int;
		if (shift > 0) {
			bandTop = firstMatched - shift;
			if (bandTop <= topBoundary) bandTop = topBoundary + 1;
			if (bandTop - (topBoundary + 1) <= 3) bandTop = topBoundary + 1;
			bandBottom = (botBoundary - 1 - lastMatched <= 3) ? botBoundary - 1 : lastMatched;
		} else {
			bandTop = (firstMatched - (topBoundary + 1) <= 3) ? topBoundary + 1 : firstMatched;
			bandBottom = lastMatched - shift;
			if (bandBottom >= botBoundary) bandBottom = botBoundary - 1;
			if ((botBoundary - 1) - bandBottom <= 3) bandBottom = botBoundary - 1;
		}
		var bandRows = bandBottom - bandTop + 1;
		if (bandRows < bestAbs + 4) return false;
		// Verify coherence: at least half of non-empty interior rows inside [interiorStart, interiorEnd] shifted by `shift`.
		var interiorNonEmpty = 0;
		var bandMatches = 0;
		var interiorStart = shift > 0 ? bandTop + bestAbs : bandTop;
		var interiorEnd = shift > 0 ? bandBottom : bandBottom - bestAbs;
		for (row in interiorStart...interiorEnd + 1) {
			var src = relocSources[row];
			if (src >= 0 && src < limit) {
				if (prevRows[src].text.length > 0) {
					interiorNonEmpty++;
					if (row - src == shift) bandMatches++;
				}
			} else if (relocHashes[row] != 0) {
				interiorNonEmpty++;
			}
		}
		if (bandMatches < 4 || (interiorNonEmpty > 0 && bandMatches * 2 < interiorNonEmpty)) return false;
		// Verify all departing rows are either unclaimed (zero-copy swap) or simple plain-text duplicates we can copy safely.
		var depStart = shift > 0 ? bandBottom - bestAbs + 1 : bandTop;
		for (i in 0...bestAbs) {
			var idx = depStart + i;
			if (idx < 0 || idx >= limit) return false;
			if (relocUsed[idx] && (prevRows[idx].hadColorRanges || prevRows[idx].grid)) return false;
		}
		var edgeSide = shift > 0 ? 1 : -1;
		var continuing = tuiBandActive() && tuiBandTop == bandTop && tuiBandBottom == bandBottom && tuiBandEdgeSide == edgeSide;
		var oldCount = continuing ? tuiEdgeCount : 0;
		var nextEdgeCount = oldCount + bestAbs;
		if (nextEdgeCount > MAX_TUI_EDGE_ROWS) nextEdgeCount = MAX_TUI_EDGE_ROWS;
		ensureTuiEdgePool(nextEdgeCount);
		if (edgeSide > 0) {
			// Departing rows sit below bandBottom: [new 0..bestAbs-1, older 0..kept-1].
			var kept = nextEdgeCount - bestAbs;
			var i = kept - 1;
			while (i >= 0) {
				var tmp = tuiEdgePool[i + bestAbs];
				tuiEdgePool[i + bestAbs] = tuiEdgePool[i];
				tuiEdgePool[i] = tmp;
				i--;
			}
			for (j in 0...bestAbs) {
				var idx = depStart + j;
				if (!relocUsed[idx]) {
					var outgoing = prevRows[idx];
					prevRows[idx] = tuiEdgePool[j];
					tuiEdgePool[j] = outgoing;
				} else {
					var srcRow = prevRows[idx];
					var slot = tuiEdgePool[j];
					if (slot.text != srcRow.text) { slot.layout.setText(srcRow.text); slot.text = srcRow.text; }
					if (slot.grid) { slot.layout.setGridPositions(EMPTY_GRID); slot.grid = false; }
					if (slot.hadColorRanges) { slot.layout.setColorRunsPacked(EMPTY_PACKED_COLORS); slot.hadColorRanges = false; }
					slot.fills = srcRow.fills;
					slot.textOffsetY = srcRow.textOffsetY;
				}
			}
		} else {
			// Departing rows sit above bandTop: [older .., new 0..bestAbs-1].
			var kept = nextEdgeCount - bestAbs;
			var drop = oldCount - kept;
			if (drop > 0) {
				for (i in 0...kept) {
					var tmp = tuiEdgePool[i];
					tuiEdgePool[i] = tuiEdgePool[i + drop];
					tuiEdgePool[i + drop] = tmp;
				}
			}
			for (j in 0...bestAbs) {
				var idx = depStart + j;
				var dst = kept + j;
				if (!relocUsed[idx]) {
					var outgoing = prevRows[idx];
					prevRows[idx] = tuiEdgePool[dst];
					tuiEdgePool[dst] = outgoing;
				} else {
					var srcRow = prevRows[idx];
					var slot = tuiEdgePool[dst];
					if (slot.text != srcRow.text) { slot.layout.setText(srcRow.text); slot.text = srcRow.text; }
					if (slot.grid) { slot.layout.setGridPositions(EMPTY_GRID); slot.grid = false; }
					if (slot.hadColorRanges) { slot.layout.setColorRunsPacked(EMPTY_PACKED_COLORS); slot.hadColorRanges = false; }
					slot.fills = srcRow.fills;
					slot.textOffsetY = srcRow.textOffsetY;
				}
			}
		}
		tuiBandTop = bandTop;
		tuiBandBottom = bandBottom;
		tuiBandEdgeSide = edgeSide;
		tuiEdgeCount = nextEdgeCount;
		var maxOffset = nextEdgeCount * rowHeight;
		var nextOffset = (continuing ? tuiBandOffsetY : 0.0) - shift * rowHeight;
		if (edgeSide > 0) {
			if (nextOffset < -maxOffset) nextOffset = -maxOffset;
			if (nextOffset > 0.0) nextOffset = 0.0;
		} else {
			if (nextOffset > maxOffset) nextOffset = maxOffset;
			if (nextOffset < 0.0) nextOffset = 0.0;
		}
		tuiBandOffsetY = nextOffset;
		tuiBandPadTop = edgeSide < 0 ? nextEdgeCount * rowHeight : 0.0;
		tuiBandCanvasHeight = (bandRows + nextEdgeCount) * rowHeight;
		if (tuiBandOffsetY != 0.0) {
			tuiBandAnimation.start();
			tuiBandHandle = ctx.animations.track(tuiBandAnimation);
			return true;
		}
		stopTuiBand();
		return false;
	}

	/** Move unchanged rows (by rowId, then 64-bit rowHash fallback for TUI redraws) before recycling storage. */
	function relocateRows(nextCursorRow:Int, nextCursorMode:Int, focusChanged:Bool, nextHasPeek:Bool, allowTuiBand:Bool):Array<Int> {
		var emulator = session.emulator;
		var count = renderedRows.length;
		if (nextHasPeek && bottomPeekRow == null) bottomPeekRow = createEmptyRow();
		var hasPoolPeek = bottomPeekRow != null;
		var prevTotal = count + (hasPoolPeek ? 1 : 0);
		var prevValidCount = count + (hasBottomPeek && hasPoolPeek ? 1 : 0);
		var nextCount = count + (nextHasPeek ? 1 : 0);
		// Match all destinations before recycling layouts, so a new line cannot
		// overwrite a layout that a later viewport row still needs.
		prevRows.truncate(0);
		for (index in 0...count) prevRows.push(renderedRows[index]);
		if (hasPoolPeek) prevRows.push(bottomPeekRow);
		relocById.clear();
		for (index in 0...prevValidCount) {
			var entry = prevRows[index];
			if (entry.reusable && entry.id != 0) relocById.set(entry.id.low, index);
		}
		relocSources.truncate(0);
		relocIds.truncate(0);
		relocHashes.truncate(0);
		relocUsed.truncate(0);
		for (_ in 0...prevTotal) relocUsed.push(false);
		// Pass 1: Stationary same-position rows and cross-position exact rowId matches.
		var unmatched = 0;
		for (row in 0...nextCount) {
			var id = emulator.rowId(row), hash = emulator.rowHash(row);
			relocIds.push(id);
			relocHashes.push(hash);
			var source = -1;
			var repaintCursor = focusChanged && (row == nextCursorRow || row == cursorRow);
			if (row < prevValidCount && !repaintCursor && !relocUsed[row] && prevRows[row].id == id
				&& prevRows[row].hash == hash && !emulator.rowChanged(row)) source = row;
			else if (!repaintCursor && (nextCursorMode == 1 || row != nextCursorRow) && id != 0) {
				var candidate = relocById.get(id.low);
				if (candidate >= 0 && !relocUsed[candidate] && prevRows[candidate].id == id
					&& prevRows[candidate].hash == hash) source = candidate;
			}
			if (source >= 0) relocUsed[source] = true else unmatched++;
			relocSources.push(source);
		}
		// Pass 2: 64-bit rowHash content fallback (FIFO chain so duplicate lines preserve top-to-bottom order).
		if (unmatched > 0) {
			relocByHash.clear();
			relocHashNext.truncate(0);
			for (_ in 0...prevValidCount) relocHashNext.push(-1);
			var index = prevValidCount - 1;
			while (index >= 0) {
				var entry = prevRows[index];
				if (!relocUsed[index] && entry.reusable && entry.hash != 0) {
					var key = entry.hash.low;
					relocHashNext[index] = relocByHash.get(key);
					relocByHash.set(key, index);
				}
				index--;
			}
			for (row in 0...nextCount) {
				if (relocSources[row] >= 0) continue;
				var repaintCursor = focusChanged && (row == nextCursorRow || row == cursorRow);
				if (repaintCursor || (nextCursorMode != 1 && row == nextCursorRow)) continue;
				var hash = relocHashes[row];
				if (hash == 0) continue;
				var key = hash.low;
				var prev = -1;
				var cand = relocByHash.get(key);
				while (cand >= 0) {
					var next = relocHashNext[cand];
					if (relocUsed[cand]) {
						if (prev < 0) relocByHash.set(key, next) else relocHashNext[prev] = next;
					} else if (prevRows[cand].hash == hash) {
						if (prev < 0) relocByHash.set(key, next) else relocHashNext[prev] = next;
						relocSources[row] = cand;
						relocUsed[cand] = true;
						break;
					} else {
						prev = cand;
					}
					cand = next;
				}
			}
		}
		// Capture TUI band shift before recycling departing rows; cancel stale band animation on unrelated redraws.
		var capturedBand = allowTuiBand && captureTuiBandShift(count);
		if (!capturedBand && tuiBandActive()) stopTuiBand();
		var recycle = 0;
		for (row in 0...nextCount) {
			var source = relocSources[row];
			if (source < 0) {
				while (relocUsed[recycle]) recycle++;
				source = recycle++;
				relocUsed[source] = true;
			}
			var entry = prevRows[source];
			if (row < count) renderedRows[row] = entry else bottomPeekRow = entry;
			entry.id = relocIds[row];
			entry.hash = relocHashes[row];
			// An unfocused cursor repairs libtsm's swapped cell colors. Keep
			// cursor-bearing rows out of cross-position reuse in either focus mode.
			entry.reusable = nextCursorMode == 1 || row != nextCursorRow;
		}
		if (!nextHasPeek && hasPoolPeek) {
			while (relocUsed[recycle]) recycle++;
			var spare = prevRows[recycle];
			spare.id = 0;
			spare.hash = 0;
			spare.reusable = false;
			bottomPeekRow = spare;
		}
		prevRows.truncate(0);
		return relocSources;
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
		var sb = emulator.scrollback(-1);
		scrollTotal = sb.total;
		var cursor = emulator.cursor();
		cursor.column = Std.int(Math.min(cursor.column, emulator.columns() - 1));
		cursor.row += sb.current;
		var count = emulator.rows();
		var nextHasPeek = sb.current > 0;
		var peekChanged = nextHasPeek != hasBottomPeek || (nextHasPeek && emulator.rowChanged(count));
		if (!force && !focusChanged && !selectionPaintChanged && !peekChanged && changed == 0 && count == renderedRows.length
			&& sb.current == renderedScrollback
			&& cursorRow == cursor.row && cursorColumn == cursor.column && cursorMode == cursor.mode) {
			return false;
		}
		if (renderedRows.length != count && tuiBandActive()) stopTuiBand();
		while (renderedRows.length > count) {
			var row = renderedRows.pop();
			if (row != null) row.layout.dispose();
			force = true;
		}
		while (renderedRows.length < count) {
			renderedRows.push(createEmptyRow());
			force = true;
		}
		if (nextHasPeek && bottomPeekRow == null) bottomPeekRow = createEmptyRow();
		var nextCount = count + (nextHasPeek ? 1 : 0);
		var shouldRelocate = false;
		if (!force) {
			if (changed >= 2 || nextHasPeek != hasBottomPeek) shouldRelocate = true;
			else {
				for (row in 0...count) {
					if (renderedRows[row].id != emulator.rowId(row)) { shouldRelocate = true; break; }
				}
				if (!shouldRelocate && nextHasPeek && bottomPeekRow != null && bottomPeekRow.id != emulator.rowId(count))
					shouldRelocate = true;
			}
		}
		var allowTuiBand = !force && !focusChanged && !selectionPaintChanged && !hasSelection && !nextHasPeek
			&& sb.current == 0 && renderedScrollback == 0
			&& (emulator.mouseMode() != 0 || emulator.alternateScreen());
		var sources = shouldRelocate ? relocateRows(cursor.row, cursor.mode, focusChanged, nextHasPeek, allowTuiBand) : null;
		if (sources == null && tuiBandActive() && (force || changed > 0 || sb.current != 0)) stopTuiBand();
		for (row in 0...nextCount) {
			var entry:Null<TerminalRow> = row < count ? renderedRows[row] : bottomPeekRow;
			if (entry == null) continue;
			var repaintCursor = focusChanged && (row == cursor.row || row == cursorRow);
			var repaintSelection = selectionPaintChanged && entry.selected;
			if (sources != null) {
				if (sources[row] >= 0 && !repaintSelection) continue;
			} else if (!force && !repaintCursor && !repaintSelection && !emulator.rowChanged(row)
				&& (row < count || hasBottomPeek)) continue;
			entry.selected = false;
			entry.id = emulator.rowId(row); entry.hash = emulator.rowHash(row);
			entry.reusable = cursor.mode == 1 || row != cursor.row;
			var cells = emulator.readRow(row, rowCells);
			var textLimit = cells.length;
			var unfocusedCursorRow = !focused && cursor.mode != 1 && row == cursor.row;
			while (textLimit > 0) {
				var col = textLimit - 1;
				if (cells.width(col) != 0 && (cells.textLength(col) > 0 || (cells.foreground(col) & UNDERLINE_BIT) != 0
					|| (unfocusedCursorRow && col == cursor.column))) break;
				textLimit--;
			}
			rowText.clear();
			scratchGrid.truncate(0);
			var gridRequired = false;
			scratchInkRuns.truncate(0);
			var fills:Null<Array<TerminalBackground>> = null;
			var offset = 0;
			var textEndColumn = 0;
			for (column in 0...cells.length) {
				var width = cells.width(column);
				if (width == 0) continue;
				var fg = cells.foreground(column);
				var bg = cells.background(column);
				if (column < textLimit) {
					var cellCount = rowText.addCell(cells, column, substituteGlyphs);
					if (!gridRequired && !cells.plainAscii(column)) {
						gridRequired = true;
						for (previous in 0...offset) scratchGrid.push(previous * cellWidth);
					}
					if (gridRequired) for (_ in 0...cellCount) scratchGrid.push(column * cellWidth);
					textEndColumn = column + width;
					if (unfocusedCursorRow && column == cursor.column) {
						// libtsm paints its block cursor by swapping cell colors. Decode
						// each packed color in its emitted role before undoing that swap;
						// this also preserves default colors and inverse-video content.
						var ink = TerminalColors.decode(bg, background, palette, true);
						var paper = TerminalColors.decode(fg, foreground, palette, false);
						appendForeground(scratchInkRuns, offset, offset + cellCount, bg, true);
						if (fills == null) fills = [];
						appendBackground(fills, column, column + width, paper);
						cursorOutlineColor = ink;
						cursorOutlineWidth = width;
					} else {
						if ((fg & 3) != 0) appendForeground(scratchInkRuns, offset, offset + cellCount, fg, false);
						if ((bg & 3) != 0) {
							if (fills == null) fills = [];
							appendBackground(fills, column, column + width,
								TerminalColors.decode(bg, background, palette, true));
						}
					}
					offset += cellCount;
				} else if ((bg & 3) != 0) {
					if (fills == null) fills = [];
					appendBackground(fills, column, column + width,
						TerminalColors.decode(bg, background, palette, true));
				}
				if ((fg & terminalkit.Emulator.SELECTED) != 0) {
					entry.selected = true;
					if (fills == null) fills = [];
					appendBackground(fills, column, column + width, selectionColor);
				}
			}
			var next = rowText.toString();
			if (next != entry.text) entry.layout.setText(next);
			if (gridRequired) {
				scratchGrid.push(textEndColumn * cellWidth);
				entry.layout.setGridPositions(scratchGrid);
			} else if (entry.grid) {
				entry.layout.setGridPositions(EMPTY_GRID);
			}
			entry.grid = gridRequired;
			if (scratchInkRuns.length > 0) {
				scratchPackedColors.truncate(0);
				for (run in scratchInkRuns) {
					scratchPackedColors.push(run.start);
					scratchPackedColors.push(run.end);
					scratchPackedColors.push(TerminalColors.decode(run.packed, run.background ? background : foreground, palette, run.background).toRgbaInt());
				}
				entry.layout.setColorRunsPacked(scratchPackedColors);
				entry.hadColorRanges = true;
			} else if (entry.hadColorRanges) {
				entry.layout.setColorRunsPacked(EMPTY_PACKED_COLORS);
				entry.hadColorRanges = false;
			}
			entry.text = next;
			entry.textOffsetY = next.length > 0 ? gridBaseline - entry.layout.caret(new haxeon.ui.TextLayout.TextPosition(0, 0)).y : 0.0;
			entry.fills = (fills == null || fills.length == 0) ? EMPTY_FILLS : fills;
		}
		hasBottomPeek = nextHasPeek;
		if (!nextHasPeek && bottomPeekRow != null) {
			bottomPeekRow.id = 0;
			bottomPeekRow.hash = 0;
			bottomPeekRow.reusable = false;
		}
		if (cursorRow != cursor.row || cursorColumn != cursor.column || cursorMode != cursor.mode) {
			cursorRow = cursor.row;
			cursorColumn = cursor.column;
			cursorMode = cursor.mode;
		}
		renderedScrollback = sb.current;
		gridContentRevision++;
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
		stopTuiBand();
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

	static function isTouch(event:UiEvent):Bool
		return event.data != null && event.data.match(Touch(_));

	function bottomInset():Float {
		if (!touchKeys) return 0.0;
		var base = TOUCH_KEYS_BAR_HEIGHT + 1.0;
		return touchKeysExpanded ? base + TOUCH_KEYS_TRAY_HEIGHT + 1.0 : base;
	}

	/** A finger moved `lines` rows down (positive) or up: older output comes into view, or a wheel event goes to the program. */
	function touchScroll(lines:Int, event:UiEvent):Void {
		if ((session.emulator.mouseMode() != 0 || session.emulator.alternateScreen()) && canSendInput()) {
			var now = PlatformClock.now();
			var sent = false;
			for (_ in 0...Std.int(Math.min(5, Math.abs(lines)))) {
				if (reportMouse(event, lines > 0 ? 64 : 65, 1)) {
					sent = true;
					lastMouseWheelAt = now;
					lastMouseWheelDir = lines > 0 ? -1 : 1;
				}
			}
			if (sent) return;
		}
		stopSmoothScroll();
		applyScrollPx(scrollPx + lines * rowHeight);
		targetScrollPx = scrollPx;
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
		stopTuiBand();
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
		stopTuiBand();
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
			enabled:Bool = true, minWidth:Float = 44.0):Keyed {
		var tokens = context.theme.tokens;
		var style = new LayoutStyle();
		style.width = LayoutAxis.fit(minWidth);
		style.height = LayoutAxis.fixed(44.0);
		style.padding = new Insets(10.0, 0.0, 10.0, 0.0);
		style.radius = CornerRadii.all(8.0);
		var usePrimary = primary || active;
		var textColor = !enabled ? tokens.textDisabled : (usePrimary ? tokens.textOnAccent : tokens.textPrimary);
		var labelView = new Text(label, null, textColor,
			new haxeon.ui.core.TextStyleOverride(null, Length.px(13), null, null, null, TextWrap.None, haxeon.ui.TextStyle.TextAlignment.Center, null, null, textColor));
		var keyId = id;
		var button = new TouchKeyButton(label, style, function() touchKey(keyId), "touch-key-" + keyId, active, labelView,
			accessibilityLabel, repeatable, onLongPress, usePrimary ? ButtonVariant.Primary : ButtonVariant.Secondary, enabled);
		return new Keyed(keyId, button);
	}

	/** 2-tier touch-keys bar built inside its own TrackedScope so toggles never trigger requestFrame(). */
	function buildTouchKeys(context:BuildContext):ViewRoot {
		var tokens = context.theme.tokens;
		var borderColor = tokens.border;
		var barBg = tokens.surface;
		var trayBg = tokens.surfaceSunken;
		var writable = canSendInput();
		var rows:Array<Keyed> = [];

		if (touchKeysExpanded) {
			var topRule = new LayoutStyle();
			topRule.width = LayoutAxis.stretch();
			topRule.height = LayoutAxis.fixed(1.0);
			topRule.background = borderColor;
			rows.push(new Keyed("tray-rule", new Column([], topRule)));

			var trayKeys:Array<Keyed> = [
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
			rows.push(new Keyed("tray", new NonFocusableView(new ScrollView(
				new Row(trayKeys, trayRowStyle), trayScrollStyle, ScrollAxis.Horizontal, null, null, false))));
		}

		var barRule = new LayoutStyle();
		barRule.width = LayoutAxis.stretch();
		barRule.height = LayoutAxis.fixed(1.0);
		barRule.background = borderColor;
		rows.push(new Keyed("bar-rule", new Column([], barRule)));

		var ctrlLabel = ctrlState == 2 ? "Ctrl \u2022" : "Ctrl";
		var leftKeys:Array<Keyed> = [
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
		var leftScroll = new NonFocusableView(new ScrollView(
			new Row(leftKeys, leftRowStyle), leftScrollStyle, ScrollAxis.Horizontal, null, null, false));

		var sendKey = makeTouchKey(context, "enter", enterLabel, enterLabel, false, true, false, null, writable, 56.0);
		var barStyle = new LayoutStyle();
		barStyle.width = LayoutAxis.stretch();
		barStyle.height = LayoutAxis.fixed(TOUCH_KEYS_BAR_HEIGHT);
		barStyle.direction = haxeon.ui.LayoutStyle.LayoutDirection.LeftToRight;
		barStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
		barStyle.childGap = 5.0;
		barStyle.padding = new Insets(6.0, 3.0, 6.0, 3.0);
		barStyle.background = barBg;
		rows.push(new Keyed("bar", new Row([
			new Keyed("left-keys", leftScroll),
			sendKey
		], barStyle)));

		var wrapperStyle = new LayoutStyle();
		wrapperStyle.width = LayoutAxis.stretch();
		wrapperStyle.height = LayoutAxis.fit();
		return new Column(rows, wrapperStyle).build(context);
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
		handleKey(new UiEvent(UiEventKind.KeyDown, targetNode.id, 0.0, 0.0, 0.0, 0.0, 0, key, modifiers), false);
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
		}) catch (_:Dynamic) {}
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

	inline function paintRowFills(canvas:Canvas, entry:TerminalRow, y:Float):Void {
		var fills = entry.fills;
		if (fills.length == 0) return;
		for (fill in fills) {
			var w = (fill.end - fill.start) * cellWidth;
			if (w <= 0.0) continue;
			canvas.save();
			canvas.translate(8.0 + fill.start * cellWidth, y);
			canvas.fillRectIfPositive(new Rect(0.0, 0.0, w, rowHeight), fill.color);
			canvas.restore();
		}
	}

	inline function paintRowText(canvas:Canvas, entry:TerminalRow, width:Float, y:Float):Void {
		if (entry.text.length == 0) return;
		if (entry.grid) {
			canvas.save();
			canvas.clip(new Rect(0.0, y, width, rowHeight));
			canvas.drawText(entry.layout, 8.0, y + entry.textOffsetY);
			canvas.restore();
		} else {
			canvas.drawText(entry.layout, 8.0, y + entry.textOffsetY);
		}
	}

	function paintCursorAt(canvas:Canvas, y:Float):Void {
		var x = 8.0 + cursorColumn * cellWidth;
		if (focused) {
			canvas.fillRectIfPositive(new Rect(x, y + rowHeight - 2.0, cellWidth, 2.0), palette.cursor);
		} else {
			var cw = cursorOutlineWidth * cellWidth;
			canvas.fillRectIfPositive(new Rect(x, y, cw, 1.0), cursorOutlineColor);
			canvas.fillRectIfPositive(new Rect(x, y + rowHeight - 1.0, cw, 1.0), cursorOutlineColor);
			canvas.fillRectIfPositive(new Rect(x, y + 1.0, 1.0, rowHeight - 2.0), cursorOutlineColor);
			canvas.fillRectIfPositive(new Rect(x + cw - 1.0, y + 1.0, 1.0, rowHeight - 2.0), cursorOutlineColor);
		}
	}

	/** Paints all visible rows (plus optional bottom peek row) in 3 batched passes onto a single retained canvas. */
	function paintGrid(canvas:Canvas, width:Float, visibleRows:Int, skipTop:Int = -1, skipBottom:Int = -1):Void {
		if (visibleRows <= 0 || renderedRows.length == 0) return;
		var count = visibleRows < renderedRows.length ? visibleRows : renderedRows.length;
		var peek:Null<TerminalRow> = count < renderedRows.length
			? renderedRows[count]
			: (hasBottomPeek && renderedScrollback > 0 ? bottomPeekRow : null);
		var skipping = skipTop >= 0 && skipBottom >= skipTop;
		// Pass 1: Batched background and selection fills (terminal-backdrop already fills background).
		for (row in 0...count) {
			if (skipping && row >= skipTop && row <= skipBottom) continue;
			paintRowFills(canvas, renderedRows[row], row * rowHeight);
		}
		if (peek != null && !skipping) paintRowFills(canvas, peek, count * rowHeight);
		// Pass 2: Text (clip only grid-positioned rows so oversized fallback symbols never bleed into neighbors).
		for (row in 0...count) {
			if (skipping && row >= skipTop && row <= skipBottom) continue;
			paintRowText(canvas, renderedRows[row], width, row * rowHeight);
		}
		if (peek != null && !skipping) paintRowText(canvas, peek, width, count * rowHeight);
		// Pass 3: Cursor.
		if (cursorMode != 1 && cursorRow >= 0 && (cursorRow < count || (cursorRow == count && peek != null && !skipping))) {
			if (!(skipping && cursorRow >= skipTop && cursorRow <= skipBottom))
				paintCursorAt(canvas, cursorRow * rowHeight);
		}
	}

	/** Paints the sliding TUI content band + departing edge rows at fixed local coordinates (moved by TerminalBandPlacer). */
	function paintBand(canvas:Canvas, width:Float, bandTop:Int, bandBottom:Int, edgeCount:Int, edgeSide:Int):Void {
		if (renderedRows.length == 0 || bandBottom < bandTop) return;
		var top = bandTop < 0 ? 0 : bandTop;
		var bottom = bandBottom >= renderedRows.length ? renderedRows.length - 1 : bandBottom;
		var edges = edgeCount < tuiEdgePool.length ? edgeCount : tuiEdgePool.length;
		var bandRows = bottom - top + 1;
		var contentOffsetRows = edgeSide < 0 ? edges : 0;
		var edgeOffsetRows = edgeSide < 0 ? 0 : bandRows;
		// Pass 1: Fills.
		for (i in 0...edges) paintRowFills(canvas, tuiEdgePool[i], (edgeOffsetRows + i) * rowHeight);
		for (row in top...bottom + 1) paintRowFills(canvas, renderedRows[row], (contentOffsetRows + row - top) * rowHeight);
		// Pass 2: Text.
		for (i in 0...edges) paintRowText(canvas, tuiEdgePool[i], width, (edgeOffsetRows + i) * rowHeight);
		for (row in top...bottom + 1) paintRowText(canvas, renderedRows[row], width, (contentOffsetRows + row - top) * rowHeight);
		// Pass 3: Cursor if inside band.
		if (cursorMode != 1 && cursorRow >= top && cursorRow <= bottom) {
			paintCursorAt(canvas, (contentOffsetRows + cursorRow - top) * rowHeight);
		}
	}

	/** The scope's body: the rows as they are now. Reads only what invalidate() covers, plus what a root build changes. */
	function buildRows(context:BuildContext):ViewRoot {
		var highlight = focused ? context.theme.textSelection : context.theme.textSelectionInactive;
		if (selectionColor != highlight) { selectionColor = highlight; selectionPaintChanged = true; }
		var terminalTop = showControlNotice() ? controlBarHeight() + 4.0 : 4.0;
		var availableHeight = Math.max(0.0, resolvedHeight - terminalTop - bottomInset());
		var synchronized = resolvedHeight > 0 && (remoteBackend == null || remoteBackend.isSynchronized());
		var estVisible = synchronized ? Std.int(Math.max(0, Math.ceil(availableHeight / rowHeight))) : 0;
		visibleRowCount = renderedRows.length > 0 ? Std.int(Math.min(renderedRows.length, estVisible)) : estVisible;
		if (!closed) refreshRows(false);
		rowsDirtyForBuild = false;
		// Remote observers retain the sender's grid; build only rows intersecting our viewport.
		var visibleRows = synchronized ? Std.int(Math.min(renderedRows.length, estVisible)) : 0;
		visibleRowCount = visibleRows;
		var gridClipHeight = visibleRows > 0 ? Math.min(availableHeight, visibleRows * rowHeight) : 0.0;
		var bandLive = tuiBandActive() && visibleRows > 0 && tuiBandBottom < visibleRows && renderedScrollback == 0;
		var skipTop = bandLive ? tuiBandTop : -1;
		var skipBottom = bandLive ? tuiBandBottom : -1;
		var gridStyle = new LayoutStyle();
		gridStyle.width = LayoutAxis.grow();
		gridStyle.height = pinchActive ? LayoutAxis.grow() : LayoutAxis.fixed(gridClipHeight);
		gridStyle.clipVertical = true;
		gridStyle.clipHorizontal = true;
		if (pinchActive && pinchScale != 1.0) {
			gridStyle.transform = Transform2D.scale(pinchScale, pinchScale);
			gridStyle.transformOriginX = 0.0;
			gridStyle.transformOriginY = 0.0;
		}
		var gridChildren:Array<StackChild> = [
			new StackChild("grid-canvas", new TerminalGridView(this, gridContentRevision, visibleRows, focusGeneration, skipTop, skipBottom, rowHeight), 0.0, 0.0, 0,
				LayoutAxis.grow(), LayoutAxis.fixed((visibleRows + 1) * rowHeight))
		];
		if (bandLive) {
			var bandHeight = (tuiBandBottom - tuiBandTop + 1) * rowHeight;
			var bandClipStyle = new LayoutStyle();
			bandClipStyle.width = LayoutAxis.grow();
			bandClipStyle.height = LayoutAxis.fixed(bandHeight);
			bandClipStyle.clipVertical = true;
			bandClipStyle.clipHorizontal = true;
			var bandView = new TerminalBandView(this, gridContentRevision, tuiBandTop, tuiBandBottom, tuiEdgeCount, tuiBandEdgeSide, tuiBandCanvasHeight, focusGeneration);
			var bandStack = new Stack([
				new StackChild("band-canvas", bandView, 0.0, 0.0, 0, LayoutAxis.grow(), LayoutAxis.fixed(tuiBandCanvasHeight))
			], bandClipStyle);
			gridChildren.push(new StackChild("band", bandStack, 0.0, tuiBandTop * rowHeight, 1,
				LayoutAxis.grow(), LayoutAxis.fixed(bandHeight)));
		}
		var layers:Array<StackChild> = [
			new StackChild("grid", new Stack(gridChildren, gridStyle), 0.0, 0.0, 0,
				LayoutAxis.grow(), pinchActive ? LayoutAxis.grow() : LayoutAxis.fixed(gridClipHeight)),
			new StackChild("scrollbar", new TerminalScrollbarView(this), 0.0, 0.0, 2)
		];
		var tokens = context.theme.tokens;
		// Floating Jump-to-Bottom FAB on touch hosts whenever scrolled up in scrollback (rows scope only, zero requestFrame).
		if (touchKeys && !closed && session.emulator.scrollback(-1).current > 0) {
			var fabStyle = new LayoutStyle();
			fabStyle.width = LayoutAxis.fit(88.0);
			fabStyle.height = LayoutAxis.fixed(44.0);
			fabStyle.padding = new Insets(14.0, 0.0, 14.0, 0.0);
			fabStyle.radius = CornerRadii.all(22.0);
			var fabLabel = new Text("\u2193 Latest", null, tokens.textOnAccent,
				new haxeon.ui.core.TextStyleOverride(null, Length.px(13), null, null, null, TextWrap.None, haxeon.ui.TextStyle.TextAlignment.Center, null, null, tokens.textOnAccent));
			var fab = new TouchKeyButton("\u2193 Latest", fabStyle, function() {
				resetScrollToBottom();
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
				passthrough.modify(new Column([new Keyed("fab", stopBubble.modify(fab))], holderStyle)),
				0.0, 0.0, 5, LayoutAxis.grow(), LayoutAxis.grow()));
		}
		// Transient pinch-to-zoom HUD pill ("13 pt").
		if (pinchActive) {
			var pillStyle = new LayoutStyle();
			pillStyle.padding = new Insets(14.0, 8.0, 14.0, 8.0);
			pillStyle.background = Color.rgba(0.08, 0.09, 0.11, 0.88);
			pillStyle.radius = CornerRadii.all(18.0);
			var hudLabel = new Text(pinchPreviewFontSize + " pt", pillStyle, Color.rgba(1.0, 1.0, 1.0, 1.0),
				new haxeon.ui.core.TextStyleOverride(null, Length.px(15), null, null, null, TextWrap.None, haxeon.ui.TextStyle.TextAlignment.Center, null, null, Color.rgba(1.0, 1.0, 1.0, 1.0)));
			var centerStyle = new LayoutStyle();
			centerStyle.width = LayoutAxis.stretch();
			centerStyle.height = LayoutAxis.stretch();
			centerStyle.childAlignX = haxeon.ui.LayoutStyle.LayoutAlignmentX.Center;
			centerStyle.childDistribution = haxeon.ui.LayoutStyle.LayoutDistribution.Center;
			var passthrough = new RootModifier();
			passthrough.hitTestSelf = false;
			layers.push(new StackChild("pinch-hud",
				passthrough.modify(new Column([new Keyed("pill", hudLabel)], centerStyle)),
				0.0, 0.0, 8, LayoutAxis.grow(), LayoutAxis.grow()));
		}
		// Long-press touch selection action bar (Copy | Copy line | Expand | Cancel).
		if (touchSelectionActive && hasSelection) {
			function selButton(btnKey:String, btnLabel:String, primaryBtn:Bool, action:Void->Void):Keyed {
				var st = new LayoutStyle();
				st.width = LayoutAxis.fit(56.0);
				st.height = LayoutAxis.fixed(44.0);
				st.padding = new Insets(12.0, 0.0, 12.0, 0.0);
				st.radius = CornerRadii.all(8.0);
				var tc = primaryBtn ? tokens.textOnAccent : tokens.textPrimary;
				var lv = new Text(btnLabel, null, tc,
					new haxeon.ui.core.TextStyleOverride(null, Length.px(13), null, null, null, TextWrap.None, haxeon.ui.TextStyle.TextAlignment.Center, null, null, tc));
				return new Keyed(btnKey, new TouchKeyButton(btnLabel, st, action, "terminal-sel-" + btnKey, false, lv, btnLabel,
					false, null, primaryBtn ? ButtonVariant.Primary : ButtonVariant.Secondary, true));
			}
			var barStyle = new LayoutStyle();
			barStyle.width = LayoutAxis.fit();
			barStyle.height = LayoutAxis.fixed(52.0);
			barStyle.padding = new Insets(6.0, 4.0, 6.0, 4.0);
			barStyle.childGap = 6.0;
			barStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
			barStyle.background = tokens.surfaceRaised;
			barStyle.radius = CornerRadii.all(12.0);
			var selBar = new Row([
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
				passthrough.modify(new Column([new Keyed("bar", stopBubble.modify(selBar))], holderStyle)),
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
		return context.build(new Stack(layers, fill), caret);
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
	public function build(context:BuildContext):ViewRoot {
		// Resize before creating row painters; painting must not invalidate this frame.
		resizeToViewport(resolvedWidth, resolvedHeight);
		var fill = new LayoutStyle();
		fill.width = LayoutAxis.grow();
		fill.height = LayoutAxis.grow();
		fill.background = background;
		var terminalNode:Null<RenderNode> = null;
		var columnItems:Array<Keyed> = [];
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
			var status = new haxeon.ui.widgets.text.MiddleEllipsisText(controlStatusText, false,
				haxeon.ui.core.TextStyleOverride.text(Length.px(ExosuitPalette.WORKBENCH_TEXT_SIZE)));
			var hint = new haxeon.ui.widgets.overlays.Tooltip(status,
				new haxeon.ui.widgets.text.Text(controlStatusText), placement: haxeon.ui.widgets.overlays.Tooltip.TooltipPlacement.Below,
				fillAnchor: true, onlyWhenTruncated: true);
			var controls:Array<Keyed> = [new Keyed("status",hint)];
			if (controlActionText.length > 0) {
				var buttonStyle = new LayoutStyle();
				buttonStyle.height = LayoutAxis.fixed(touchKeys ? 44.0 : CONTROL_BAR_HEIGHT - 2);
				buttonStyle.padding = new haxeon.ui.Insets(touchKeys ? 12 : 8, 0, touchKeys ? 12 : 8, 0);
				var action = new haxeon.ui.widgets.controls.Button(controlActionText == "Restart Terminal" ? (remoteBackend.resumesConversation() ? "Resume" : "Restart") : controlActionText, buttonStyle, function() {
					remoteBackend.activateControl();syncControlLayout();
					// A focus request is applied by a full build only.
					if (terminalNode != null) context.requestFocusAfterLayout(terminalNode.id);
					requestFrame();
				}, variant: haxeon.ui.widgets.controls.Button.ButtonVariant.Secondary, accessibilityLabel: controlActionText, styleId: "terminal-control-action");
				controls.push(new Keyed("action",action));
				if (controlDeclineText.length > 0) {
					var decline = new haxeon.ui.widgets.controls.Button(controlDeclineText, buttonStyle, function() {
						remoteBackend.declineControl();syncControlLayout();requestFrame();
					}, variant: haxeon.ui.widgets.controls.Button.ButtonVariant.Secondary, accessibilityLabel: controlDeclineText, styleId: "terminal-control-decline");
					controls.push(new Keyed("decline",decline));
				}
			}
			columnItems.push(new Keyed("control-strip", new haxeon.ui.widgets.layout.Row(controls, controlStyle)));
		}
		var rowsAreaStyle = new LayoutStyle();
		rowsAreaStyle.width = LayoutAxis.grow();
		rowsAreaStyle.height = LayoutAxis.grow();
		var backdrop = new CanvasView(function(canvas:Canvas, geometry) {
			canvas.fillRectIfPositive(new Rect(0.0, 0.0, geometry.width, geometry.height), background);
		}, rowsAreaStyle, "Terminal", true);
		var rowsStack = new Stack([
			new StackChild("background", backdrop, 0.0, 0.0, 0, LayoutAxis.grow(), LayoutAxis.grow()),
			new StackChild("rows", rowsScope(), 0.0, 4.0, 1, LayoutAxis.grow(), LayoutAxis.grow())
		], rowsAreaStyle);
		columnItems.push(new Keyed("rows-area", rowsStack));
		var terminalTop = showControlNotice() ? barHeight + 4.0 : 4.0;
		pasteContext = context;
		if (touchKeys) {
			columnItems.push(new Keyed("touch-keys", touchKeysScope()));
		}
		// The pane's own root, around its column: the focus target, which carries the shortcut filter and the input
		// handlers (a Column's root is the Column's to change).
		var node = context.createNode(context.rootId("terminal-pane-root"), haxeon.ui.core.RenderNode.LayoutVisualKind.Box, fill);
		node.add(new Column(columnItems, fill).build(context));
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
					bounds.y + terminalTop + Math.max(0, cursorRow) * rowHeight + subRowOffsetY,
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
				if (!Math.isFinite(delta)) return false;
				stopSmoothScroll();
				stopFling();
				syncScrollWithEmulator();
				var maxPx = scrollTotal * rowHeight;
				var nextPx = Math.max(0.0, Math.min(maxPx, scrollPx - delta));
				if (nextPx == scrollPx) return false;
				var prevSb = lastScrollback;
				applyScrollPx(nextPx);
				targetScrollPx = scrollPx;
				selectionMoved = true;
				if (lastScrollback != prevSb) {
					refreshRows(false);
					invalidate();
				}
				return true;
			});
		node.on(UiEventKind.PointerDown, function(event) {
			if (closed) return;
			if (tuiBandActive()) { stopTuiBand(); invalidate(); }
			if (showControlNotice() && event.localY >= 0 && event.localY < controlBarHeight()) return;
			if (bottomInset() > 0 && event.localY >= resolvedHeight - bottomInset()) return;
			if (isTouch(event)) {
				var wasFlinging = flingAnimation.active;
				if (wasFlinging) stopFling();
				if (smoothScrollAnimation.active) stopSmoothScroll();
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
					var deltaY = event.y - touchLastY;
					if ((session.emulator.mouseMode() != 0 || session.emulator.alternateScreen()) && canSendInput()) {
						touchRemainder += deltaY;
						var lines = Std.int(touchRemainder / rowHeight);
						if (lines != 0) {
							touchRemainder -= lines * rowHeight;
							touchScroll(lines, event);
						}
					} else if (deltaY != 0.0 && Math.isFinite(deltaY)) {
						stopSmoothScroll();
						syncScrollWithEmulator();
						applyScrollPx(scrollPx + deltaY);
						targetScrollPx = scrollPx;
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
						refreshRows(true);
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
				if (wasMoved && !closed && ((session.emulator.mouseMode() == 0 && !session.emulator.alternateScreen()) || !canSendInput())) {
					if (isUp) {
						syncScrollWithEmulator();
						var now = PlatformClock.now();
						touchVelocity.add(now, event.x, event.y);
						touchVelocity.compute(now);
						var vel = touchVelocity.velocityY;
						var maxPx = scrollTotal * rowHeight;
						var canFling = scrollTotal > 0 && Math.isFinite(vel)
							&& Math.abs(vel) >= TerminalFlingAnimation.MIN_VELOCITY
							&& !((vel < 0.0 && scrollPx <= 0.0) || (vel > 0.0 && scrollPx >= maxPx));
						if (canFling) {
							stopSmoothScroll();
							flingAnimation.start(vel);
							flingHandle = context.animations.track(flingAnimation);
						}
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
						var needSync = context.requestFocus(node.id) && !focused;
						if (needSync) setFocused(true);
						context.textInput.activate(node.id);
						if (needSync) syncTextInput();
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
				else if (event.kind != UiEventKind.PointerCancel && (copyOnSelect || selectionCopiesOnRelease)) {
					if (copySelection(context.clipboard)) reportCopyNotice("Copied to clipboard");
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
				// Windows emits WM_CHAR for control chords like Ctrl+Backspace (0x7f) and Shift+Enter (0x0d);
				// KeyDown already encoded those keys, so ignore single C0/DEL control bytes here.
				if (event.text.length == 1) {
					var code = event.text.charCodeAt(0);
					if (code < 32 || code == 127) { event.preventDefault(); return; }
				}
				suppressedCommit = null;
				prepareInput();
				sendTyped(event.text);
				event.preventDefault();
			}
		});
		node.on(UiEventKind.TextEdit, function(event:UiEvent) {
			var edit:Null<TextEdit> = switch (event.data) {
				case null: null;
				case Composition(value): value;
				default: null;
			};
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
					// Windows sends Backspace/Delete as both a key event and a text-edit transaction;
					// handleKey already owns deletion so applying this would emit a duplicate DEL byte.
					if (Sys.systemName() == "Windows") { event.preventDefault(); return; }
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
				if (copySelection(context.clipboard)) reportCopyNotice("Copied to clipboard");
				event.preventDefault();
				return;
			}
			var chord = event.modifiers & (UiModifier.Control | UiModifier.Shift | UiModifier.Alt | UiModifier.Super);
			// A terminal that takes no input (ended, read only) has no use for ^C: copy instead.
			// When text is actively selected in a live terminal, Ctrl+C also copies and clears the selection
			// (a subsequent Ctrl+C with no selection sends ^C as usual).
			if (event.key == UiKey.C && chord == UiModifier.Control) {
				if (!canSendInput() || session.status != "running") {
					if (copySelection(context.clipboard)) reportCopyNotice("Copied to clipboard");
					event.preventDefault();
					return;
				}
				if (hasSelection && copySelection(context.clipboard)) {
					reportCopyNotice("Copied to clipboard");
					clearSelection();
					event.preventDefault();
					return;
				}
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
			if (closed || !Math.isFinite(event.deltaY) || event.deltaY == 0) return;
			var wantsWheel = session.emulator.mouseMode() != 0 || session.emulator.alternateScreen();
			if (!event.modifiers.contains(UiModifier.Shift) && wantsWheel && canSendInput()) {
				var now = PlatformClock.now();
				var idleGap = now - lastMouseWheelInputAt > 0.25;
				if (idleGap || (mouseWheelRemainder * event.deltaY < 0.0)) mouseWheelRemainder = 0.0;
				lastMouseWheelInputAt = now;
				var sent = false;
				var accepted = true;
				var clicks = 0;
				// On macOS, a single slow discrete wheel notch arrives as ±4.0 px (0.1 * 40). Emit 1 click on the
				// leading edge after an idle gap so discrete wheels never get swallowed, while continuous trackpad
				// streams accumulate against MOUSE_WHEEL_NOTCH (40 px).
				if (idleGap && Sys.systemName() == "Mac" && Math.abs(event.deltaY) >= 3.5 && Math.abs(event.deltaY) < MOUSE_WHEEL_NOTCH) {
					var dir = event.deltaY < 0.0 ? -1 : 1;
					if (reportMouse(event, dir < 0 ? 64 : 65, 1)) {
						sent = true;
						clicks = 1;
						lastMouseWheelAt = now;
						lastMouseWheelDir = dir;
					} else {
						accepted = false;
					}
				} else {
					mouseWheelRemainder += event.deltaY;
					while (clicks < 12 && Math.abs(mouseWheelRemainder) >= MOUSE_WHEEL_NOTCH) {
						var dir = mouseWheelRemainder < 0.0 ? -1 : 1;
						mouseWheelRemainder -= dir * MOUSE_WHEEL_NOTCH;
						if (reportMouse(event, dir < 0 ? 64 : 65, 1)) {
							sent = true;
							clicks++;
							lastMouseWheelAt = now;
							lastMouseWheelDir = dir;
						} else {
							accepted = false;
							mouseWheelRemainder = 0.0;
							break;
						}
					}
					if (clicks >= 12) mouseWheelRemainder = 0.0;
				}
				if (sent || (accepted && Math.abs(mouseWheelRemainder) > 0.0)) {
					event.preventDefault();
					event.stopPropagation();
					return;
				}
			}
			mouseWheelRemainder = 0.0;
			stopFling();
			syncScrollWithEmulator();
			var maxPx = scrollTotal * rowHeight;
			if (maxPx <= 0.0) {
				event.preventDefault();
				return;
			}
			var deltaPx = -event.deltaY;
			// Direction reversal discards prior pending target, matching ScrollController.
			var base = (deltaPx * (targetScrollPx - scrollPx) < 0.0) ? scrollPx : targetScrollPx;
			var nextTarget = Math.max(0.0, Math.min(maxPx, base + deltaPx));
			if (Math.abs(nextTarget - scrollPx) < 0.5) {
				if (nextTarget != targetScrollPx) {
					targetScrollPx = nextTarget;
					applyScrollPx(nextTarget);
					stopSmoothScroll();
				}
			} else {
				targetScrollPx = nextTarget;
				smoothScrollAnimation.start();
				smoothScrollHandle = context.animations.track(smoothScrollAnimation);
			}
			event.preventDefault();
		});
		return node;
	}

	function pointerCell(event:UiEvent):{column:Int, row:Int} return cellAt(event.localX, event.localY);

	function cellAt(x:Float, y:Float):{column:Int, row:Int} {
		var column = Std.int(Math.floor((x - 8.0) / cellWidth));
		var top = showControlNotice() ? controlBarHeight() + 4.0 : 4.0;
		var row = Std.int(Math.floor((y - top - subRowOffsetY) / rowHeight));
		column = Std.int(Math.max(0, Math.min(session.emulator.columns() - 1, column)));
		row = Std.int(Math.max(0, Math.min(session.emulator.rows() - 1, row)));
		return {column: column, row: row};
	}

	function prepareInput():Void {
		selectionGesture.cancel();
		clearSelection();
		resetScrollToBottom();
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
	/** Optional immediate callback for informational copy notices (e.g. auto-copy on selection). */
	public var onCopyNotice:Null<String->Void> = null;
	/** Pending informational copy notice when `onCopyNotice` is not set, drained by the host on poll. */
	var copyNotice:Null<String> = null;

	/** Returns and clears any pending non-fatal input notice (such as an oversized paste refusal). */
	public function takeInputNotice():Null<String> {
		var notice = inputNotice;
		inputNotice = null;
		return notice;
	}

	/** Returns and clears any pending informational copy notice (such as auto-copy on selection). */
	public function takeCopyNotice():Null<String> {
		var notice = copyNotice;
		copyNotice = null;
		return notice;
	}

	function reportCopyNotice(message:String):Void {
		var notify = onCopyNotice;
		if (notify != null) notify(message);
		else copyNotice = message;
		requestFrame();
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

	/**
		Win32 input-mode key record (`DECSET 9001`, `ESC [ Vk ; Sc ; Uc ; Kd ; Cs ; Rc _`) matching Windows Terminal, or
		null when legacy / CSI u encoding should be used. Handles Escape, modified Backspace, and modified navigation/
		editing keys when ConPTY requests Win32 key events; modified Enter is handled via `encodeModifiedControlKey`
		(CSI u / Alt+CR) because Windows inbox ConPTY flattens Win32 modified-Enter records to plain CR in VT input mode.
	**/
	static function encodeWin32Key(key:UiKey, modifiers:UiModifier):Null<String> {
		var chord = modifiers & (UiModifier.Control | UiModifier.Shift | UiModifier.Alt | UiModifier.Super);
		if (chord.contains(UiModifier.Super)) return null;
		var cs = (chord.contains(UiModifier.Shift) ? 16 : 0)
			| (chord.contains(UiModifier.Alt) ? 2 : 0)
			| (chord.contains(UiModifier.Control) ? 8 : 0);
		inline function record(vk:Int, sc:Int, uc:Int, state:Int):String
			return '\x1b[$vk;$sc;$uc;1;$state;1_\x1b[$vk;$sc;$uc;0;$state;1_';
		if (key == UiKey.Escape && cs == 0)
			return record(27, 1, 27, 0);
		if (key == UiKey.Backspace && cs != 0) {
			// Match Windows ToUnicodeEx: Ctrl+Backspace -> DEL (127), Ctrl+Shift/Alt+Backspace -> 0, Shift/Alt+Backspace -> BS (8).
			var uc = chord.contains(UiModifier.Control)
				? (chord == UiModifier.Control ? 127 : 0)
				: 8;
			return record(8, 14, uc, cs);
		}
		if (cs != 0) {
			// ENHANCED_KEY (0x0100 = 256) matches Windows Terminal for extended navigation/editing keys.
			var enhanced = cs | 256;
			return switch key {
				case UiKey.Left: record(37, 75, 0, enhanced);
				case UiKey.Up: record(38, 72, 0, enhanced);
				case UiKey.Right: record(39, 77, 0, enhanced);
				case UiKey.Down: record(40, 80, 0, enhanced);
				case UiKey.Home: record(36, 71, 0, enhanced);
				case UiKey.End: record(35, 79, 0, enhanced);
				case UiKey.Delete: record(46, 83, 0, enhanced);
				case UiKey.Insert: record(45, 82, 0, enhanced);
				case UiKey.PageUp: record(33, 73, 0, enhanced);
				case UiKey.PageDown: record(34, 81, 0, enhanced);
				default: null;
			};
		}
		return null;
	}

	/**
		Modified Enter / Backspace encoding. Modified Enter always uses CSI u (or ESC CR for Alt+Enter) because
		Windows inbox ConPTY flattens Win32 modified-Enter records to plain CR in VT input mode. Modified Backspace
		uses Kitty CSI u (`ESC [ 127 ; <m> u`, or `:1u` with event types) whenever the application enabled Kitty
		keyboard disambiguation or report-all-keys (`CSI > Ps u`), because ConPTY translates Win32 Ctrl+Backspace
		to plain BS (`0x08`) in VT input mode (breaking whole-word delete in `agy`, `opencode`, etc.). Without Kitty
		keyboard mode, non-Win32 terminals fall back to legacy BS (`0x08`) for Ctrl+Backspace and ESC DEL for
		Alt+Backspace.
	**/
	static function encodeModifiedControlKey(key:UiKey, modifiers:UiModifier, keyboardFlags:Int = 0):Null<String> {
		var chord = modifiers & (UiModifier.Control | UiModifier.Shift | UiModifier.Alt | UiModifier.Super);
		if (chord.isEmpty() || chord.contains(UiModifier.Super)) return null;
		if (key == UiKey.Enter) {
			if (chord == UiModifier.Alt) return "\x1b\r";
			var parameter = 1 + (chord.contains(UiModifier.Shift) ? 1 : 0) + (chord.contains(UiModifier.Alt) ? 2 : 0)
				+ (chord.contains(UiModifier.Control) ? 4 : 0);
			return "\x1b[13;" + parameter + "u";
		}
		if (key == UiKey.Backspace) {
			if ((keyboardFlags & (1 | 8)) != 0) {
				var parameter = 1 + (chord.contains(UiModifier.Shift) ? 1 : 0) + (chord.contains(UiModifier.Alt) ? 2 : 0)
					+ (chord.contains(UiModifier.Control) ? 4 : 0);
				var eventType = (keyboardFlags & 2) != 0 ? ":1" : "";
				return "\x1b[127;" + parameter + eventType + "u";
			}
			if (chord == UiModifier.Control) return "\x08";
			if (chord == UiModifier.Alt) return "\x1b\x7f";
		}
		return null;
	}

	/**
		Whether modified Backspace should be encoded as Kitty CSI u: when the emulator reports Kitty disambiguation or
		report-all-keys, OR when the terminal is an `antigravity` (`agy`) / `opencode` harness (which always run in Kitty
		keyboard mode, even if reattached via an older PTSMVTS v2 host snapshot that did not carry `keyboardFlags`).
	**/
	static function usesKittyBackspace(keyboardFlags:Int, provider:Null<String>):Bool
		return (keyboardFlags & (1 | 8)) != 0 || provider == "antigravity" || provider == "opencode";

	/** A to Z, which NativeKit numbers as their capital letters. */
	static inline function isLetter(key:UiKey):Bool
		return key.rawValue >= UiKey.A.rawValue && key.rawValue <= UiKey.Z.rawValue;

	function handleKey(event:UiEvent, clearSuppressed:Bool = true):Void {
		if (clearSuppressed) suppressedCommit = null;
		if (!canSendInput()) { event.preventDefault(); return; }
		var keyboardFlags = session.emulator.keyboardFlags();
		var kittyBackspace = usesKittyBackspace(keyboardFlags, remoteBackend == null ? null : remoteBackend.agentProviderName());
		var special:Null<String> = null;
		if (event.key == UiKey.Enter || (event.key == UiKey.Backspace && kittyBackspace)) {
			// Windows inbox ConPTY flattens Win32 modified-Enter records to plain CR and Win32
			// Ctrl+Backspace records to plain BS (0x08) in VT input mode. Sending CSI u directly
			// passes through ConPTY intact: always for modified Enter, and for modified Backspace
			// whenever Kitty keyboard mode is active (or on antigravity/opencode harnesses),
			// preserving Win32 key records for native console shells (pwsh, cmd) that have keyboardFlags == 0.
			special = encodeModifiedControlKey(event.key, event.modifiers,
				kittyBackspace && keyboardFlags == 0 ? 1 : keyboardFlags);
		} else if (session.emulator.win32InputMode()) {
			special = encodeWin32Key(event.key, event.modifiers);
		} else {
			// Ctrl+Backspace deletes a word (BS) outside win32-input-mode when Kitty mode is off.
			special = encodeModifiedControlKey(event.key, event.modifiers, 0);
		}
		if (special != null) {
			prepareInput();
			writeInput(Bytes.ofString(special));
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

	inline function devicePixelScale():Float {
		var ctx = pasteContext;
		if (ctx == null) return 1.0;
		var scale = ctx.environment.pixelDensity;
		return Math.isFinite(scale) && scale > 0.0 ? scale : 1.0;
	}

	inline function snapDeviceY(offset:Float):Float {
		var scale = devicePixelScale();
		return scale == Math.floor(scale) ? offset : Math.round(offset * scale) / scale;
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
		stopSmoothScroll();
		stopFling();
		stopTuiBand();
		session.resize(columns, rows);
		if (remoteBackend == null) {
			// Consume the local backend's ordered geometry event before rebuilding row painters.
			// A geometry-only change must not wait for the background output poll.
			session.pollEvents();
			// Re-render all rows now; waiting for PTY output leaves stale/missing rows while dragging. The build that
			// called this paints them; poll(), the other caller, invalidates the pane itself.
			refreshRows(true);
		}
		var sb = session.emulator.scrollback(-1);
		lastScrollback = sb.current;
		renderedScrollback = sb.current;
		scrollTotal = sb.total;
		scrollPx = targetScrollPx = sb.current * rowHeight;
		subRowOffsetY = 0.0;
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
		var writer = copyWriter;
		if (writer != null) writer(selected);
		else clipboard.writeText(selected);
		return true;
	}

	public function close():Void {
		if (closed) return;
		if (remoteBackend != null) remoteBackend.onControlChanged = null;
		stopSmoothScroll();
		stopFling();
		stopTuiBand();
		cancelLongPress();
		selectionDrag.dispose();
		closed = true;
		pasteContext = null;
		inputFailure = null;
		inputNotice = null;
		copyNotice = null;
		for (row in renderedRows) row.layout.dispose();
		renderedRows.truncate(0);
		if (bottomPeekRow != null) {
			bottomPeekRow.layout.dispose();
			bottomPeekRow = null;
		}
		hasBottomPeek = false;
		for (row in tuiEdgePool) row.layout.dispose();
		tuiEdgePool.truncate(0);
		prevRows.truncate(0);
		relocHashNext.truncate(0);
		relocSources.truncate(0);
		relocIds.truncate(0);
		relocHashes.truncate(0);
		relocUsed.truncate(0);
		scratchGrid.truncate(0);
		scratchInkRuns.truncate(0);
		session.close();
	}
}

/** The body a TerminalPane's scope runs: its rows, read under the scope's tracking. */
@:access(ui.TerminalPane)
private class TerminalRowsBody implements View {
	final pane:TerminalPane;

	public function new(pane:TerminalPane)
		this.pane = pane;

	public function build(context:BuildContext):ViewRoot
		return pane.buildRows(context);
}

/** The body of the touch-keys TrackedScope: toggling Ctrl/Alt/⋯ rebuilds only the bar. */
@:access(ui.TerminalPane)
private class TerminalTouchKeysBody implements View {
	final pane:TerminalPane;

	public function new(pane:TerminalPane)
		this.pane = pane;

	public function build(context:BuildContext):ViewRoot
		return pane.buildTouchKeys(context);
}

/** Exponential 120ms wheel smooth-scroll animation matching Haxeon's ScrollController curve. */
@:access(ui.TerminalPane)
private class TerminalSmoothScrollAnimation implements Animation {
	public static inline final DURATION:Float = 0.12;

	final pane:TerminalPane;
	public var active(default, null):Bool = false;

	public function new(pane:TerminalPane)
		this.pane = pane;

	public function start():Void {
		active = true;
	}

	public function stop():Void {
		active = false;
	}

	public function advance(deltaSeconds:Float):Bool {
		if (!active || pane.closed) {
			stop();
			return false;
		}
		if (deltaSeconds <= 0.0) return true;
		var remaining = Math.pow(0.01, deltaSeconds / DURATION);
		var next = pane.targetScrollPx + (pane.scrollPx - pane.targetScrollPx) * remaining;
		if (Math.abs(next - pane.targetScrollPx) < 0.5) {
			next = pane.targetScrollPx;
			pane.applyScrollPx(next);
			stop();
			return false;
		}
		pane.applyScrollPx(next);
		return true;
	}
}

/** Exponential 100ms band-shift glide animation for mouse-tracking TUIs (e.g. Claude Code). */
@:access(ui.TerminalPane)
private class TerminalTuiBandAnimation implements Animation {
	public static inline final DURATION:Float = 0.10;

	final pane:TerminalPane;
	public var active(default, null):Bool = false;

	public function new(pane:TerminalPane)
		this.pane = pane;

	public function start():Void {
		active = true;
	}

	public function stop():Void {
		active = false;
	}

	public function advance(deltaSeconds:Float):Bool {
		if (!active || pane.closed || !pane.tuiBandActive()) {
			stop();
			return false;
		}
		if (deltaSeconds <= 0.0) return true;
		var prevRounded = Math.round(pane.tuiBandOffsetY);
		var next = pane.tuiBandOffsetY * Math.pow(0.01, deltaSeconds / DURATION);
		if (Math.abs(next) < 0.5) {
			pane.stopTuiBand();
			pane.invalidate();
			return false;
		}
		pane.tuiBandOffsetY = next;
		if (Math.round(next) != prevRounded) {
			var ctx = pane.pasteContext;
			if (ctx != null) ctx.requestLayout();
			else pane.invalidate();
		}
		return true;
	}
}

/** Inertial touch-scroll fling animation matching Haxeon's ScrollController friction curve. */
@:access(ui.TerminalPane)
private class TerminalFlingAnimation implements Animation {
	public static inline final FLING_FRICTION:Float = 0.135;
	public static inline final MIN_VELOCITY:Float = 30.0;

	final pane:TerminalPane;
	public var active(default, null):Bool = false;
	var velocityY:Float = 0.0;

	public function new(pane:TerminalPane)
		this.pane = pane;

	public function start(initialVelocityY:Float):Void {
		if (!Math.isFinite(initialVelocityY)) {
			stop();
			return;
		}
		velocityY = initialVelocityY;
		active = Math.abs(velocityY) >= MIN_VELOCITY;
	}

	public function stop():Void {
		active = false;
		velocityY = 0.0;
	}

	public function advance(deltaSeconds:Float):Bool {
		if (!active || pane.closed) {
			stop();
			return false;
		}
		if ((pane.session.emulator.mouseMode() != 0 || pane.session.emulator.alternateScreen()) && pane.canSendInput()) {
			stop();
			return false;
		}
		if (deltaSeconds <= 0.0) return true;
		var decay = Math.pow(FLING_FRICTION, deltaSeconds);
		var travel = (1.0 - decay) / -Math.log(FLING_FRICTION);
		pane.applyScrollPx(pane.scrollPx + velocityY * travel);
		pane.targetScrollPx = pane.scrollPx;
		var maxPx = pane.scrollTotal * pane.rowHeight;
		// Stop cleanly when reaching the bottom (0) or top (maxPx) of scrollback.
		if ((velocityY < 0.0 && pane.scrollPx <= 0.0) || (velocityY > 0.0 && pane.scrollPx >= maxPx)) {
			stop();
			return false;
		}
		velocityY *= decay;
		if (Math.abs(velocityY) < MIN_VELOCITY) {
			stop();
			return false;
		}
		return true;
	}
}

/** Places the single retained terminal grid canvas at its sub-row pixel offset with fixed paint geometry. */
@:access(ui.TerminalPane)
private class TerminalGridPlacer implements LayoutPlacer {
	final pane:TerminalPane;

	public function new(pane:TerminalPane)
		this.pane = pane;

	public function place(parentWidth:Float, parentHeight:Float, out:LayoutPlacement):Void {
		out.x = 0.0;
		var offset = pane.lastScrollback == pane.renderedScrollback ? pane.subRowOffsetY : 0.0;
		out.y = pane.snapDeviceY(offset);
		out.width = parentWidth;
		out.height = (pane.visibleRowCount + 1) * pane.rowHeight;
		out.shown = pane.visibleRowCount > 0;
	}
}

/** Places the clipped TUI band-shift canvas at its animated pixel offset without repainting. */
@:access(ui.TerminalPane)
private class TerminalBandPlacer implements LayoutPlacer {
	final pane:TerminalPane;

	public function new(pane:TerminalPane)
		this.pane = pane;

	public function place(parentWidth:Float, parentHeight:Float, out:LayoutPlacement):Void {
		out.x = 0.0;
		var scale = pane.devicePixelScale();
		out.y = scale == Math.floor(scale)
			? Math.round(pane.tuiBandOffsetY) - pane.tuiBandPadTop
			: Math.round((pane.tuiBandOffsetY - pane.tuiBandPadTop) * scale) / scale;
		out.width = parentWidth;
		out.height = pane.tuiBandCanvasHeight;
		out.shown = pane.tuiBandActive();
	}
}

/** Places the translucent overlay scrollbar thumb on the right edge of the terminal viewport. */
@:access(ui.TerminalPane)
private class TerminalScrollbarPlacer implements LayoutPlacer {
	static inline final THUMB_WIDTH:Float = 6.0;
	static inline final INSET:Float = 4.0;
	static inline final MIN_THUMB_HEIGHT:Float = 24.0;

	final pane:TerminalPane;

	public function new(pane:TerminalPane)
		this.pane = pane;

	public function place(parentWidth:Float, parentHeight:Float, out:LayoutPlacement):Void {
		var total = pane.scrollTotal;
		var visible = pane.visibleRowCount;
		if (total <= 0 || visible <= 0 || parentHeight <= INSET * 2.0) {
			out.shown = false;
			out.x = 0.0;
			out.y = 0.0;
			out.width = 0.0;
			out.height = 0.0;
			return;
		}
		var trackHeight = Math.max(0.0, parentHeight - INSET * 2.0);
		var totalRows = total + visible;
		var thumbHeight = Math.min(trackHeight, Math.max(MIN_THUMB_HEIGHT, trackHeight * (visible * 1.0 / totalRows)));
		var maxPx = total * pane.rowHeight;
		var progress = maxPx > 0.0 ? Math.max(0.0, Math.min(1.0, 1.0 - pane.scrollPx / maxPx)) : 1.0;
		out.shown = true;
		out.width = THUMB_WIDTH;
		out.height = thumbHeight;
		out.x = Math.max(0.0, parentWidth - THUMB_WIDTH - INSET);
		out.y = INSET + progress * Math.max(0.0, trackHeight - thumbHeight);
	}
}

/** Single custom-painted canvas for all visible terminal rows, placed by TerminalGridPlacer. */
@:access(ui.TerminalPane)
private struct TerminalGridView implements haxeon.ui.core.Component implements Equatable {
	public static final Kind = new StyleType("terminal-grid");

	final pane:Shared<TerminalPane>;
	final revision:Int;
	final visibleRows:Int;
	final focusGeneration:Int;
	final skipTop:Int;
	final skipBottom:Int;
	final rowHeight:Float;

	public function new(pane:TerminalPane, revision:Int, visibleRows:Int, focusGeneration:Int, skipTop:Int,
			skipBottom:Int, rowHeight:Float) {
		this.pane = new Shared(pane);
		this.revision = revision;
		this.visibleRows = visibleRows;
		this.focusGeneration = focusGeneration;
		this.skipTop = skipTop;
		this.skipBottom = skipBottom;
		this.rowHeight = rowHeight;
	}

	public function kind():StyleType return Kind;

	public function body(context:BuildContext):ViewRoot {
		var p = pane.value;
		var style = new LayoutStyle();
		style.positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute;
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.fixed((visibleRows + 1) * rowHeight);
		var node = context.createNode(context.rootId("terminal-grid"), haxeon.ui.core.RenderNode.LayoutVisualKind.Custom, style);
		node.hitTestSelf = false;
		node.cachePolicy = CachePolicy.None;
		node.placer = p.gridPlacer;
		var rowCount = visibleRows;
		var sTop = skipTop;
		var sBot = skipBottom;
		node.onPaint(function(canvas:Canvas, geometry) {
			p.paintGrid(canvas, geometry.width, rowCount, sTop, sBot);
		});
		return node;
	}
}

/** Clipped sliding-band canvas for TUI smooth scroll interpolation, placed by TerminalBandPlacer. */
@:access(ui.TerminalPane)
private struct TerminalBandView implements haxeon.ui.core.Component implements Equatable {
	public static final Kind = new StyleType("terminal-band");

	final pane:Shared<TerminalPane>;
	final revision:Int;
	final bandTop:Int;
	final bandBottom:Int;
	final edgeCount:Int;
	final edgeSide:Int;
	final canvasHeight:Float;
	final focusGeneration:Int;

	public function new(pane:TerminalPane, revision:Int, bandTop:Int, bandBottom:Int, edgeCount:Int, edgeSide:Int,
			canvasHeight:Float, focusGeneration:Int) {
		this.pane = new Shared(pane);
		this.revision = revision;
		this.bandTop = bandTop;
		this.bandBottom = bandBottom;
		this.edgeCount = edgeCount;
		this.edgeSide = edgeSide;
		this.canvasHeight = canvasHeight;
		this.focusGeneration = focusGeneration;
	}

	public function kind():StyleType return Kind;

	public function body(context:BuildContext):ViewRoot {
		var p = pane.value;
		var style = new LayoutStyle();
		style.positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute;
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.fixed(canvasHeight);
		var node = context.createNode(context.rootId("terminal-band"), haxeon.ui.core.RenderNode.LayoutVisualKind.Custom, style);
		node.hitTestSelf = false;
		node.cachePolicy = CachePolicy.None;
		node.placer = p.bandPlacer;
		var bTop = bandTop;
		var bBot = bandBottom;
		var edges = edgeCount;
		var side = edgeSide;
		node.onPaint(function(canvas:Canvas, geometry) {
			p.paintBand(canvas, geometry.width, bTop, bBot, edges, side);
		});
		return node;
	}
}

/** Passive overlay scrollbar thumb placed by TerminalScrollbarPlacer. */
@:access(ui.TerminalPane)
private class TerminalScrollbarView implements View {
	final pane:TerminalPane;

	public function new(pane:TerminalPane)
		this.pane = pane;

	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute;
		style.width = LayoutAxis.fixed(6.0);
		style.height = LayoutAxis.fixed(24.0);
		style.background = Color.rgba(pane.foreground.red, pane.foreground.green, pane.foreground.blue, 0.28);
		style.radius = CornerRadii.all(3.0);
		var node = context.createNode(context.rootId("terminal-scrollbar"), haxeon.ui.core.RenderNode.LayoutVisualKind.Box, style);
		node.hitTestSelf = false;
		node.focusable = false;
		node.placer = pane.scrollbarPlacer;
		return node;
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

/** Zero-allocation open-addressed Int->Int index for relocateRows() (avoids Map<Int, Int> value boxing). */
private class RowIdIndex {
	var keys:Array<Int>;
	var values:Array<Int>;
	var stamps:Array<Int>;
	var generation:Int = 1;
	var mask:Int;
	var used:Int = 0;

	public function new(capacity:Int = 128) {
		var size = 16;
		while (size < capacity) size <<= 1;
		keys = [for (_ in 0...size) 0];
		values = [for (_ in 0...size) 0];
		stamps = [for (_ in 0...size) 0];
		mask = size - 1;
	}

	public function get(key:Int):Int {
		var slot = (key ^ (key >>> 15)) & mask;
		while (stamps[slot] == generation) {
			if (keys[slot] == key) return values[slot];
			slot = (slot + 1) & mask;
		}
		return -1;
	}

	public function set(key:Int, value:Int):Void {
		var slot = (key ^ (key >>> 15)) & mask;
		while (stamps[slot] == generation) {
			if (keys[slot] == key) {
				values[slot] = value;
				return;
			}
			slot = (slot + 1) & mask;
		}
		if ((used + 1) * 2 > mask + 1) {
			grow();
			set(key, value);
			return;
		}
		keys[slot] = key;
		values[slot] = value;
		stamps[slot] = generation;
		used++;
	}

	public function clear():Void {
		generation++;
		if (generation == 0) {
			generation = 1;
			for (i in 0...stamps.length) stamps[i] = 0;
		}
		used = 0;
	}

	function grow():Void {
		var oldKeys = keys, oldValues = values, oldStamps = stamps, oldGen = generation;
		var size = (mask + 1) * 2;
		keys = [for (_ in 0...size) 0];
		values = [for (_ in 0...size) 0];
		stamps = [for (_ in 0...size) 0];
		mask = size - 1;
		generation = 1;
		used = 0;
		for (i in 0...oldKeys.length) {
			if (oldStamps[i] == oldGen) set(oldKeys[i], oldValues[i]);
		}
	}
}

/** Keeps a wrapped control (such as a touch-key ScrollView) from stealing keyboard focus from the terminal. */
private class NonFocusableView implements View {
	final content:View;

	public function new(content:View) this.content = content;

	public function build(context:BuildContext):ViewRoot {
		var modifier = new haxeon.ui.core.RootModifier();
		modifier.focusable = false;
		return context.build(content, modifier);
	}
}
