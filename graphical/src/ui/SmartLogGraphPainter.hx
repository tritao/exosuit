package ui;

import haxeon.ui.Canvas.LineCap;
import haxeon.ui.Canvas.LineJoin;
import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutNode.LayoutVisualKind;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Path.PathBuilder;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.theme.Theme;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.text.Text;
import scm.smartlog.SmartLogGraphLayout.SmartLogGraphRow;
import scm.smartlog.SmartLogGraphLayout.SmartLogRowKind;

/** Shared color palette, chrome helpers, and custom vector gutter geometry for SmartLog views. */
class SmartLogGraphPainter {
	public static inline final FULL_ROW_HEIGHT:Float = 54.0;
	public static inline final COMPACT_ROW_HEIGHT:Float = 32.0;
	public static inline final ELISION_ROW_HEIGHT:Float = 24.0;
	public static inline final FULL_LANE_WIDTH:Float = 18.0;
	public static inline final COMPACT_LANE_WIDTH:Float = 14.0;

	public static function laneColor(colorIndex:Int, theme:Theme):Color {
		var tokens = theme.tokens;
		return switch colorIndex {
			case 0: tokens.textSecondary;
			case 1: tokens.accent;
			case 2: Color.rgba(46.0 / 255.0, 174.0 / 255.0, 132.0 / 255.0, 1.0);
			case 3: Color.rgba(228.0 / 255.0, 148.0 / 255.0, 52.0 / 255.0, 1.0);
			case 4: Color.rgba(164.0 / 255.0, 114.0 / 255.0, 232.0 / 255.0, 1.0);
			case 5: Color.rgba(226.0 / 255.0, 98.0 / 255.0, 126.0 / 255.0, 1.0);
			case 6: Color.rgba(56.0 / 255.0, 182.0 / 255.0, 214.0 / 255.0, 1.0);
			default: tokens.accent;
		};
	}

	public static function gutterWidth(maxColumns:Int, compact:Bool):Float {
		var cols = maxColumns < 1 ? 1 : maxColumns;
		var lane = compact ? COMPACT_LANE_WIDTH : FULL_LANE_WIDTH;
		return Math.max(compact ? 26.0 : 34.0, cols * lane + 14.0);
	}

	public static function tint(color:Color, alpha:Float):Color
		return Color.rgba(color.red, color.green, color.blue, alpha);

	public static function pill(text:String, fg:Color, bgAlpha:Float = 0.16, fontSize:Float = 11.0):View {
		var style = new LayoutStyle();
		style.padding = new Insets(1.0, 6.0, 1.0, 6.0);
		style.background = tint(fg, bgAlpha);
		style.radiusTopLeft = style.radiusTopRight = style.radiusBottomLeft = style.radiusBottomRight = 4.0;
		return new Text(text, style, fg, TextStyleOverride.text(fontSize));
	}

	public static function paddedMessage(text:String, color:Color, padV:Float = 10.0, padH:Float = 12.0):View {
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.padding = new Insets(padV, padH, padV, padH);
		return new Text(text, style, color, new TextStyleOverride(null, 12.5, null, TextWrap.WordCharacter));
	}

	public static function scopeButton(label:String, active:Bool, key:String, onClick:Void->Void):Button {
		var style = new LayoutStyle();
		style.height = LayoutAxis.fixed(26.0);
		style.padding = new Insets(4.0, 10.0, 4.0, 10.0);
		return new Button(label, style, onClick, key, true, active ? ButtonVariant.Primary : ButtonVariant.Secondary);
	}

	public static function colorKey(c:Color):String
		return Std.int(c.red * 255) + "," + Std.int(c.green * 255) + "," + Std.int(c.blue * 255) + "," + Std.int(c.alpha * 255);
}

/** Custom-painted graph gutter for a single SmartLog row (rails, smooth Bezier forks, elisions, commit nodes). */
class SmartLogGraphGutter implements View {
	final row:SmartLogGraphRow;
	final maxColumns:Int;
	final compact:Bool;
	final selected:Bool;
	final rowHeight:Float;

	public function new(row:SmartLogGraphRow, maxColumns:Int, compact:Bool = false, selected:Bool = false, ?rowHeight:Float) {
		this.row = row;
		this.maxColumns = maxColumns < 1 ? 1 : maxColumns;
		this.compact = compact;
		this.selected = selected;
		this.rowHeight = rowHeight != null ? rowHeight : switch row.kind {
			case TrunkElision(_): SmartLogGraphPainter.ELISION_ROW_HEIGHT;
			case _: compact ? SmartLogGraphPainter.COMPACT_ROW_HEIGHT : SmartLogGraphPainter.FULL_ROW_HEIGHT;
		};
	}

	public function build(context:BuildContext):ViewRoot {
		var width = SmartLogGraphPainter.gutterWidth(maxColumns, compact);
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(width);
		style.height = LayoutAxis.fixed(rowHeight);

		var theme = context.theme;
		var tokens = theme.tokens;
		var laneW = compact ? SmartLogGraphPainter.COMPACT_LANE_WIDTH : SmartLogGraphPainter.FULL_LANE_WIDTH;
		var leftPad = compact ? 10.0 : 14.0;
		var rowRef = row;
		var isCompact = compact;
		var isSelected = selected;

		var sig = buildSignature(rowRef, maxColumns, rowHeight, isCompact, isSelected, theme);
		var node = new RenderNode(context.id("sl-gutter:" + row.key), LayoutVisualKind.Custom, style);
		node.hitTestSelf = false;
		node.onPaint(function(canvas, geometry) {
			var h = geometry.height;
			var midY = h * 0.5;
			var strokeW = isCompact ? 1.8 : 2.1;

			inline function colX(col:Int):Float return leftPad + col * laneW;

			function drawVertical(col:Int, y0:Float, y1:Float, color:Color, dashed:Bool):Void {
				if (y1 <= y0) return;
				var x = colX(col);
				if (!dashed) {
					var p = new PathBuilder();
					p.moveTo(x, y0).lineTo(x, y1);
					canvas.strokeTransient(p.build(), color, strokeW, LineCap.Round, LineJoin.Round);
				} else {
					var dash = 3.5, gap = 3.5, y = y0;
					var p = new PathBuilder();
					var drew = false;
					while (y < y1) {
						var segEnd = Math.min(y + dash, y1);
						if (segEnd > y) {
							p.moveTo(x, y).lineTo(x, segEnd);
							drew = true;
						}
						y += dash + gap;
					}
					if (drew) canvas.strokeTransient(p.build(), color, strokeW, LineCap.Round, LineJoin.Round);
				}
			}

			for (rail in rowRef.passThroughs) {
				var c = SmartLogGraphPainter.laneColor(rail.colorIndex, theme);
				drawVertical(rail.column, 0.0, h, rail.isPublic ? SmartLogGraphPainter.tint(c, 0.55) : c, rail.dashed);
			}
			for (rail in rowRef.topVerticals) {
				var c = SmartLogGraphPainter.laneColor(rail.colorIndex, theme);
				drawVertical(rail.column, 0.0, midY, rail.isPublic ? SmartLogGraphPainter.tint(c, 0.55) : c, rail.dashed);
			}
			for (rail in rowRef.bottomVerticals) {
				var c = SmartLogGraphPainter.laneColor(rail.colorIndex, theme);
				drawVertical(rail.column, midY, h, rail.isPublic ? SmartLogGraphPainter.tint(c, 0.55) : c, rail.dashed);
			}
			for (curve in rowRef.topCurves) {
				var xFrom = colX(curve.fromColumn);
				var xTo = colX(curve.toColumn);
				var c = SmartLogGraphPainter.laneColor(curve.colorIndex, theme);
				var p = new PathBuilder();
				p.moveTo(xFrom, 0.0).cubicTo(xFrom, midY * 0.72, xTo, midY * 0.45, xTo, midY);
				canvas.strokeTransient(p.build(), c, strokeW, LineCap.Round, LineJoin.Round);
			}

			var nx = colX(rowRef.column);
			var nodeColor = SmartLogGraphPainter.laneColor(rowRef.colorIndex, theme);
			switch rowRef.kind {
				case TrunkElision(_):
					var dotColor = SmartLogGraphPainter.tint(tokens.textSecondary, 0.85);
					var r = 1.6;
					for (dy in [-5.0, 0.0, 5.0]) {
						var dp = new PathBuilder();
						dp.roundRect(nx - r, midY + dy - r, r * 2, r * 2, r);
						canvas.fillTransient(dp.build(), dotColor);
					}
				case WorkingCopy(_, summary):
					var r = isCompact ? 4.5 : 5.5;
					var wcColor = summary.conflicts > 0 ? tokens.danger : tokens.warning;
					var bg = new PathBuilder();
					bg.roundRect(nx - r, midY - r, r * 2, r * 2, r);
					canvas.fillTransient(bg.build(), tokens.surface);
					var ring = new PathBuilder();
					ring.roundRect(nx - r, midY - r, r * 2, r * 2, r);
					canvas.strokeTransient(ring.build(), wcColor, 2.0, LineCap.Round, LineJoin.Round);
					var core = new PathBuilder();
					core.roundRect(nx - 2.0, midY - 2.0, 4.0, 4.0, 2.0);
					canvas.fillTransient(core.build(), wcColor);
				case Commit(commit):
					var r = isCompact ? 4.2 : 5.2;
					if (commit.isHead) {
						var haloR = r + 4.0;
						var halo = new PathBuilder();
						halo.roundRect(nx - haloR, midY - haloR, haloR * 2, haloR * 2, haloR);
						canvas.fillTransient(halo.build(), SmartLogGraphPainter.tint(tokens.accent, 0.22));
						var outer = new PathBuilder();
						outer.roundRect(nx - (r + 1.2), midY - (r + 1.2), (r + 1.2) * 2, (r + 1.2) * 2, r + 1.2);
						canvas.fillTransient(outer.build(), tokens.surface);
						canvas.strokeTransient(outer.build(), tokens.accent, 2.2, LineCap.Round, LineJoin.Round);
						var inner = new PathBuilder();
						inner.roundRect(nx - 2.5, midY - 2.5, 5.0, 5.0, 2.5);
						canvas.fillTransient(inner.build(), tokens.accent);
					} else if (commit.isPublic) {
						var sq = isCompact ? 3.8 : 4.6;
						var p = new PathBuilder();
						p.roundRect(nx - sq, midY - sq, sq * 2, sq * 2, 2.0);
						canvas.fillTransient(p.build(), isSelected ? tokens.accent : tokens.textSecondary);
					} else {
						var p = new PathBuilder();
						p.roundRect(nx - r, midY - r, r * 2, r * 2, r);
						canvas.fillTransient(p.build(), isSelected ? nodeColor : tokens.surface);
						canvas.strokeTransient(p.build(), nodeColor, 2.2, LineCap.Round, LineJoin.Round);
					}
			}
		}, sig);
		return node;
	}

	static function buildSignature(row:SmartLogGraphRow, maxColumns:Int, rowHeight:Float,
			compact:Bool, selected:Bool, theme:Theme):String {
		var tokens = theme.tokens;
		var buf = new StringBuf();
		buf.add("slg:");
		buf.add(row.key);
		buf.add("|c="); buf.add(row.column);
		buf.add("|ci="); buf.add(row.colorIndex);
		buf.add("|mc="); buf.add(maxColumns);
		buf.add("|h="); buf.add(Std.int(rowHeight));
		buf.add("|m="); buf.add(compact ? "c" : "f"); buf.add(selected ? "s" : "n");
		switch row.kind {
			case TrunkElision(_): buf.add("|k=e");
			case WorkingCopy(_, s): buf.add("|k=w"); buf.add(s.conflicts > 0 ? "!" : "");
			case Commit(c):
				buf.add("|k=c");
				if (c.isHead) buf.add("@");
				if (c.isPublic) buf.add("p");
		}
		buf.add("|p=");
		for (r in row.passThroughs) { buf.add(r.column); buf.add(":"); buf.add(r.colorIndex); buf.add(r.dashed ? "d" : ""); buf.add(r.isPublic ? "p;" : ";"); }
		buf.add("|t=");
		for (r in row.topVerticals) { buf.add(r.column); buf.add(":"); buf.add(r.colorIndex); buf.add(r.dashed ? "d" : ""); buf.add(r.isPublic ? "p;" : ";"); }
		buf.add("|b=");
		for (r in row.bottomVerticals) { buf.add(r.column); buf.add(":"); buf.add(r.colorIndex); buf.add(r.dashed ? "d" : ""); buf.add(r.isPublic ? "p;" : ";"); }
		buf.add("|v=");
		for (cv in row.topCurves) { buf.add(cv.fromColumn); buf.add(">"); buf.add(cv.toColumn); buf.add(":"); buf.add(cv.colorIndex); buf.add(";"); }
		buf.add("|th=");
		buf.add(SmartLogGraphPainter.colorKey(tokens.surface)); buf.add("/");
		buf.add(SmartLogGraphPainter.colorKey(tokens.accent)); buf.add("/");
		buf.add(SmartLogGraphPainter.colorKey(tokens.textSecondary)); buf.add("/");
		buf.add(SmartLogGraphPainter.colorKey(tokens.warning)); buf.add("/");
		buf.add(SmartLogGraphPainter.colorKey(tokens.danger));
		return buf.toString();
	}
}
