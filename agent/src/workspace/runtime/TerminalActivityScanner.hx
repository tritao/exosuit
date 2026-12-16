package workspace.runtime;

import haxe.io.Bytes;

/**
  Incremental byte-stream scanner for terminal attention signals:
  - Standalone BEL (0x07) outside an OSC sequence (ESC ] ... BEL or ESC \).
  - OSC 9 desktop notifications (ESC ] 9 ; <message> BEL/ST), excluding ConEmu/WT progress sequences (ESC ] 9 ; 4 ; ...).
  - OSC 777 notifications (ESC ] 777 ; ... BEL/ST).

  Only 7-bit terminators (BEL 0x07 and ESC \ 0x1B 0x5C) end OSC sequences: 8-bit 0x9C is a valid UTF-8 continuation
  byte (e.g. U+2733 ✳ = E2 9C B3 in window titles) and must never terminate an OSC body.

  Maintains minimal integer state across arbitrary PTY output chunk boundaries with zero per-chunk allocations.
**/
class TerminalActivityScanner {
  static inline final NORMAL = 0;
  static inline final ESC = 1;
  static inline final OSC_CODE = 2;
  static inline final OSC_BODY = 3;
  static inline final OSC_ESC = 4;

  var state:Int = NORMAL;
  var oscCode:Int = 0;
  var oscCodeDigits:Int = 0;
  var oscCodeOverflow:Bool = false;
  var oscIsNotify:Bool = false;
  var oscBodyIndex:Int = 0;
  var oscBodyFirst:Int = 0;

  public function new() {}

  public function reset():Void {
    state = NORMAL;
    oscCode = 0;
    oscCodeDigits = 0;
    oscCodeOverflow = false;
    oscIsNotify = false;
    oscBodyIndex = 0;
    oscBodyFirst = 0;
  }

  inline function beginOsc():Void {
    state = OSC_CODE;
    oscCode = 0;
    oscCodeDigits = 0;
    oscCodeOverflow = false;
    oscIsNotify = false;
    oscBodyIndex = 0;
    oscBodyFirst = 0;
  }

  /** Scans `length` bytes from `data` and returns true if any standalone BEL or OSC 9/777 notification completed. */
  public function scan(data:Null<Bytes>, length:Int):Bool {
    if (data == null || length <= 0) return false;
    var limit = length < data.length ? length : data.length;
    var attention = false;
    for (i in 0...limit) {
      var b = data.get(i);
      switch (state) {
        case NORMAL:
          if (b == 0x07) {
            attention = true;
          } else if (b == 0x1B) {
            state = ESC;
          }
        case ESC:
          if (b == 0x5D) { // ']' starts OSC
            beginOsc();
          } else if (b == 0x07) {
            attention = true;
            state = NORMAL;
          } else if (b == 0x1B) {
            state = ESC;
          } else {
            state = NORMAL;
          }
        case OSC_CODE:
          if (b >= 0x30 && b <= 0x39) { // '0'..'9'
            oscCodeDigits++;
            if (oscCodeOverflow || oscCode > 9999) {
              oscCodeOverflow = true;
            } else {
              oscCode = oscCode * 10 + (b - 0x30);
              if (oscCode > 9999) oscCodeOverflow = true;
            }
          } else if (b == 0x3B) { // ';'
            oscIsNotify = !oscCodeOverflow && oscCodeDigits > 0 && (oscCode == 9 || oscCode == 777);
            oscBodyIndex = 0;
            oscBodyFirst = 0;
            state = OSC_BODY;
          } else if (b == 0x07) {
            // OSC with no body/semicolon: BEL terminates OSC (not a standalone BEL).
            state = NORMAL;
          } else if (b == 0x1B) {
            state = OSC_ESC;
          } else {
            oscIsNotify = false;
            state = OSC_BODY;
          }
        case OSC_BODY:
          if (b == 0x07) {
            if (oscIsNotify && oscBodyIndex > 0) attention = true;
            state = NORMAL;
          } else if (b == 0x1B) {
            state = OSC_ESC;
          } else {
            // Exclude ConEmu/Windows Terminal progress bar OSC 9;4;...
            if (oscIsNotify && oscCode == 9) {
              if (oscBodyIndex == 0) oscBodyFirst = b;
              else if (oscBodyIndex == 1 && oscBodyFirst == 0x34 && b == 0x3B) oscIsNotify = false;
            }
            if (oscBodyIndex < 4) oscBodyIndex++;
          }
        case OSC_ESC:
          if (b == 0x5C) { // '\' completes ST (ESC \)
            if (oscIsNotify && oscBodyIndex > 0) attention = true;
            state = NORMAL;
          } else if (b == 0x07) {
            if (oscIsNotify && oscBodyIndex > 0) attention = true;
            state = NORMAL;
          } else if (b == 0x5D) {
            // New OSC started immediately after ESC.
            beginOsc();
          } else if (b == 0x1B) {
            state = OSC_ESC;
          } else {
            state = NORMAL;
          }
      }
    }
    return attention;
  }
}
