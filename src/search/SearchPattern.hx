package search;

import editor.Document;

/** One compiled search query, reusable across every file in a workspace job. */
class SearchPattern {
	final query:String;
	final options:SearchOptions;
	final expression:Null<EReg>;
	/** The literal query as UTF-8, lower-case when case is ignored; null when mayMatch cannot tell (see there). */
	final literalBytes:Null<haxe.io.Bytes>;

	/**
		Throws a message for the search to show, after "Invalid search pattern: ", when `query` is a regular expression
		the engine refuses: bad syntax, or a feature it does not match, such as lookaround or a backreference.
	**/
	public function new(query:String, options:SearchOptions) {
		this.query = query;
		this.options = options.copy();
		expression = options.regularExpression ? compile(query, options.caseSensitive) : null;
		var ascii = true;
		for (index in 0...query.length) if (StringTools.fastCodeAt(query, index) >= 128) ascii = false;
		literalBytes = expression != null || query.length == 0 || !options.caseSensitive && !ascii ? null
			: haxe.io.Bytes.ofString(options.caseSensitive ? query : query.toLowerCase());
	}

	/**
		False only when the first `length` bytes of a UTF-8 file cannot hold a match, so a workspace search skips decoding
		a file without one (most files). Looks for a literal query's bytes, folding ASCII case when case is ignored; a
		regular expression or a case-ignoring non-ASCII query is always looked for in the text. Case-ignoring, a file with
		the Kelvin sign or a capital I with a dot, the two characters whose lower case is ASCII, is also looked through.
	**/
	public function mayMatch(bytes:haxe.io.Bytes, length:Int):Bool {
		var needle = literalBytes;
		if (needle == null) return true;
		var count = needle.length, first = needle.get(0), fold = !options.caseSensitive, last = length - count, index = 0;
		while (index <= last) {
			var code = bytes.get(index);
			if (fold && code >= 65 && code <= 90) code += 32;
			if (code == first) {
				var offset = 1;
				while (offset < count) {
					var next = bytes.get(index + offset);
					if (fold && next >= 65 && next <= 90) next += 32;
					if (next != needle.get(offset)) break;
					offset++;
				}
				if (offset == count) return true;
			}
			index++;
		}
		if (fold) for (index in 0...length - 1) {
			var code = bytes.get(index), next = bytes.get(index + 1);
			if (code == 0xC4 && next == 0xB0 || code == 0xE2 && next == 0x84 && index + 2 < length && bytes.get(index + 2) == 0xAA) return true;
		}
		return false;
	}

	static function compile(query:String, caseSensitive:Bool):EReg {
		try {
			return new EReg(query, caseSensitive ? "g" : "gi");
		} catch (failure:Dynamic) {
			// EReg names the engine's error as an enum value; say it in words.
			throw switch std.regex.Regex.compile(query) {
				case Err(Syntax(message, _)): message;
				case Err(Unsupported(feature, _)): 'search does not support $feature';
				case Err(TooLarge): "the pattern is too large";
				case Ok(_): Std.string(failure);
			};
		}
	}

	public function findText(path:String, text:String, ?document:Document, revision:Int = -1):Array<SearchMatch> {
		var result:Array<SearchMatch> = [];
		if (query.length == 0) return result;
		if (expression == null && query.indexOf("\n") < 0 && (options.caseSensitive || query.toLowerCase().length == query.length)) {
			var haystack = options.caseSensitive ? text : text.toLowerCase();
			if (haystack.length == text.length) {
				findLiteralText(path, text, haystack, document, revision, result);
				return result;
			}
		}
		var lines = text.split("\n");
		for (lineIndex in 0...lines.length)
			if (expression == null)
				findLiteral(path, lines[lineIndex], lineIndex, document, revision, result);
			else
				findRegularExpression(path, lines[lineIndex], lineIndex, expression, document, revision, result);
		return result;
	}

	/**
		findLiteral over a whole text at once, with the same matches: `haystack` is `text` lower-cased when the search
		ignores case (the same length). A workspace search reads every file of the folder and most hold no match: one
		search of the text replaces splitting it into lines and lower-casing each one, and only a line with a match is cut
		out. The per-line way was ~80% of what the window allocated while a workspace search ran.
	**/
	function findLiteralText(path:String, text:String, haystack:String, document:Null<Document>, revision:Int, result:Array<SearchMatch>):Void {
		var needle = options.caseSensitive ? query : query.toLowerCase();
		var column = haystack.indexOf(needle, 0);
		var lineIndex = 0, lineStart = 0, line:Null<String> = null;
		while (column >= 0) {
			// Count the line breaks before the match since the start of the line of the last one.
			var nextBreak = text.indexOf("\n", lineStart);
			while (nextBreak >= 0 && nextBreak < column) {
				lineIndex++;
				lineStart = nextBreak + 1;
				line = null;
				nextBreak = text.indexOf("\n", lineStart);
			}
			if (line == null) line = text.substring(lineStart, nextBreak < 0 ? text.length : nextBreak);
			var at = column - lineStart;
			if (!options.wholeWord || isBoundary(line, at - 1) && isBoundary(line, at + query.length)) {
				var matched = line.substring(at, at + query.length);
				result.push(new SearchMatch(path, lineIndex, at, query.length, StringTools.trim(line), matched, document, revision, [matched]));
			}
			column = haystack.indexOf(needle, column + needle.length);
		}
	}

	function findLiteral(path:String, line:String, lineIndex:Int, document:Null<Document>, revision:Int, result:Array<SearchMatch>):Void {
		var needle = options.caseSensitive ? query : query.toLowerCase(), haystack = options.caseSensitive ? line : line.toLowerCase(), from = 0;
		while (from <= haystack.length - needle.length) {
			var column = haystack.indexOf(needle, from);
			if (column < 0) break;
			if (!options.wholeWord || isBoundary(line, column - 1) && isBoundary(line, column + query.length)) {
				var matched = line.substring(column, column + query.length);
				result.push(new SearchMatch(path, lineIndex, column, query.length, StringTools.trim(line), matched, document, revision, [matched]));
			}
			from = column + needle.length;
		}
	}

	function findRegularExpression(path:String, line:String, lineIndex:Int, expression:EReg, document:Null<Document>, revision:Int,
			result:Array<SearchMatch>):Void {
		var from = 0;
		while (from <= line.length && expression.matchSub(line, from)) {
			var position = expression.matchedPos(), column = position.pos, length = position.len;
			if (!options.wholeWord || isBoundary(line, column - 1) && isBoundary(line, column + length)) {
				var captures = [for (index in 0...expression.matchedNum()) expression.matched(index)], matched = expression.matched(0);
				result.push(new SearchMatch(path, lineIndex, column, length, StringTools.trim(line), matched, document, revision, captures, true));
			}
			var next = column + length;
			if (length == 0) {
				if (next >= line.length) break;
				next = nextScalarOffset(line, next);
			}
			from = next;
		}
	}

	static function isBoundary(value:String, index:Int):Bool {
		if (index < 0 || index >= value.length) return true;
		var code = value.charCodeAt(index);
		return !(code >= 48 && code <= 57 || code >= 65 && code <= 90 || code >= 97 && code <= 122 || code == 95 || code >= 128);
	}

	static function nextScalarOffset(value:String, offset:Int):Int {
		var first = value.charCodeAt(offset);
		return first >= 0xD800 && first <= 0xDBFF && offset + 1 < value.length
			&& value.charCodeAt(offset + 1) >= 0xDC00 && value.charCodeAt(offset + 1) <= 0xDFFF ? offset + 2 : offset + 1;
	}
}
