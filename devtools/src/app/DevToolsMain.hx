package app;

import haxeon.ui.host.UiHost;
import haxeon.ui.host.UiHostOptions;
import haxeon.ui.host.UiHostOptions.Capture;
import haxeon.ui.host.UiHostOptions.CaptureTrigger;

class DevToolsMain {
	static function main():Void {
		var endpoint = "";
		var profilerPort = 0;
		var inspectionCapture = "";
		var profileCapture = "";
		var saveInspection = "";
		var capturePath = "devtools-" + Std.int(Sys.time()) + ".hlpc";
		var captureDirectory:Null<String> = null;
		var captureSeconds = 0.0;
		var frameLimit = 0;
		var options = new UiHostOptions();
		options.title = "Haxeon DevTools";
		options.applicationId = "Haxeon.DevTools";
		options.width = 1200; options.height = 850;
		for (arg in Sys.args()) {
			if (StringTools.startsWith(arg, "--endpoint=")) endpoint = arg.substr(11);
			if (StringTools.startsWith(arg, "--profiler-port=")) profilerPort = Std.parseInt(arg.substr(16)) ?? 0;
			if (StringTools.startsWith(arg, "--capture-path=")) capturePath = arg.substr(15);
			if (StringTools.startsWith(arg, "--inspection-capture=")) inspectionCapture = arg.substr(21);
			if (StringTools.startsWith(arg, "--profile-capture=")) profileCapture = arg.substr(18);
			if (StringTools.startsWith(arg, "--save-inspection=")) saveInspection = arg.substr(18);
			if (StringTools.startsWith(arg, "--capture-seconds=")) captureSeconds = Std.parseFloat(arg.substr(18));
			if (StringTools.startsWith(arg, "--capture-dir=")) captureDirectory = arg.substr(14);
			if (StringTools.startsWith(arg, "--smoke-frames=")) frameLimit = Std.parseInt(arg.substr(15)) ?? 0;
		}
		if (captureDirectory != null)
			options.diagnostics.capture = new Capture(captureDirectory, captureSeconds > 0 ? CaptureTrigger.After(captureSeconds)
				: frameLimit > 0 ? CaptureTrigger.Frames(frameLimit) : null);
		else if (frameLimit > 0)
			// It no longer ends the run: only a capture uses it.
			Sys.stderr().writeString("DevTools: --smoke-frames only times a capture (with --capture-dir); use --frames=N to end the run after N frames\n");
		if (endpoint.length == 0 && inspectionCapture.length == 0 && profileCapture.length == 0 && profilerPort == 0)
			throw "DevTools requires an endpoint, profiler port, or capture file";
		var app:Null<DevToolsApp> = null;
		options.contentReady = function() {
			if (app != null && saveInspection.length > 0 && app.hasInspection()) { app.saveInspection(saveInspection); saveInspection = ""; }
			return true;
		};
		UiHost.run(function(host) {
			app = new DevToolsApp(cast host, endpoint, profilerPort, capturePath, inspectionCapture, profileCapture);
			if (Sys.args().indexOf("--start-sampling") >= 0) app.startSampling();
			return app;
		}, options);
	}
}
