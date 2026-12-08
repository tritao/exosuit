package terminalsession;

import haxe.io.Bytes;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes;

/** Bounded, nonblocking NativeKit PTY adapter. NativeKit must be initialized. */
class LocalPtyBackend implements TerminalBackend {
    static var nextId:Int = 1;
    static inline final WRITE_QUEUE_LIMIT = 2 * 1024 * 1024;
    public final idValue:String;
    final pty:OwnedPtyHandle;
    final readBuffer:Bytes = Bytes.alloc(65536);
    final writes:Array<Bytes> = [];
    var writeBytes:Int = 0;
    var streamOffset:haxe.Int64 = 0;
    var exited:Bool = false;
    var closed:Bool = false;
    final geometry:Array<TerminalEvent> = [];

    private function new(pty:OwnedPtyHandle) {
        this.pty = pty;
        idValue = "local-" + nextId++;
    }
    public function id():String return idValue;

    public static function spawn(profile:TerminalProfile, columns:Int, rows:Int):LocalPtyBackend {
        if (columns < 1 || columns > 65535 || rows < 1 || rows > 65535)
            throw "Terminal size is outside PTY limits";
        var opened = NativeKit.nk_pty_spawn(profile.program, profile.arguments,
            profile.cwd, profile.childEnvironment(), columns, rows);
        if (opened.status != Result.Ok) throw 'PTY spawn failed: ${NativeKit.nk_last_error()}';
        return new LocalPtyBackend(opened.out_pty);
    }

    /**
        Starts `program` with exactly `environment` (`NAME=value` entries), nothing inherited: for a terminal host, which
        is given the environment the terminal's program is to have and whose own differs.
    **/
    public static function spawnProgram(program:String, arguments:Array<String>, cwd:Null<String>, environment:Array<String>,
            columns:Int, rows:Int):LocalPtyBackend {
        if (columns < 1 || columns > 65535 || rows < 1 || rows > 65535)
            throw "Terminal size is outside PTY limits";
        var opened = NativeKit.nk_pty_spawn(program, arguments, cwd, environment, columns, rows);
        if (opened.status != Result.Ok) throw 'PTY spawn failed: ${NativeKit.nk_last_error()}';
        return new LocalPtyBackend(opened.out_pty);
    }

    public function write(bytes:Bytes):Void {
        ensureOpen();
        if (bytes == null || bytes.length == 0) return;
        flushWrites();
        if (writeBytes + bytes.length > WRITE_QUEUE_LIMIT) throw "PTY input queue is full";
        var sent = 0;
        if (writes.length == 0) {
            var result = NativeKit.nk_pty_write(pty.borrow(), bytes, bytes.length);
            if (result.status != Result.Pending) {
                check(result.status, "write");
                sent = haxe.Int64.toInt(result.out_written);
            }
        }
        if (sent < bytes.length) {
            writes.push(bytes.sub(sent, bytes.length - sent));
            writeBytes += bytes.length - sent;
        }
    }
    public function resize(columns:Int, rows:Int):Void {
        ensureOpen();
        if (columns < 1 || columns > 65535 || rows < 1 || rows > 65535)
            throw "Terminal size is outside PTY limits";
        check(NativeKit.nk_pty_resize(pty.borrow(), columns, rows), "resize");
        geometry.push(TerminalEvent.geometry(columns, rows));
    }
    /**
        Whether the last pollEvents stopped on its read budget with output still waiting. The PTY's readable event fires
        only when a read found nothing left, so a caller that waits for events must poll again at once while this is true.
    **/
    public var moreOutput(default, null):Bool = false;

    public function pollEvents(emit:TerminalEvent->Void):Void {
        ensureOpen();
        moreOutput = false;
        for (event in geometry) emit(event);
        geometry.truncate(0);
        flushWrites();
        var drained = false;
        for (_ in 0...4) {
            var read = NativeKit.nk_pty_read(pty.borrow(), readBuffer, readBuffer.length);
            if (read.status == Result.Pending || read.status == Result.ErrorNotFound) { drained = true; break; }
            check(read.status, "read");
            var count = haxe.Int64.toInt(read.out_read);
            if (count <= 0) { drained = true; break; }
            emit(TerminalEvent.output(streamOffset, readBuffer, count));
            streamOffset += count;
        }
        moreOutput = !drained;
        // Exit status must follow all queued output, including a final burst beyond this poll budget.
        if (!exited && drained) {
            var result = NativeKit.nk_pty_exit_status(pty.borrow());
            if (result.status == Result.Ok) {
                exited = true;
                emit(TerminalEvent.status("exited", result.out_code));
            } else if (result.status != Result.Pending) check(result.status, "exit status");
        }
    }
    public function requestReplay(offset:haxe.Int64):Void {
        throw "Local PTY output cannot replay";
    }
    public function terminate(force:Bool):Void {
        ensureOpen();
        if (force) check(NativeKit.nk_pty_kill(pty.borrow()), "kill");
        else write(Bytes.ofString("\x03"));
    }
    public function detach():Void { ensureOpen(); }
    public function close():Void {
        if (closed) return;
        pty.close();
        closed = true;
        writes.truncate(0);
        writeBytes = 0;
    }

    /** Whether input bytes are queued waiting for the PTY input pipe to become writable. */
    public function hasPendingWrites():Bool
        return !closed && writes.length > 0;

    /** Drops queued input bytes after a fatal write failure so callers stop retrying them. */
    public function clearPendingWrites():Void {
        writes.truncate(0);
        writeBytes = 0;
    }

    /** Drains queued input into the PTY input pipe without reading output. Returns true if any bytes were written. */
    public function flushWrites():Bool {
        ensureOpen();
        var progressed = false;
        while (writes.length > 0) {
            var bytes = writes[0];
            var sent = NativeKit.nk_pty_write(pty.borrow(), bytes, bytes.length);
            if (sent.status == Result.Pending) return progressed;
            check(sent.status, "write");
            var count = haxe.Int64.toInt(sent.out_written);
            if (count <= 0) return progressed;
            progressed = true;
            writeBytes -= count;
            if (count == bytes.length) writes.shift();
            else writes[0] = bytes.sub(count, bytes.length - count);
        }
        return progressed;
    }
    private function ensureOpen():Void {
        if (closed) throw "PTY backend is closed";
    }
    private static function check(result:Result, operation:String):Void {
        if (result != Result.Ok) throw 'PTY $operation failed: ${NativeKit.nk_last_error()}';
    }
}
