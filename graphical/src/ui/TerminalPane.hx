package ui;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle.ParagraphStyle;
import haxeon.ui.Rect;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle.TextColorRange;
import haxeon.ui.TextStyle;
import haxeon.ui.TextStyle.TextWrap;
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
import haxeon.ui.widgets.layout.Stack;
import haxeon.ui.widgets.layout.Stack.StackChild;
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
	/** Height of the extra-keys row a touch host adds under the grid. */
	static inline final TOUCH_KEYS_HEIGHT:Float = 40.0;
	/** A finger moving this far (logical pixels) is a scroll, not a tap. */
	static inline final TOUCH_SLOP:Float = 10.0;
	/**
		A touch host (a phone) has no Esc, Tab, Ctrl or arrows on its keyboard: this adds a row of them under the grid, makes a
		finger drag scroll the history (or send wheel events to a program that asked for the mouse), and a tap bring the keyboard up.
		Desktop panes leave it off and are unchanged.
	**/
	public var touchKeys:Bool = false;
	/** The touch row's Enter key label (PhoneShell shows "Send"). */
	public var enterLabel:String = "\u23CE";
	/** Draw stand-ins for symbols the host's fonts lack (Android); see TerminalGlyphs. */
	public var substituteGlyphs:Bool = false;
	var ctrlSticky:Bool = false;
	/** Touch pointer ids are negative (the platform's own), so a separate flag says a finger is down. */
	var touchActive:Bool = false;
	var touchPointer:Int = 0;
	var touchStartY:Float = 0.0;
	var touchLastY:Float = 0.0;
	var touchRemainder:Float = 0.0;
	var touchMoved:Bool = false;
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
		foreground = palette.foreground;
		background = palette.background;
		cursorOutlineColor = foreground;
		syncDefaultColors();
		fonts = providedFonts == null ? terminalFonts() : providedFonts;
		updateFontSize();
		if (remoteBackend != null) syncControlLayout();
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

	/** Keep the normal writable terminal quiet; show states that need attention. */
	function showControlNotice():Bool
		return remoteBackend != null && remoteBackend.needsControlNotice();

	/** The strip is built outside the rows' scope, so its changes rebuild the view. */
	function syncControlLayout():Void {
		if (remoteBackend == null) return;
		var status = remoteBackend.controlStatus(), action = remoteBackend.controlAction();
		if (status != controlStatusText) {
			viewportHeight = -1; // The notice can appear or disappear without a viewport resize.
			controlStatusText = status;
			requestFrame();
		}
		if (action != controlActionText) {
			controlActionText = action;
			requestFrame();
		}
		var decline = remoteBackend.controlDeclineAction();
		if (decline != controlDeclineText) {
			controlDeclineText = decline;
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

	/** Typed text; with the sticky Ctrl of the extra-keys row set, one letter becomes its control character. */
	function sendTyped(text:String):Void {
		if (ctrlSticky) {
			ctrlSticky = false;
			requestFrame(); // the touch keys' Ctrl, outside the rows
			var code = text.length == 1 ? text.toUpperCase().charCodeAt(0) : 0;
			if (code >= 65 && code <= 90) {
				writeInput(Bytes.ofString(String.fromCharCode(code - 64)));
				return;
			}
		}
		try session.input(Bytes.ofString(text), false) catch (error:Dynamic) recordInputError(error);
	}

	static function isTouch(event:UiEvent):Bool return Std.isOfType(event.data, haxeon.ui.core.UiEvent.UiTouchData);

	function bottomInset():Float return touchKeys ? TOUCH_KEYS_HEIGHT + 4.0 : 0.0;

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

	function touchKeysStyle():LayoutStyle {
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.fixed(TOUCH_KEYS_HEIGHT);
		style.direction = haxeon.ui.LayoutStyle.LayoutDirection.LeftToRight;
		style.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
		style.childGap = 3;
		style.padding = new haxeon.ui.Insets(3, 2, 3, 2);
		style.background = Color.rgba(palette.foreground.red, palette.foreground.green, palette.foreground.blue, 0.10);
		return style;
	}

	/** Esc, Tab, Shift+Tab, a sticky Ctrl, arrows, Enter and Paste: what a phone keyboard lacks for shells and Claude Code. */
	function touchKeyButtons():Array<haxeon.ui.widgets.KeyedView> {
		var keys = [
			{id: "esc", label: "Esc"}, {id: "tab", label: "Tab"}, {id: "shift-tab", label: "S-Tab"}, {id: "ctrl", label: "Ctrl"},
			{id: "left", label: "\u2190"}, {id: "down", label: "\u2193"}, {id: "up", label: "\u2191"}, {id: "right", label: "\u2192"},
			{id: "paste", label: "Paste"}, {id: "enter", label: enterLabel}
		];
		var result:Array<haxeon.ui.widgets.KeyedView> = [];
		for (key in keys) {
			var style = new LayoutStyle();
			style.width = LayoutAxis.grow();
			style.height = LayoutAxis.fixed(TOUCH_KEYS_HEIGHT - 6.0);
			style.padding = new haxeon.ui.Insets(0, 0, 0, 0);
			var id = key.id;
			var labelView = new haxeon.ui.widgets.text.Text(key.label, null, null, new haxeon.ui.core.TextStyleOverride(null, 12, null, TextWrap.None, haxeon.ui.TextStyle.TextAlignment.Center, null, null, null));
			var button = new TouchKeyButton(key.label, style, function() touchKey(id), "touch-key-" + id, id == "ctrl" && ctrlSticky, labelView,
				id == "shift-tab" ? "Shift Tab" : key.label);
			result.push(new haxeon.ui.widgets.KeyedView(id, button));
		}
		return result;
	}

	function touchKey(id:String):Void {
		if (id == "ctrl") {
			ctrlSticky = !ctrlSticky;
			requestFrame(); // the touch keys' Ctrl, outside the rows
			return;
		}
		if (id == "paste") {
			pasteClipboard(false);
			return;
		}
		if (!canSendInput() || paneNode == null) return;
		var modifiers = ctrlSticky ? UiModifier.Control : UiModifier.empty();
		if (ctrlSticky) requestFrame(); // the touch keys' Ctrl, outside the rows
		ctrlSticky = false;
		if (id == "shift-tab") {
			// The terminfo back-tab, sent as is so no emulator mapping can turn it into a plain Tab.
			prepareInput();
			writeInput(Bytes.ofString("\x1b[Z"));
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
		handleKey(new UiEvent(UiEventKind.KeyDown, paneNode.id, 0.0, 0.0, 0.0, 0.0, 0, key, modifiers));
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
		var terminalTop = showControlNotice() ? CONTROL_BAR_HEIGHT + 4.0 : 4.0;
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
		var fill = new LayoutStyle();
		fill.width = LayoutAxis.grow();
		fill.height = LayoutAxis.grow();
		// The IME caret follows the cursor, which moves with the rows alone.
		var caret = new RootModifier();
		caret.onResolved(function(_) {
			var sync = textInputSync;
			if (sync != null) sync();
		});
		return context.build(new Stack("terminal-rows", rows, fill), caret);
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
		var backdrop = new CanvasView("terminal-backdrop", function(canvas:Canvas, geometry) {
			canvas.fillRectIfPositive(new Rect(0.0, 0.0, geometry.width, geometry.height), background);
		}, fill, "Terminal", true);
		var layers:Array<StackChild> = [new StackChild("background", backdrop, 0.0, 0.0, 0,
			LayoutAxis.grow(), LayoutAxis.grow())];
		var terminalNode:Null<RenderNode> = null;
		if (showControlNotice()) {
			var controlStyle = new LayoutStyle();
			controlStyle.width = LayoutAxis.grow();
			controlStyle.height = LayoutAxis.fixed(CONTROL_BAR_HEIGHT);
			controlStyle.direction = haxeon.ui.LayoutStyle.LayoutDirection.LeftToRight;
			controlStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
			controlStyle.childGap = 8;
			controlStyle.padding = new haxeon.ui.Insets(8, 1, 8, 1);
			controlStyle.background = Color.rgba(palette.cursor.red, palette.cursor.green, palette.cursor.blue, 0.12);
			var status = new haxeon.ui.widgets.text.MiddleEllipsisText("terminal-control-status",controlStatusText,false,
				haxeon.ui.core.TextStyleOverride.text(ExosuitPalette.WORKBENCH_TEXT_SIZE));
			var hint = new haxeon.ui.widgets.overlays.Tooltip("terminal-control-status-tip",status,
				new haxeon.ui.widgets.text.Text(controlStatusText), placement: haxeon.ui.widgets.overlays.Tooltip.TooltipPlacement.Below,
				fillAnchor: true, showWhen: function() return status.truncated);
			var controls:Array<haxeon.ui.widgets.KeyedView> = [new haxeon.ui.widgets.KeyedView("status",hint)];
			if (controlActionText.length > 0) {
				var buttonStyle = new LayoutStyle();
				buttonStyle.height = LayoutAxis.fixed(CONTROL_BAR_HEIGHT - 2);
				buttonStyle.padding = new haxeon.ui.Insets(8, 0, 8, 0);
				var action = new haxeon.ui.widgets.controls.Button(controlActionText == "Restart Terminal" ? (remoteBackend.resumesConversation() ? "Resume" : "Restart") : controlActionText,buttonStyle,function() {
					remoteBackend.activateControl();syncControlLayout();
					// A focus request is applied by a full build only.
					if (terminalNode != null) context.requestFocusAfterLayout(terminalNode.id);
					requestFrame();
				},"terminal-control-action",null,haxeon.ui.widgets.controls.Button.ButtonVariant.Secondary,null,null,null,null,null,null,null,null,null,controlActionText);
				controls.push(new haxeon.ui.widgets.KeyedView("action",action));
				if (controlDeclineText.length > 0) {
					var decline = new haxeon.ui.widgets.controls.Button(controlDeclineText,buttonStyle,function() {
						remoteBackend.declineControl();syncControlLayout();requestFrame();
					},"terminal-control-decline",null,haxeon.ui.widgets.controls.Button.ButtonVariant.Secondary,null,null,null,null,null,null,null,null,null,controlDeclineText);
					controls.push(new haxeon.ui.widgets.KeyedView("decline",decline));
				}
			}
			var strip = new haxeon.ui.widgets.layout.Row("terminal-control-strip",controls,controlStyle);
			layers.push(new StackChild("control-strip", strip, 0.0, 0.0, 2,
				LayoutAxis.grow(), LayoutAxis.fixed(CONTROL_BAR_HEIGHT)));
		}
		var terminalTop = showControlNotice() ? CONTROL_BAR_HEIGHT + 4.0 : 4.0;
		pasteContext = context;
		if (touchKeys && resolvedHeight > 0) {
			var keys = new haxeon.ui.widgets.layout.Row("terminal-touch-keys", touchKeyButtons(), touchKeysStyle());
			layers.push(new StackChild("touch-keys", keys, 0.0, Math.max(0.0, resolvedHeight - TOUCH_KEYS_HEIGHT), 4,
				LayoutAxis.grow(), LayoutAxis.fixed(TOUCH_KEYS_HEIGHT)));
		}
		layers.push(new StackChild("rows", rowsScope(), 0.0, terminalTop, 1, LayoutAxis.grow(), LayoutAxis.grow()));
		// The pane's own root, around its layers: the focus target, which carries the shortcut filter and the input
		// handlers (a Stack's root is the Stack's to change).
		var node = context.createNode(context.rootId("terminal-pane-root"), haxeon.ui.LayoutNode.LayoutVisualKind.Box, fill);
		node.add(new Stack("terminal-pane", layers, fill).build(context));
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
			if (showControlNotice() && event.localY >= 0 && event.localY < CONTROL_BAR_HEIGHT) return;
			if (bottomInset() > 0 && event.localY >= resolvedHeight - bottomInset()) return;
			context.requestFocus(node.id);
			if (isTouch(event)) {
				// A finger scrolls; a tap (see releaseMouse) brings the keyboard up. Selecting by touch is not offered.
				if (!touchActive) {
					touchActive = true;
					touchPointer = event.pointerId;
					touchStartY = touchLastY = event.y;
					touchRemainder = 0.0;
					touchMoved = false;
					event.capturePointer();
				}
				event.preventDefault();
				return;
			}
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
			if (touchActive) {
				if (event.pointerId != touchPointer || closed) return;
				if (!touchMoved && Math.abs(event.y - touchStartY) > TOUCH_SLOP) touchMoved = true;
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
			if (touchActive && touchPointer == event.pointerId) {
				var tapped = !touchMoved && event.kind == UiEventKind.PointerUp;
				touchActive = false;
				touchMoved = false;
				event.releasePointer();
				event.preventDefault();
				if (tapped) {
					context.requestFocus(node.id);
					context.textInput.activate(node.id);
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
				prepareInput();
				sendTyped(event.text);
				event.preventDefault();
			}
		});
		node.on(UiEventKind.TextEdit, function(event:UiEvent) {
			var edit:TextEdit = cast event.data;
			// Composition previews stay with the platform IME. Only committed text
			// enters the PTY; sending previews would execute unfinished input.
			if (edit != null && edit.action == TextEditAction.Commit &&
				edit.text != null && edit.text.length > 0 && canSendInput()) {
				prepareInput();
				sendTyped(edit.text);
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
		var top = showControlNotice() ? CONTROL_BAR_HEIGHT + 4.0 : 4.0;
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
		var topInset = (showControlNotice() ? CONTROL_BAR_HEIGHT + 8.0 : 8.0) + bottomInset();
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
