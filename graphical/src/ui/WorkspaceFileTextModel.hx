package ui;

import editor.SyntaxPresentation;
import editor.TextBuffer;
import haxeon.editor.TextDocument;
import haxeon.ui.Color;
import haxeon.ui.TextStyle.TextPaint;
import haxeon.ui.TextStyle.TextPaintRun;
import style.Theme;
import syntax.Highlighter;
import syntax.SyntaxDefinition;
import syntax.SyntaxRegistry;

/** Syntax and retained text state for one immutable remote file snapshot. */
class WorkspaceFileTextModel {
	/** Open models: a highlighter that validated lines in the background redraws the views showing it. */
	static final open:Array<WorkspaceFileTextModel> = [];

	/** Runs the scope of every open model whose highlighter validated lines in the background. */
	public static function recolor(highlighters:Array<Highlighter>):Void
		for (model in open.copy()) if (highlighters.indexOf(model.highlighter) >= 0) model.invalidate();

	public final buffer:TextBuffer;
	public final syntax:SyntaxDefinition;
	public final highlighter:Highlighter;
	public final foregroundProvider:(Int, Int)->Array<TextPaintRun>;
	public final colorRunBufferProvider:(Int, Int, Array<Int>)->Void;
	public final presentation = new std.reactive.Signal<Int>(0);
	public var presentationRevision(default, null):Int = 0;
	var editorTheme:Theme;
	var previousColors:Array<Int> = [];
	var previousThemeRevision:Int = -1;
	var previousColorRevision:Int = -1;
	var disposed:Bool = false;

	public function new(path:String, contents:String, syntaxes:SyntaxRegistry, editorTheme:Theme, ?explicitSyntax:SyntaxDefinition) {
		if (path == null || contents == null || syntaxes == null || editorTheme == null)
			throw "Invalid workspace file text model";
		buffer = new TextBuffer(contents);
		syntax = explicitSyntax == null ? syntaxes.find(path, contents.substr(0, 128)) : explicitSyntax;
		highlighter = new Highlighter(buffer, syntax, syntaxes);
		foregroundProvider = function(start, end) return provideForeground(start, end);
		colorRunBufferProvider = function(start, end, out) provideColorRunBuffer(start, end, out);
		open.push(this);
		updateTheme(editorTheme);
	}

	/** Runs the scope showing this model again (UI thread, outside a build). */
	public function invalidate():Void {
		if (highlighter.colorRevision != previousColorRevision) {
			previousColorRevision = highlighter.colorRevision;
			presentationRevision++;
		}
		presentation.value = presentation.value + 1;
	}

	public function document():TextDocument return buffer.document;

	public function dispose():Void {
		if (disposed) return;
		disposed = true;
		open.remove(this);
		highlighter.dispose();
	}

	public function updateTheme(theme:Theme):Void {
		presentation.value;
		var colors = [theme.editorForeground];
		for (kind in 0...8) colors.push(theme.tokenColor(kind));
		var colorRevision = highlighter.colorRevision;
		var changed = colors.length != previousColors.length || theme.styleRevision != previousThemeRevision
			|| colorRevision != previousColorRevision;
		if (!changed) for (index in 0...colors.length)
			if (colors[index] != previousColors[index]) changed = true;
		if (changed) {
			previousColors = colors;
			previousThemeRevision = theme.styleRevision;
			previousColorRevision = colorRevision;
			presentationRevision++;
		}
		editorTheme = theme;
	}

	function provideForeground(start:Int, end:Int):Array<TextPaintRun> {
		return [for (range in SyntaxPresentation.foregroundText(buffer.document, highlighter, editorTheme, start, end))
			new TextPaintRun(range.start, range.end, TextPaint.colored(color(range.color)))];
	}

	function provideColorRunBuffer(start:Int, end:Int, out:Array<Int>):Void {
		for (range in SyntaxPresentation.foregroundText(buffer.document, highlighter, editorTheme, start, end)) {
			out.push(range.start);
			out.push(range.end);
			out.push(range.color);
		}
	}

	static function color(value:Int):Color
		return Color.fromBytes((value >>> 24) & 255, (value >>> 16) & 255,
			(value >>> 8) & 255, value & 255);
}
