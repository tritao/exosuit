package ui;

import config.Settings;
import haxeon.ui.widgets.overlays.Tooltip.TooltipHoverGroup;

import haxeon.ui.Rect;
import haxeon.ui.core.View;
import haxeon.ui.widgets.overlays.Tooltip;
import haxeon.ui.widgets.overlays.Tooltip.TooltipPlacement;

/**
	Editor defaults for UIKit's positioned tooltip. Its settings are final, so the ones callers used to set afterwards
	(startAtAnchorMiddle, fillAnchor, requirePointerMovement, showWhen) are constructor arguments, given by name.
**/
class TabTooltip extends Tooltip {
	public function new(key:String, anchor:View, content:View, boundsProvider:Void->Rect,
			delaySeconds:Float = Settings.DEFAULT_TOOLTIP_DELAY, placement:TooltipPlacement = Below,
			?hoverGroup:TooltipHoverGroup, groupVisible:Bool = false, startAtAnchorMiddle:Bool = false,
			fillAnchor:Bool = false, requirePointerMovement:Bool = false, ?showWhen:Void->Bool) {
		super(key, anchor, content, placement: placement, delaySeconds: delaySeconds, hoverGroup: hoverGroup,
			groupVisible: groupVisible, boundsProvider: boundsProvider, startAtAnchorMiddle: startAtAnchorMiddle,
			fillAnchor: fillAnchor, showWhen: showWhen, requirePointerMovement: requirePointerMovement);
	}
}
