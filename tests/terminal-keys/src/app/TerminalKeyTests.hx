package app;

import haxeon.ui.LayoutFrame;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.UiEvent.UiModifier;
import terminalsession.TerminalSession;
import terminalsession.TerminalBackend;
import terminalsession.TerminalEvent;

/** Records what the pane writes, with no process behind it. */
class RecordingBackend implements TerminalBackend {
	public var replies:String = "";
	public var writes:Int = 0;
	public function new() {}
	public function id():String return "key-fixture";
	public function write(bytes:haxe.io.Bytes):Void { writes++; replies += bytes.toString(); }
	public function resize(columns:Int, rows:Int):Void {}
	public function pollEvents(emit:TerminalEvent->Void):Void {}
	public function requestReplay(offset:haxe.Int64):Void {}
	public function terminate(force:Bool):Void {}
	public function detach():Void {}
	public function close():Void {}
}

/** Keys reach the PTY as xterm sends them, modifiers included: Ctrl+Left is a word jump in the program. */
@:access(ui.TerminalPane)
class TerminalKeyTests {
	static function require(condition:Bool, message:String):Void {
		if (!condition) throw message;
	}

	static function show(text:String):String
		return StringTools.replace(StringTools.replace(text, "\x1b", "ESC"), "\x7f", "DEL");

	public static function run(fonts:haxeon.ui.FontCollection):Void {
		var shift = UiModifier.Shift, control = UiModifier.Control, alt = UiModifier.Alt;
		// Pure encoding: the parameter is 1 + Shift 1 + Alt 2 + Control 4.
		var cases:Array<{key:UiKey, modifiers:UiModifier, bytes:String}> = [
			{key: UiKey.Left, modifiers: control, bytes: "\x1b[1;5D"},
			{key: UiKey.Right, modifiers: control, bytes: "\x1b[1;5C"},
			{key: UiKey.Up, modifiers: shift, bytes: "\x1b[1;2A"},
			{key: UiKey.Down, modifiers: alt, bytes: "\x1b[1;3B"},
			{key: UiKey.Left, modifiers: shift | alt, bytes: "\x1b[1;4D"},
			{key: UiKey.Left, modifiers: control | shift, bytes: "\x1b[1;6D"},
			{key: UiKey.Right, modifiers: control | alt, bytes: "\x1b[1;7C"},
			{key: UiKey.Right, modifiers: control | alt | shift, bytes: "\x1b[1;8C"},
			{key: UiKey.Home, modifiers: control, bytes: "\x1b[1;5H"},
			{key: UiKey.End, modifiers: shift, bytes: "\x1b[1;2F"},
			{key: UiKey.Delete, modifiers: control, bytes: "\x1b[3;5~"},
			{key: UiKey.PageUp, modifiers: shift, bytes: "\x1b[5;2~"},
			{key: UiKey.PageDown, modifiers: control | shift, bytes: "\x1b[6;6~"},
			{key: UiKey.Insert, modifiers: alt, bytes: "\x1b[2;3~"},
			{key: UiKey.F1, modifiers: control, bytes: "\x1b[1;5P"},
			{key: UiKey.F7, modifiers: shift, bytes: "\x1b[18;2~"},
			// Lock keys and Super do not change the encoding.
			{key: UiKey.Left, modifiers: control | UiModifier.CapsLock | UiModifier.NumLock, bytes: "\x1b[1;5D"},
			{key: UiKey.Left, modifiers: UiModifier.Super, bytes: "\x1b[D"},
			// Unmodified keys keep their plain sequences.
			{key: UiKey.Left, modifiers: UiModifier.empty(), bytes: "\x1b[D"},
			{key: UiKey.Right, modifiers: UiModifier.empty(), bytes: "\x1b[C"},
			{key: UiKey.Up, modifiers: UiModifier.empty(), bytes: "\x1b[A"},
			{key: UiKey.Down, modifiers: UiModifier.empty(), bytes: "\x1b[B"},
			{key: UiKey.Home, modifiers: UiModifier.empty(), bytes: "\x1b[H"},
			{key: UiKey.End, modifiers: UiModifier.empty(), bytes: "\x1b[F"},
			{key: UiKey.Delete, modifiers: UiModifier.empty(), bytes: "\x1b[3~"},
			{key: UiKey.PageUp, modifiers: UiModifier.empty(), bytes: "\x1b[5~"},
			{key: UiKey.PageDown, modifiers: UiModifier.empty(), bytes: "\x1b[6~"},
			{key: UiKey.Insert, modifiers: UiModifier.empty(), bytes: "\x1b[2~"},
			{key: UiKey.F1, modifiers: UiModifier.empty(), bytes: "\x1bOP"},
			{key: UiKey.F12, modifiers: UiModifier.empty(), bytes: "\x1b[24~"},
		];
		for (item in cases) {
			var actual = ui.TerminalPane.encodeKey(item.key, item.modifiers);
			require(actual == item.bytes, 'Key ${item.key} with modifiers ${item.modifiers} encoded as ${show(actual)}, expected ${show(item.bytes)}');
		}
		require(ui.TerminalPane.encodeKey(UiKey.A, control) == null, "A letter was encoded as a cursor key");
		// The emulator wants xterm-style modifier bits, not UiModifier bits.
		require(ui.TerminalPane.terminalModifiers(shift | control | alt | UiModifier.Super | UiModifier.CapsLock) == 1 | 4 | 8 | 16,
			"Modifier bits were not translated for the emulator");

		// Through the focused pane and dispatcher, in normal and application cursor mode.
		var backend = new RecordingBackend();
		var emulator = terminalkit.Emulator.open(80, 24);
		var fixture = new Fixture(new TerminalSession(backend, emulator), fonts);
		for (applicationCursor in [false, true]) {
			emulator.feedString(applicationCursor ? "\x1b[?1h" : "\x1b[?1l");
			backend.replies = "";
			fixture.key(UiKey.Left, control);
			fixture.key(UiKey.Right, control, UiEventKind.KeyRepeat);
			fixture.key(UiKey.Delete, control | shift);
			fixture.key(UiKey.Home, shift | alt);
			require(backend.replies == "\x1b[1;5D\x1b[1;5C\x1b[3;6~\x1b[1;4H",
				"Modified keys reached the PTY as " + show(backend.replies) + " (application cursor " + applicationCursor + ")");
		}
		// Ctrl+Backspace deletes a word, so it must differ from Backspace (DEL): BS, or a Win32 key record under DECSET 9001.
		emulator.feedString("\x1b[?9001l");
		backend.replies = "";
		fixture.key(UiKey.Backspace, control);
		require(backend.replies == "\x08", "Ctrl+Backspace reached the PTY as " + show(backend.replies) + ", expected BS");
		// Shift+Enter inserts a newline instead of submitting (CSI 13;2u outside win32-input-mode, Win32 key record under DECSET 9001).
		backend.replies = "";
		fixture.key(UiKey.Enter, shift);
		require(backend.replies == "\x1b[13;2u", "Shift+Enter reached the PTY as " + show(backend.replies) + ", expected CSI 13;2u");
		backend.replies = "";
		fixture.key(UiKey.Enter, control);
		require(backend.replies == "\x1b[13;5u", "Ctrl+Enter reached the PTY as " + show(backend.replies) + ", expected CSI 13;5u");
		backend.replies = "";
		fixture.key(UiKey.Enter, control | shift);
		require(backend.replies == "\x1b[13;6u", "Ctrl+Shift+Enter reached the PTY as " + show(backend.replies) + ", expected CSI 13;6u");
		emulator.feedString("\x1b[?9001h");
		backend.replies = "";
		fixture.key(UiKey.Backspace, control);
		require(backend.replies == "\x1b[8;14;127;1;8;1_\x1b[8;14;127;0;8;1_",
			"Ctrl+Backspace in win32-input-mode reached the PTY as " + show(backend.replies));
		// Modified Enter uses CSI u (and ESC CR for Alt+Enter) even under DECSET 9001 because Windows inbox ConPTY
		// flattens Win32 modified-Enter records to plain CR in VT input mode (breaking Shift+Enter in agy / Claude Code).
		backend.replies = "";
		fixture.key(UiKey.Enter, shift);
		require(backend.replies == "\x1b[13;2u",
			"Shift+Enter in win32-input-mode reached the PTY as " + show(backend.replies));
		backend.replies = "";
		fixture.key(UiKey.Enter, control);
		require(backend.replies == "\x1b[13;5u",
			"Ctrl+Enter in win32-input-mode reached the PTY as " + show(backend.replies));
		backend.replies = "";
		fixture.key(UiKey.Enter, control | shift);
		require(backend.replies == "\x1b[13;6u",
			"Ctrl+Shift+Enter in win32-input-mode reached the PTY as " + show(backend.replies));
		backend.replies = "";
		fixture.key(UiKey.Enter, alt);
		require(backend.replies == "\x1b\r",
			"Alt+Enter in win32-input-mode reached the PTY as " + show(backend.replies));
		backend.replies = "";
		fixture.key(UiKey.Left, control);
		fixture.key(UiKey.Right, control);
		require(backend.replies == "\x1b[37;75;0;1;264;1_\x1b[37;75;0;0;264;1_\x1b[39;77;0;1;264;1_\x1b[39;77;0;0;264;1_",
			"Ctrl+Left/Right in win32-input-mode reached the PTY as " + show(backend.replies));
		// Windows WM_CHAR(0x7f) emitted after Ctrl+Backspace must not leak a trailing DEL byte.
		backend.replies = "";
		fixture.text("\x7f");
		require(backend.replies == "", "Control TextInput leaked bytes to PTY: " + show(backend.replies));
		backend.replies = "";
		fixture.key(UiKey.Backspace, control | shift);
		require(backend.replies == "\x1b[8;14;0;1;24;1_\x1b[8;14;0;0;24;1_",
			"Ctrl+Shift+Backspace in win32-input-mode reached the PTY as " + show(backend.replies));
		backend.replies = "";
		fixture.key(UiKey.Backspace, control | alt);
		require(backend.replies == "\x1b[8;14;0;1;10;1_\x1b[8;14;0;0;10;1_",
			"Ctrl+Alt+Backspace in win32-input-mode reached the PTY as " + show(backend.replies));
		// Editor shortcut doc:insert-line-above (Ctrl+Shift+Enter) must not steal Ctrl+Shift+Enter from the terminal.
		var stolen = false;
		fixture.context.commands.register(new haxeon.ui.core.Command("exosuit.doc:insert-line-above", "Insert Line Above",
			function() stolen = true, new haxeon.ui.core.Shortcut(UiKey.Enter, control | shift)));
		backend.replies = "";
		fixture.key(UiKey.Enter, control | shift);
		require(!stolen && backend.replies == "\x1b[13;6u",
			"doc:insert-line-above stole Ctrl+Shift+Enter or mangled PTY output: stolen=" + stolen + " replies=" + show(backend.replies));
		// Escape under DECSET 9001 is a Win32 key record even in kitty's disambiguate mode (Claude Code turns it on),
		// whose CSI 27 u ConPTY cannot parse: Claude Code's dialogs never closed.
		emulator.feedString("\x1b[>1u");
		backend.replies = "";
		fixture.key(UiKey.Escape, UiModifier.empty());
		require(backend.replies == "\x1b[27;1;27;1;0;1_\x1b[27;1;27;0;0;1_",
			"Escape in win32-input-mode reached the PTY as " + show(backend.replies));
		// Num Lock on is a modifier bit, not a different key.
		backend.replies = "";
		fixture.key(UiKey.Escape, UiModifier.NumLock);
		require(backend.replies == "\x1b[27;1;27;1;0;1_\x1b[27;1;27;0;0;1_",
			"Escape with Num Lock on in win32-input-mode reached the PTY as " + show(backend.replies));
		// Under Kitty keyboard enhancement (agy / opencode push CSI > 5 u), modified Backspace sends CSI u
		// even under DECSET 9001 because ConPTY flattens Win32 Ctrl+Backspace to plain BS (0x08) in VT input mode.
		emulator.feedString("\x1b[>5u");
		require(emulator.keyboardFlags() == 5, "Expected keyboardFlags == 5 after CSI > 5 u, got " + emulator.keyboardFlags());
		backend.replies = "";
		fixture.key(UiKey.Backspace, control);
		require(backend.replies == "\x1b[127;5u",
			"Ctrl+Backspace in win32+kitty(5) reached the PTY as " + show(backend.replies));
		backend.replies = "";
		fixture.key(UiKey.Backspace, alt);
		require(backend.replies == "\x1b[127;3u",
			"Alt+Backspace in win32+kitty(5) reached the PTY as " + show(backend.replies));
		backend.replies = "";
		fixture.key(UiKey.Backspace, shift);
		require(backend.replies == "\x1b[127;2u",
			"Shift+Backspace in win32+kitty(5) reached the PTY as " + show(backend.replies));
		backend.replies = "";
		fixture.key(UiKey.Backspace, control | shift);
		require(backend.replies == "\x1b[127;6u",
			"Ctrl+Shift+Backspace in win32+kitty(5) reached the PTY as " + show(backend.replies));
		backend.replies = "";
		fixture.key(UiKey.Backspace, control | alt);
		require(backend.replies == "\x1b[127;7u",
			"Ctrl+Alt+Backspace in win32+kitty(5) reached the PTY as " + show(backend.replies));
		backend.replies = "";
		fixture.key(UiKey.Backspace, UiModifier.empty());
		require(backend.replies == "\x7f",
			"Plain Backspace in win32+kitty(5) reached the PTY as " + show(backend.replies));
		// With event types enabled (CSI > 7 u), modified Backspace includes :1 press event type.
		emulator.feedString("\x1b[>7u");
		backend.replies = "";
		fixture.key(UiKey.Backspace, control);
		require(backend.replies == "\x1b[127;5:1u",
			"Ctrl+Backspace in win32+kitty(7) reached the PTY as " + show(backend.replies));
		emulator.feedString("\x1b[<u");
		// Screen snapshots preserve both win32InputMode and keyboardFlags across reattach.
		var snapCopy = terminalkit.Emulator.open(80, 24, 8, "xterm-256color", false);
		snapCopy.restoreScreenSnapshot(emulator.screenSnapshot());
		require(snapCopy.win32InputMode() && snapCopy.keyboardFlags() == 5,
			"Screen snapshot did not preserve win32InputMode/keyboardFlags: win32=" + snapCopy.win32InputMode() + " flags=" + snapCopy.keyboardFlags());
		var snapBackend = new RecordingBackend();
		var snapFixture = new Fixture(new TerminalSession(snapBackend, snapCopy), fonts);
		snapFixture.key(UiKey.Backspace, control);
		require(snapBackend.replies == "\x1b[127;5u",
			"Ctrl+Backspace after screenSnapshot restore reached the PTY as " + show(snapBackend.replies));
		snapFixture.dispose();
		// Outside win32-input-mode (POSIX), Kitty keyboard mode also encodes Ctrl+Backspace as CSI 127;5u.
		emulator.feedString("\x1b[?9001l");
		backend.replies = "";
		fixture.key(UiKey.Backspace, control);
		require(backend.replies == "\x1b[127;5u",
			"Ctrl+Backspace in POSIX+kitty(5) reached the PTY as " + show(backend.replies));
		emulator.feedString("\x1b[<u\x1b[<u");
		// Antigravity (agy) and OpenCode harnesses always use Kitty CSI u for modified Backspace even if
		// reattached through an older v2 terminal-host snapshot whose keyboardFlags is 0; shells and other
		// providers keep Win32/legacy encoding until keyboardFlags is set.
		require(ui.TerminalPane.usesKittyBackspace(0, "antigravity"), "antigravity must use Kitty Backspace when keyboardFlags == 0");
		require(ui.TerminalPane.usesKittyBackspace(0, "opencode"), "opencode must use Kitty Backspace when keyboardFlags == 0");
		require(!ui.TerminalPane.usesKittyBackspace(0, null), "plain shell must not use Kitty Backspace when keyboardFlags == 0");
		require(!ui.TerminalPane.usesKittyBackspace(0, "claude"), "claude must rely on keyboardFlags, not provider fallback");
		require(!ui.TerminalPane.usesKittyBackspace(0, "codex"), "codex must not use Kitty Backspace when keyboardFlags == 0");
		require(ui.TerminalPane.usesKittyBackspace(1, null) && ui.TerminalPane.usesKittyBackspace(5, null) && ui.TerminalPane.usesKittyBackspace(8, null),
			"Kitty disambiguate/all-keys flags must enable Kitty Backspace for any terminal");
		require(ui.TerminalPane.encodeModifiedControlKey(UiKey.Backspace, control, 1) == "\x1b[127;5u",
			"Ctrl+Backspace with fallback Kitty flag 1 must encode as CSI 127;5u");
		// Plain Backspace is DEL in every keyboard mode: BS would be read as Ctrl+Backspace and delete a word. Kitty's
		// disambiguate mode (Claude Code turns it on) keeps the legacy byte; report-all-keys mode sends CSI 127 ; 1 u.
		for (mode in [{flags: "\x1b[<u", bytes: "\x7f"}, {flags: "\x1b[>1u", bytes: "\x7f"}, {flags: "\x1b[>8u", bytes: "\x1b[127;1u"}]) {
			emulator.feedString(mode.flags);
			backend.replies = "";
			fixture.key(UiKey.Backspace, UiModifier.empty());
			require(backend.replies == mode.bytes,
				"Backspace after " + show(mode.flags) + " reached the PTY as " + show(backend.replies) + ", expected " + show(mode.bytes));
		}
		emulator.feedString("\x1b[<u\x1b[<u");
		// A >1 MiB paste is refused non-fatally: poll() must not throw, the terminal stays alive, and normal paste writes once.
		var pane = fixture.pane;
		var chunk = "0123456789abcdef";
		while (chunk.length < 4096) chunk += chunk;
		var oversized = new StringBuf();
		for (_ in 0...257) oversized.add(chunk);
		backend.replies = "";
		backend.writes = 0;
		pane.pasteText(oversized.toString(), false);
		pane.poll();
		var notice = pane.takeInputNotice();
		require(notice == "Paste too large for the terminal (over 1 MiB)",
			"Oversized paste notice was " + Std.string(notice));
		require(pane.takeInputNotice() == null, "Oversized paste notice was not cleared after take");
		require(!pane.closed && pane.session.status == "running", "Oversized paste closed or failed the terminal");
		require(backend.replies.length == 0 && backend.writes == 0, "Oversized paste wrote to the backend");
		pane.pasteText("hello", false);
		pane.poll();
		require(pane.takeInputNotice() == null, "Normal paste raised an input notice");
		require(backend.replies == "hello" && backend.writes == 1,
			"Normal paste wrote " + backend.writes + " times (" + show(backend.replies) + ")");
		fixture.dispose();
		runCopyOnSelectTests(fonts);
		runSmoothScrollAndTuiRelocation(fonts);
	}

	/** Verifies highlight-select copies automatically by default and Ctrl+C copies active selections instead of sending ^C. */
	static function runCopyOnSelectTests(fonts:haxeon.ui.FontCollection):Void {
		var backend = new RecordingBackend();
		var emulator = terminalkit.Emulator.open(80, 20);
		emulator.feedString("hello world\r\n");
		var fix = new Fixture(new TerminalSession(backend, emulator), fonts);
		var pane = fix.pane;
		var copied:Array<String> = [];
		pane.copyWriter = function(text) copied.push(text);
		require(pane.copyOnSelect, "copyOnSelect must default to true");
		pane.poll();
		fix.submit();

		// 1. Highlight drag across "hello" copies automatically on pointer release.
		var cw = pane.cellWidth;
		var rh = pane.rowHeight;
		var x0 = 8.0 + cw * 0.2;
		var x1 = 8.0 + cw * 4.5;
		var y0 = 4.0 + rh * 0.5;
		fix.drag(x0, y0, x1, y0);
		require(copied.length == 1 && copied[0] == "hello",
			"Highlight drag did not auto-copy 'hello': " + Std.string(copied));
		require(pane.takeCopyNotice() == "Copied to clipboard",
			"Highlight drag auto-copy did not emit copy notification");
		require(pane.takeCopyNotice() == null, "Copy notification was not cleared after take");

		// 2. Ctrl+C while selection is active copies and clears selection without sending ^C (0x03).
		backend.replies = "";
		fix.key(UiKey.C, UiModifier.Control);
		require(copied.length == 2 && copied[1] == "hello",
			"Ctrl+C with active selection did not copy: " + Std.string(copied));
		require(backend.replies == "", "Ctrl+C with active selection leaked bytes to PTY: " + show(backend.replies));
		require(!pane.hasSelection, "Ctrl+C with active selection should clear selection");

		// 3. Subsequent Ctrl+C with no selection sends ^C (0x03) to the PTY as usual.
		fix.key(UiKey.C, UiModifier.Control);
		require(backend.replies == "\x03", "Ctrl+C without selection did not send ^C: " + show(backend.replies));
		fix.dispose();
	}

	/** Verifies direct +1 peek smooth scrollback, rowHash TUI relocation, touchpad notch accumulation, and TUI band glide. */
	static function runSmoothScrollAndTuiRelocation(fonts:haxeon.ui.FontCollection):Void {
		// 1. Direct +1 peek smooth scrollback at arbitrary depth (including > 256 lines).
		var sbBackend = new RecordingBackend();
		var sbEmu = terminalkit.Emulator.open(80, 20, 1000);
		var lines = new StringBuf();
		for (i in 0...400) lines.add('scroll-row-$i\r\n');
		sbEmu.feedString(lines.toString());
		var sbFix = new Fixture(new TerminalSession(sbBackend, sbEmu), fonts);
		var sbPane = sbFix.pane;
		sbPane.poll();
		var rh = sbPane.rowHeight;
		require(sbPane.scrollTotal >= 350, "Expected >= 350 scrollback lines, got " + sbPane.scrollTotal);
		// Jump deep into scrollback (300 rows + half a row): bottomPeekRow must come directly from libtsm, no snapping.
		var deepPx = 300.0 * rh + Math.floor(rh * 0.5);
		sbPane.applyScrollPx(deepPx);
		sbPane.poll();
		sbFix.submit();
		var peekRow = sbPane.bottomPeekRow;
		if (!sbPane.hasBottomPeek || peekRow == null) throw "Expected live bottomPeekRow at deep scrollback";
		require(sbPane.subRowOffsetY < 0.0 && sbPane.subRowOffsetY > -rh, "Expected fractional subRowOffsetY, got " + sbPane.subRowOffsetY);
		// Scroll down 1 line (300 -> 299): bottomPeekRow must move into the last visible row (layout reused!).
		var peekSerialBefore = peekRow.serial;
		sbPane.applyScrollPx(299.0 * rh + Math.floor(rh * 0.5));
		sbPane.poll();
		sbFix.submit();
		require(sbPane.renderedRows[sbPane.renderedRows.length - 1].serial == peekSerialBefore,
			"Expected bottomPeekRow layout to relocate into last row on scroll down");
		// Return to live bottom: bottomPeekRow cleared cleanly.
		sbPane.applyScrollPx(0.0);
		sbPane.poll();
		sbFix.submit();
		require(!sbPane.hasBottomPeek && sbPane.subRowOffsetY == 0.0, "Expected live bottom state after returning to 0");
		sbFix.dispose();

		// 2. Fullscreen mouse-tracking TUI (Claude Code pattern): in-place ANSI redraw + rowHash relocation + band glide.
		var tuiBackend = new RecordingBackend();
		var tuiEmu = terminalkit.Emulator.open(80, 20, 100);
		tuiEmu.feedString("\x1b[?1049h\x1b[?1000h\x1b[?1006h");
		var tuiFix = new Fixture(new TerminalSession(tuiBackend, tuiEmu), fonts);
		var tuiPane = tuiFix.pane;
		var rows = tuiEmu.rows();
		require(rows >= 14, "Expected >= 14 rows in fixture, got " + rows);
		function drawTui(offset:Int):Void {
			var buf = new StringBuf();
			buf.add("\x1b[1;1H\x1b[2KPINNED-HEADER");
			for (r in 1...(rows - 3)) {
				buf.add('\x1b[${r + 1};1H\x1b[2Kcontent-line-${r + offset}');
			}
			for (r in (rows - 3)...rows) {
				buf.add('\x1b[${r + 1};1H\x1b[2KPINNED-FOOTER-$r');
			}
			tuiEmu.feedString(buf.toString());
			tuiPane.poll();
		}
		drawTui(100);
		// Record serials of interior rows 1..(rows-4) before shifting in-place by +3 (wheel UP).
		var beforeSerials = [for (r in 0...rows) tuiPane.renderedRows[r].serial];
		// Simulate 4 fractional touchpad events (-10 px each = -40 px = 1 wheel notch UP).
		tuiBackend.replies = "";
		for (_ in 0...4) tuiFix.scroll(100.0, 100.0, 0.0, -10.0);
		require(tuiBackend.writes == 1 && tuiBackend.replies.indexOf("\x1b[<64;") == 0,
			"Expected 1 accumulated mouse wheel UP click, got writes=" + tuiBackend.writes + " replies=" + show(tuiBackend.replies));
		// Now Claude Code redraws rows 1..(rows-4) shifted DOWN by 3 lines (in-place overwrite, same libtsm line->ids!).
		drawTui(97);
		var reused = 0;
		for (r in 4...(rows - 3)) {
			if (tuiPane.renderedRows[r].serial == beforeSerials[r - 3]) reused++;
		}
		var expectedMoved = (rows - 3) - 4;
		require(reused == expectedMoved, 'Expected all $expectedMoved shifted TUI rows reused via rowHash, got $reused');
		require(tuiPane.tuiBandActive(), 'Expected TUI band-shift smooth animation to activate (count=$rows vis=${tuiPane.visibleRowCount} dir=${tuiPane.lastMouseWheelDir} off=${tuiPane.tuiBandOffsetY} top=${tuiPane.tuiBandTop} bot=${tuiPane.tuiBandBottom} edges=${tuiPane.tuiEdgeCount} mouse=${tuiEmu.mouseMode()} sb=${tuiPane.renderedScrollback})');
		require(tuiPane.tuiBandTop == 1 && tuiPane.tuiBandBottom == rows - 4 && tuiPane.tuiEdgeCount == 3,
			'Unexpected TUI band bounds: top=${tuiPane.tuiBandTop} bottom=${tuiPane.tuiBandBottom} edges=${tuiPane.tuiEdgeCount}');
		tuiFix.submit();
		// Advance band animation to completion and verify smooth decay + clean collapse.
		var initialOff = tuiPane.tuiBandOffsetY;
		require(initialOff < -2.0 * tuiPane.rowHeight, "Expected initial band offset near -3 rows, got " + initialOff);
		var stillGoing = tuiPane.tuiBandAnimation.advance(0.016);
		require(stillGoing && tuiPane.tuiBandOffsetY > initialOff && tuiPane.tuiBandOffsetY < 0.0,
			"Expected smooth partial decay after 16ms, got " + tuiPane.tuiBandOffsetY);
		tuiFix.submit();
		// Advance to settle.
		for (_ in 0...20) if (!tuiPane.tuiBandAnimation.advance(0.016)) break;
		tuiFix.submit();
		require(!tuiPane.tuiBandActive() && tuiPane.tuiBandOffsetY == 0.0, "Expected TUI band animation to settle to 0");

		// 3. Duplicate non-empty divider lines (FIFO rowHash), chained scrolls past MAX_TUI_EDGE_ROWS (12), and reversal.
		function drawDupTui(offset:Int):Void {
			var buf = new StringBuf();
			buf.add("\x1b[1;1H\x1b[2KPINNED-HEADER");
			for (r in 1...(rows - 3)) {
				var lineNum = r + offset;
				var text = (lineNum % 3 == 0) ? "--------" : 'dup-line-$lineNum';
				buf.add('\x1b[${r + 1};1H\x1b[2K$text');
			}
			for (r in (rows - 3)...rows) {
				buf.add('\x1b[${r + 1};1H\x1b[2KPINNED-FOOTER-$r');
			}
			tuiEmu.feedString(buf.toString());
			tuiPane.poll();
		}
		drawDupTui(200);
		// Five rapid chained wheel-UP shifts of 3 rows each (15 total > MAX_TUI_EDGE_ROWS = 12).
		var curOff = 200;
		for (step in 0...5) {
			tuiFix.scroll(100.0, 100.0, 0.0, -40.0);
			curOff -= 3;
			drawDupTui(curOff);
			require(tuiPane.tuiBandActive(), 'Expected chained duplicate-line band shift to stay active on step $step');
			tuiPane.tuiBandAnimation.advance(0.008);
			tuiFix.submit();
		}
		require(tuiPane.tuiEdgeCount == 12 && tuiPane.tuiBandEdgeSide == 1,
			'Expected clamped 12 edge rows on +1 side, got count=${tuiPane.tuiEdgeCount} side=${tuiPane.tuiBandEdgeSide}');
		// Reverse direction mid-glide (wheel DOWN, content shifts UP by -3): must cleanly flip to edgeSide == -1.
		tuiFix.scroll(100.0, 100.0, 0.0, 40.0);
		curOff += 3;
		drawDupTui(curOff);
		require(tuiPane.tuiBandActive() && tuiPane.tuiBandEdgeSide == -1 && tuiPane.tuiEdgeCount == 3 && tuiPane.tuiBandOffsetY > 0.0,
			'Expected clean mid-glide reversal to edgeSide=-1, got side=${tuiPane.tuiBandEdgeSide} edges=${tuiPane.tuiEdgeCount} off=${tuiPane.tuiBandOffsetY}');
		// 3b. Coprime duplicate lines (% 4 with shift 3) genuinely exercise Pass 2's relocByHash FIFO chain!
		function drawCoprimeDupTui(offset:Int):Void {
			var buf = new StringBuf();
			buf.add("\x1b[1;1H\x1b[2KPINNED-HEADER");
			for (r in 1...(rows - 3)) {
				var lineNum = r + offset;
				var text = (lineNum % 4 == 0) ? "========" : 'coprime-line-$lineNum';
				buf.add('\x1b[${r + 1};1H\x1b[2K$text');
			}
			for (r in (rows - 3)...rows) {
				buf.add('\x1b[${r + 1};1H\x1b[2KPINNED-FOOTER-$r');
			}
			tuiEmu.feedString(buf.toString());
			tuiPane.poll();
		}
		// Shift 299 -> 296 moves the 4 duplicate rows from 1, 5, 9, 13 -> 4, 8, 12, 16 (no entering duplicate at top).
		drawCoprimeDupTui(299);
		var dupBefore = [for (r in 0...rows) tuiPane.renderedRows[r].serial];
		tuiFix.scroll(100.0, 100.0, 0.0, -40.0);
		drawCoprimeDupTui(296);
		// Every shifted duplicate row (4, 8, 12, 16) must reuse its source row (1, 5, 9, 13) in FIFO order.
		var dupMatchedFifo = 0;
		for (r in 4...(rows - 3)) {
			if ((r + 296) % 4 == 0) {
				require(tuiPane.renderedRows[r].serial == dupBefore[r - 3],
					'Expected FIFO rowHash reuse at duplicate row $r (expected serial ${dupBefore[r - 3]}, got ${tuiPane.renderedRows[r].serial})');
				dupMatchedFifo++;
			}
		}
		require(dupMatchedFifo >= 2 && tuiPane.tuiBandActive(),
			'Expected >=2 FIFO duplicate rowHash matches and active band glide (matched=$dupMatchedFifo active=${tuiPane.tuiBandActive()})');
		tuiFix.submit();
		tuiFix.dispose();

		// 4. Alternate Scroll mode (CSI ? 1007 h without mouse tracking: less / man / git log) forwards arrow keys.
		var altBackend = new RecordingBackend();
		var altEmu = terminalkit.Emulator.open(80, 20, 100);
		altEmu.feedString("\x1b[?1049h\x1b[?1007h");
		var altFix = new Fixture(new TerminalSession(altBackend, altEmu), fonts);
		require(altEmu.mouseMode() == 0 && altEmu.alternateScreen(), "Expected alt-screen with mouseMode=0");
		altBackend.replies = "";
		altBackend.writes = 0;
		altFix.scroll(100.0, 100.0, 0.0, -40.0);
		require(altBackend.writes == 1 && (altBackend.replies == "\x1b[A" || altBackend.replies == "\x1bOA"),
			"Expected Alternate Scroll UP arrow, got writes=" + altBackend.writes + " replies=" + show(altBackend.replies));
		altBackend.replies = "";
		altBackend.writes = 0;
		altFix.scroll(100.0, 100.0, 0.0, 40.0);
		require(altBackend.writes == 1 && (altBackend.replies == "\x1b[B" || altBackend.replies == "\x1bOB"),
			"Expected Alternate Scroll DOWN arrow, got writes=" + altBackend.writes + " replies=" + show(altBackend.replies));
		altFix.dispose();
	}

	static function find(name:String):Null<String> {
		var windows = Sys.systemName() == "Windows";
		for (directory in (Sys.getEnv("PATH") == null ? "" : Sys.getEnv("PATH")).split(windows ? ";" : ":")) {
			if (directory.length == 0) continue;
			var path = haxe.io.Path.join([directory, windows ? name + ".exe" : name]);
			if (sys.FileSystem.exists(path) && !sys.FileSystem.isDirectory(path)) return sys.FileSystem.fullPath(path);
		}
		return null;
	}

	/** Run a real child behind a pseudoterminal (ConPTY on Windows), press keys, and return what the child reported. */
	static function child(fonts:haxeon.ui.FontCollection, program:String, script:String, keys:Array<{key:UiKey, modifiers:UiModifier}>, ?extraArgs:Array<String>):Array<String> {
		var runtime = haxeon.platform.app.Runtime.start();
		var args = [script];
		if (extraArgs != null) for (a in extraArgs) args.push(a);
		var session = new TerminalSession(terminalsession.LocalPtyBackend.spawn(
			new terminalsession.TerminalProfile(program, args, Sys.getCwd()), 100, 30), terminalkit.Emulator.open(100, 30, 8));
		var fixture = new Fixture(session, fonts);
		var screen = function() {
			session.pollEvents();
			session.emulator.snapshot();
			return [for (row in 0...session.emulator.rows()) StringTools.rtrim(session.emulator.rowText(row))].filter(function(line) return line.length > 0);
		};
		var wait = function(count:Int) {
			var deadline = Sys.time() + 10;
			var lines = screen();
			while (lines.length < count && Sys.time() < deadline) { Sys.sleep(0.02); lines = screen(); }
			return lines;
		};
		var lines = wait(1);
		var ready = lines.length > 0 && lines[0].indexOf("READY") >= 0;
		for (index in 0...keys.length) {
			if (!ready) break;
			fixture.key(keys[index].key, keys[index].modifiers);
			lines = wait(index + 2);
		}
		session.write(haxe.io.Bytes.ofString("q"));
		Sys.sleep(0.3);
		lines = screen();
		fixture.dispose();
		runtime.dispose();
		require(ready, "Child never reported READY: " + lines.join(" | "));
		return lines.slice(1);
	}

	/**
		What a child sees through the PTY. On Windows ConPTY turns the bytes into console key events, which is what
		a native console program reads; Node (Claude Code) reads the same bytes as VT text.
	**/
	public static function runChildren(fonts:haxeon.ui.FontCollection, fixtures:String):Void {
		var control = UiModifier.Control, shift = UiModifier.Shift, alt = UiModifier.Alt;
		var keys = [
			{key: UiKey.Left, modifiers: control},
			{key: UiKey.Right, modifiers: control},
			{key: UiKey.Left, modifiers: shift},
			{key: UiKey.Left, modifiers: alt},
			{key: UiKey.Home, modifiers: control},
			{key: UiKey.Delete, modifiers: control},
			{key: UiKey.PageUp, modifiers: shift},
			{key: UiKey.Left, modifiers: UiModifier.empty()},
		];
		var node = find("node");
		if (node != null) {
			var seen = child(fonts, node, fixtures + "/raw_keys.js", keys);
			var expected = ["1b5b313b3544", "1b5b313b3543", "1b5b313b3244", "1b5b313b3344", "1b5b313b3548", "1b5b333b357e", "1b5b353b327e", "1b5b44"];
			for (index in 0...expected.length)
				require(seen.length > index && seen[index] == "DATA " + expected[index],
					"Node child key " + index + " arrived as " + (seen.length > index ? seen[index] : "nothing") + ", expected " + expected[index]);
			var enterKeys = [
				{key: UiKey.Enter, modifiers: shift},
				{key: UiKey.Enter, modifiers: control},
				{key: UiKey.Enter, modifiers: control | shift},
				{key: UiKey.Enter, modifiers: alt},
			];
			var seenEnter = child(fonts, node, fixtures + "/raw_keys.js", enterKeys);
			var expectedEnter = ["1b5b31333b3275", "1b5b31333b3575", "1b5b31333b3675", "1b0d"];
			for (index in 0...expectedEnter.length)
				require(seenEnter.length > index && seenEnter[index] == "DATA " + expectedEnter[index],
					"Node Enter key " + index + " arrived as " + (seenEnter.length > index ? seenEnter[index] : "nothing") + ", expected " + expectedEnter[index]);
			var kittyKeys = [
				{key: UiKey.Backspace, modifiers: control},
				{key: UiKey.Backspace, modifiers: alt},
				{key: UiKey.Backspace, modifiers: UiModifier.empty()},
				{key: UiKey.Left, modifiers: control},
				{key: UiKey.Right, modifiers: control},
			];
			var seenKitty = child(fonts, node, fixtures + "/raw_keys.js", kittyKeys, ["--kitty"]);
			var expectedKitty = ["1b5b3132373b3575", "1b5b3132373b3375", "7f", "1b5b313b3544", "1b5b313b3543"];
			for (index in 0...expectedKitty.length)
				require(seenKitty.length > index && seenKitty[index] == "DATA " + expectedKitty[index],
					"Node Kitty key " + index + " arrived as " + (seenKitty.length > index ? seenKitty[index] : "nothing") + ", expected " + expectedKitty[index]);
		} else Sys.println("SKIP: node is not on PATH");
		var python = find("python");
		if (Sys.systemName() == "Windows" && python != null) {
			var consoleKeys = keys.concat([{key: UiKey.Backspace, modifiers: control}]);
			var seen = child(fonts, python, fixtures + "/console_keys.py", consoleKeys);
			var expected = ["vk=37 ctrl=1 shift=0 alt=0", "vk=39 ctrl=1 shift=0 alt=0", "vk=37 ctrl=0 shift=1 alt=0", "vk=37 ctrl=0 shift=0 alt=1",
				"vk=36 ctrl=1 shift=0 alt=0", "vk=46 ctrl=1 shift=0 alt=0", "vk=33 ctrl=0 shift=1 alt=0", "vk=37 ctrl=0 shift=0 alt=0",
				"vk=8 ctrl=1 shift=0 alt=0 ch=127"];
			for (index in 0...expected.length)
				require(seen.length > index && StringTools.startsWith(seen[index], "KEY " + expected[index]),
					"Console key event " + index + " was " + (seen.length > index ? seen[index] : "missing") + ", expected " + expected[index]);
		} else Sys.println("SKIP: console key events need Windows and python on PATH");
	}
}

/** A focused terminal pane in a dispatcher, as in the editor. */
@:access(ui.TerminalPane)
private class Fixture {
	public final context:UiContext;
	final tab:ui.UiTerminalTab;
	final view:ui.TerminalTabView;
	public final pane:ui.TerminalPane;

	public function new(session:TerminalSession, fonts:haxeon.ui.FontCollection) {
		context = new UiContext(null, fonts);
		pane = new ui.TerminalPane(session, function() {}, new ui.TerminalPalette(true), fonts);
		tab = new ui.UiTerminalTab("keys", "Terminal", "/", pane);
		view = new ui.TerminalTabView(tab, function() {}, function(_, _) {}, null,
			function(id) return ui.TerminalShortcutPolicy.allows(id, []));
		// The pane learns its size while the first frame is laid out and asks for more, as the app does (size, then focus); the
		// retention check (HAXEON_UI_VERIFY_RETENTION) compares settled frames only.
		var verify = context.verifyRetentionEvery;
		context.verifyRetentionEvery = 0;
		for (_ in 0...3) context.submit(view, new LayoutFrame(640, 400));
		context.verifyRetentionEvery = verify;
		var root = context.submit(view, new LayoutFrame(640, 400));
		if (!context.focusWidget(root.id)) throw "Terminal key fixture did not focus";
	}

	public function key(key:UiKey, modifiers:UiModifier, ?kind:UiEventKind):Void context.key(kind == null ? UiEventKind.KeyDown : kind, key, modifiers);

	public function text(value:String):Void context.text(UiEventKind.TextInput, value);

	public function scroll(x:Float, y:Float, dx:Float, dy:Float):Void context.scroll(x, y, dx, dy);

	public function drag(x0:Float, y0:Float, x1:Float, y1:Float):Void {
		context.pointerDown(x0, y0, 0);
		context.pointerMove(x1, y1);
		context.pointerUp(x1, y1, 0);
	}

	public function submit():Void context.submit(view, new LayoutFrame(640, 400));

	public function dispose():Void {
		tab.dispose();
		context.dispose();
	}
}
