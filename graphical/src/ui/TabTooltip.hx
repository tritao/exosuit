package ui;

import config.Settings;
import haxeon.ui.widgets.overlays.Tooltip.TooltipHoverGroup;

import haxeon.ui.Rect;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.overlays.Tooltip;
import haxeon.ui.widgets.overlays.Tooltip.TooltipPlacement;

/**
	Editor defaults for UIKit's positioned tooltip. Its settings are final, so the ones callers used to set afterwards
	(startAtAnchorMiddle, fillAnchor, requirePointerMovement, showWhen) are constructor arguments, given by name. It holds
	the Tooltip rather than extending it: a subclass constructor stands for Tooltip's, which does not let it keep the
	closures it passes on.
**/
class TabTooltip implements View {
	final key:String;
	final tooltip:Tooltip;

	public function new(key:String, anchor:View, content:View, @:escaping boundsProvider:Void->Rect,
			delaySeconds:Float = Settings.DEFAULT_TOOLTIP_DELAY, placement:TooltipPlacement = Below,
			?hoverGroup:TooltipHoverGroup, groupVisible:Bool = false, startAtAnchorMiddle:Bool = false,
			fillAnchor:Bool = false, requirePointerMovement:Bool = false, onlyWhenTruncated:Bool = false) {
		this.key = key;
		tooltip = new Tooltip(anchor, content, placement: placement, delaySeconds: delaySeconds, hoverGroup: hoverGroup,
			groupMember: hoverGroup != null ? key : null, groupVisible: groupVisible, boundsProvider: boundsProvider,
			startAtAnchorMiddle: startAtAnchorMiddle, fillAnchor: fillAnchor, onlyWhenTruncated: onlyWhenTruncated,
			requirePointerMovement: requirePointerMovement);
	}

	public function build(context:BuildContext):ViewRoot
		return key.length > 0 ? context.buildKeyed(new Key(key), tooltip) : context.build(tooltip);
}
