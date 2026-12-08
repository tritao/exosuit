package syntax;

import editor.TextBuffer;
import editor.BufferChange;

class Highlighter {
	static inline final NORMAL_STATE = 0;
	static inline final COMMENT_STATE = 1;
	static inline final DOUBLE_STRING_STATE = 2;
	static inline final SINGLE_STRING_STATE = 3;
	static inline final CUSTOM_STRING_STATE = 4;
	public final buffer:TextBuffer;
	public final syntax:SyntaxDefinition;
	/** Tokenized lines by line index (null: not tokenized). An array, not a map: an edit moves the lines after it with one
		splice, where the map was rebuilt entry by entry on every keystroke (120k entries after a 10 MB paste). */
	var cache:Array<Null<HighlightedLine>> = [];
	final textMate:Null<TextMateTokenizer>;
	var validatedThrough:Int = -1;
	/** Lines tokenized alone from the start state because no validated state reaches them yet (see `line`). */
	var approximate:Map<Int, HighlightedLine> = [];
	var approximateCount:Int = 0;
	var minApproximateLine:Int = -1;
	/** The farthest line `line` answered from `approximate`: background validation runs up to it. -1: none. */
	var catchUpTarget:Int = -1;
	/** True when validated lines overtook entries in `approximate` and views have not been notified yet. */
	var needsRecolor:Bool = false;
	var disposed:Bool = false;
	/** Changes when lines answered from `approximate` get their validated tokens: a view showing them recolours. */
	public var colorRevision(default, null):Int = 0;

	/** How far past the validated lines `line` tokenizes in one call; farther lines are tokenized alone until the
		background validation (`validateInBackground`) reaches them. */
	static inline final CATCH_UP_LINES = 1500;
	/** Highlighters with lines answered from `approximate`, in the order they asked. */
	static final pending:Array<Highlighter> = [];

	/** Whether some highlighter still has lines to validate in the background: the window keeps polling while it does. */
	public static function hasPendingValidation():Bool
		return pending.length > 0;

	/**
		Validates lines of pending highlighters for at most `seconds` (UI thread, between frames). Returns the highlighters
		whose approximate lines got their validated tokens, so their views redraw; a highlighter leaves the list once it has
		validated up to every line it answered approximately, after which nothing runs.
	**/
	public static function validateInBackground(seconds:Float):Array<Highlighter> {
		var recolored:Array<Highlighter> = [];
		var deadline = haxe.Timer.stamp() + seconds;
		while (pending.length > 0 && haxe.Timer.stamp() < deadline) {
			var highlighter = pending[0];
			if (highlighter.disposed) {
				pending.shift();
				highlighter.catchUpTarget = -1;
				highlighter.needsRecolor = false;
				continue;
			}
			if (highlighter.catchUpTarget <= highlighter.validatedThrough) {
				highlighter.sweepApproximate();
				pending.shift();
				highlighter.catchUpTarget = -1;
				if (highlighter.needsRecolor) {
					highlighter.needsRecolor = false;
					if (recolored.indexOf(highlighter) < 0) recolored.push(highlighter);
				}
				continue;
			}
			var finished = highlighter.validateUntil(highlighter.catchUpTarget, deadline);
			if (finished) {
				pending.shift();
				highlighter.catchUpTarget = -1;
				if (highlighter.approximateCount > 0) {
					highlighter.approximate = [];
					highlighter.approximateCount = 0;
					highlighter.minApproximateLine = -1;
					highlighter.colorRevision++;
					highlighter.needsRecolor = true;
				}
			}
			if (highlighter.needsRecolor) {
				highlighter.needsRecolor = false;
				if (recolored.indexOf(highlighter) < 0) recolored.push(highlighter);
			}
			if (!finished) break;
		}
		return recolored;
	}

	public function new(buffer:TextBuffer, syntax:SyntaxDefinition, ?syntaxes:SyntaxRegistry) {
		this.buffer = buffer;
		this.syntax = syntax;
		textMate = syntax.grammar == null ? null : new TextMateTokenizer(syntax.grammar,
			syntaxes == null ? new SyntaxRegistry() : syntaxes);
	}

	public function invalidate(line:Int, removedLines:Int, insertedLines:Int):Void {
		if (line < 0) line = 0;
		// Lines line..line+removedLines are dropped; the ones after them move by insertedLines - removedLines.
		if (line < cache.length) {
			if (removedLines == insertedLines) {
				// Single-line edits (and same-line-count replacements) leave every following line at its index: O(1) for typing.
				var stop = line + removedLines + 1;
				if (stop > cache.length) stop = cache.length;
				for (index in line...stop) cache[index] = null;
			} else {
				var after = line + removedLines + 1;
				if (after >= cache.length) {
					cache.truncate(line);
				} else {
					var delta = insertedLines - removedLines;
					var oldLength = cache.length;
					if (delta > 0) {
						cache.resize(oldLength + delta);
						var index = oldLength - 1;
						while (index >= after) {
							cache[index + delta] = cache[index];
							index--;
						}
					} else {
						for (index in after...oldLength) cache[index + delta] = cache[index];
						cache.truncate(oldLength + delta);
					}
					var clearEnd = line + insertedLines + 1;
					if (clearEnd > cache.length) clearEnd = cache.length;
					for (index in line...clearEnd) cache[index] = null;
				}
			}
		}
		if (validatedThrough >= line) validatedThrough = line - 1;
		if (approximateCount > 0) {
			approximate = [];
			approximateCount = 0;
			minApproximateLine = -1;
		}
		if (catchUpTarget >= 0) {
			var delta = insertedLines - removedLines;
			if (catchUpTarget > line + removedLines) catchUpTarget += delta;
			if (catchUpTarget >= buffer.lineCount()) catchUpTarget = buffer.lineCount() - 1;
		}
	}

	inline function cached(index:Int):Null<HighlightedLine>
		return index >= 0 && index < cache.length ? cache[index] : null;

	function store(index:Int, highlighted:HighlightedLine):Void {
		if (index >= cache.length) cache.resize(index + 1);
		cache[index] = highlighted;
	}

	public function bufferChanged(change:BufferChange):Void
		invalidate(change.start.line, change.removedLines, change.insertedLines);

	public function line(index:Int):HighlightedLine {
		if (index < 0 || index >= buffer.lineCount()) return tokenize("", textMate == null ? NORMAL_STATE : null);
		if (index <= validatedThrough) {
			var hit = cached(index);
			if (hit != null) return hit;
		}
		if (index - validatedThrough > CATCH_UP_LINES) {
			// A line far past the validated ones (the end of a 10 MB paste): tokenizing every line before it took seconds on
			// the UI thread. It is tokenized alone from the start state now, and the background validation brings the
			// validated lines up to it in slices of a few milliseconds, then the view recolours it (colorRevision).
			var text = buffer.line(index), guess = approximate.get(index);
			if (guess == null || guess.text != text) {
				guess = tokenize(text, textMate == null ? NORMAL_STATE : null);
				if (!approximate.exists(index)) approximateCount++;
				approximate.set(index, guess);
				if (minApproximateLine < 0 || index < minApproximateLine) minApproximateLine = index;
			}
			if (index > catchUpTarget) catchUpTarget = index;
			if (!disposed && pending.indexOf(this) < 0) pending.push(this);
			return guess;
		}
		validateUntil(index, Math.POSITIVE_INFINITY);
		return cache[index];
	}

	/** Removes approximate entries overtaken by `validatedThrough`, bumping `colorRevision` so views recolor them. */
	function sweepApproximate():Bool {
		if (approximateCount == 0 || validatedThrough < minApproximateLine) return false;
		var toRemove:Array<Int> = [];
		var nextMin = -1;
		for (lineIndex in approximate.keys()) {
			if (lineIndex <= validatedThrough) toRemove.push(lineIndex);
			else if (nextMin < 0 || lineIndex < nextMin) nextMin = lineIndex;
		}
		if (toRemove.length == 0) {
			minApproximateLine = nextMin;
			return false;
		}
		for (lineIndex in toRemove) approximate.remove(lineIndex);
		approximateCount -= toRemove.length;
		minApproximateLine = nextMin;
		colorRevision++;
		needsRecolor = true;
		if (!disposed && pending.indexOf(this) < 0) pending.push(this);
		return true;
	}

	/** Tokenizes forward from the validated lines through `index`, or until `deadline` (haxe.Timer.stamp). Returns whether it
		reached `index`. */
	function validateUntil(index:Int, deadline:Float):Bool {
		if (index >= buffer.lineCount()) index = buffer.lineCount() - 1;
		if (index <= validatedThrough) {
			sweepApproximate();
			return true;
		}
		var start = validatedThrough + 1, state:Dynamic = textMate == null ? NORMAL_STATE : null;
		if (start > 0) {
			var previous = cached(start - 1);
			if (previous == null) {
				start = 0;
				validatedThrough = -1;
			} else state = previous.tokenizerStateAfter;
		}
		var bounded = deadline != Math.POSITIVE_INFINITY;
		for (lineIndex in start...index + 1) {
			var text = buffer.line(lineIndex), known = cached(lineIndex);
			if (known == null || known.text != text || known.tokenizerStateBefore != state) {
				known = tokenize(text, state);
				store(lineIndex, known);
			}
			state = known.tokenizerStateAfter;
			validatedThrough = lineIndex;
			if (bounded && (text.length > 256 || (lineIndex & 15) == 15) && lineIndex < index && haxe.Timer.stamp() >= deadline) {
				sweepApproximate();
				return false;
			}
		}
		sweepApproximate();
		return true;
	}

	function tokenize(text:String, initialState:Dynamic):HighlightedLine {
		if (textMate != null) return textMate.tokenize(text, initialState);
		if (!syntax.highlighting)
			return new HighlightedLine(text, [new HighlightToken(HighlightToken.NORMAL, 0, text.length)], NORMAL_STATE, NORMAL_STATE);
		var tokens:Array<HighlightToken> = [], index = 0, state:Int = cast initialState;
		while (index < text.length) {
			var start = index, kind = HighlightToken.NORMAL;
			if (state == COMMENT_STATE) {
				kind = HighlightToken.COMMENT;
				var close = text.indexOf(syntax.blockCommentEnd, index);
				if (close < 0) index = text.length;
				else {
					index = close + syntax.blockCommentEnd.length;
					state = NORMAL_STATE;
				}
			} else if (state == CUSTOM_STRING_STATE) {
				kind = HighlightToken.STRING;
				var close = text.indexOf(syntax.multilineStringEnd, index);
				if (close < 0) index = text.length;
				else {
					index = close + syntax.multilineStringEnd.length;
					state = NORMAL_STATE;
				}
			} else if (state == DOUBLE_STRING_STATE || state == SINGLE_STRING_STATE) {
				kind = HighlightToken.STRING;
				var quote = state == DOUBLE_STRING_STATE ? 34 : 39;
				index = stringEnd(text, index, quote);
				if (index > 0 && text.charCodeAt(index - 1) == quote) state = NORMAL_STATE;
			} else if (syntax.blockCommentStart.length > 0 && startsAt(text, index, syntax.blockCommentStart)) {
				kind = HighlightToken.COMMENT;
				var close = text.indexOf(syntax.blockCommentEnd, index + syntax.blockCommentStart.length);
				if (close < 0) {
					index = text.length;
					state = COMMENT_STATE;
				} else index = close + syntax.blockCommentEnd.length;
			} else if (syntax.lineComment.length > 0 && startsAt(text, index, syntax.lineComment)) {
				kind = HighlightToken.COMMENT;
				index = text.length;
			} else if (syntax.multilineStringStart.length > 0 && startsAt(text, index, syntax.multilineStringStart)) {
				kind = HighlightToken.STRING;
				var close = text.indexOf(syntax.multilineStringEnd, index + syntax.multilineStringStart.length);
				if (close < 0) {
					index = text.length;
					state = CUSTOM_STRING_STATE;
				} else index = close + syntax.multilineStringEnd.length;
			} else {
				var code = text.charCodeAt(index);
				if (code == 34 || code == 39) {
					kind = HighlightToken.STRING;
					var quote = code;
					index = stringEnd(text, index + 1, quote);
					if (syntax.stringsContinueAcrossLines && (index == 0 || text.charCodeAt(index - 1) != quote))
						state = quote == 34 ? DOUBLE_STRING_STATE : SINGLE_STRING_STATE;
				} else if (isDigit(code)) {
					kind = HighlightToken.NUMBER;
					index++;
					while (index < text.length && (isIdentifier(text.charCodeAt(index)) || text.charCodeAt(index) == 46)) index++;
				} else if (isIdentifierStart(code)) {
					index++;
					while (index < text.length && isIdentifier(text.charCodeAt(index))) index++;
					var symbol = text.substring(start, index), symbolKind = syntax.keywords.get(symbol);
					kind = symbolKind == null ? HighlightToken.NORMAL : symbolKind;
				} else {
					if (isSpace(code)) {
						kind = HighlightToken.NORMAL;
						index++;
						while (index < text.length && isSpace(text.charCodeAt(index))) index++;
					} else {
						kind = HighlightToken.OPERATOR;
						index++;
						// Keep token boundaries outside UTF-16 surrogate pairs.
						if (code >= 0xd800 && code <= 0xdbff && index < text.length) {
							var next = text.charCodeAt(index);
							if (next >= 0xdc00 && next <= 0xdfff) index++;
						}
					}
				}
			}
			push(tokens, kind, start, index - start);
		}
		return new HighlightedLine(text, tokens, initialState, state);
	}

	public function dispose():Void {
		if (textMate != null) textMate.dispose();
		cache = [];
		approximate = [];
		approximateCount = 0;
		minApproximateLine = -1;
		catchUpTarget = -1;
		needsRecolor = false;
		disposed = true;
		pending.remove(this);
		validatedThrough = -1;
	}

	static function stringEnd(text:String, index:Int, quote:Int):Int {
		while (index < text.length) {
			var current = text.charCodeAt(index++);
			if (current == 92 && index < text.length) index++;
			else if (current == quote) break;
		}
		return index;
	}

	static function push(tokens:Array<HighlightToken>, kind:Int, start:Int, length:Int):Void {
		if (length > 0) tokens.push(new HighlightToken(kind, start, length));
	}

	static function startsAt(text:String, index:Int, value:String):Bool
		return text.substr(index, value.length) == value;

	static function isSpace(code:Int):Bool
		return code == 9 || code == 32;

	static function isDigit(code:Int):Bool
		return code >= 48 && code <= 57;

	static function isIdentifierStart(code:Int):Bool
		return code == 95 || code >= 65 && code <= 90 || code >= 97 && code <= 122;

	static function isIdentifier(code:Int):Bool
		return isIdentifierStart(code) || isDigit(code);
}
