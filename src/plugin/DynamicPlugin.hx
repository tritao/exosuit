package plugin;

import build.HaxeonSdk;
import command.CommandContext;
import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceFile;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import config.LanguageServerCommand;
import std.code.CodeError;
import std.code.LoadedModule;
import std.code.Patch;
import sys.FileSystem;
import sys.io.File;
import sys.thread.Mutex;

class DynamicPlugin implements Plugin {
	public final manifest:PluginManifest;
	public var lastError(default, null):Null<String>;
	public var revision(default, null):Int = 0;

	final compiler:Compiler;
	final contents:Array<String> = [];
	final sourceStamps:Array<String> = [];
	var module:Null<LoadedModule>;
	var context:Null<PluginContext>;
	var nextPollAt:Float = 0.0;
	var changedAt:Float = -1.0;
	var nextContentAuditAt:Float = 0.0;
	var observationGeneration:Int = 0;
	var compiling:Bool = false;
	var disposed:Bool = false;
	var completion:Null<DynamicCompileCompletion>;
	final completionMutex = new Mutex();
	static final compilerMutex = new Mutex();
	static inline final POLL_SECONDS = 0.25;
	static inline final DEBOUNCE_SECONDS = 0.3;
	static inline final CONTENT_AUDIT_SECONDS = 2.0;

	public function new(manifest:PluginManifest) {
		this.manifest = manifest;
		compiler = new Compiler(standardLibrary());
		compiler.livePatching = true;
		compiler.addFfiInterface("PluginHost.hxi", DynamicEditorApiSource.NATIVE_INTERFACE);
		compiler.enablePublicationTracking();
		compiler.update("pragtical/Editor.hx", DynamicEditorApiSource.CONTENT);
		for (source in manifest.sources) {
			var content = File.getContent(source);
			contents.push(content);
			sourceStamps.push(sourceStamp(source));
			compiler.update(modulePath(source), content);
		}
		var build = compilePlugin(), artifact = BackendArtifacts.hashLink(build.artifact);
		switch LoadedModule.load(BackendArtifacts.hashLinkBytes(artifact).flatten(), artifact.runtimeIdentity) {
			case Ok(loaded):
				module = loaded;
			case Err(error):
				throw new haxe.Exception(error.describe());
		}
		revision = build.revision;
		compiler.acknowledgePublication(build.revision);
	}

	public function id():String
		return manifest.id;

	public function activate(context:PluginContext):Void {
		this.context = context;
		DynamicHostRouter.begin(context, this);
		try {
			requireModule().callVoid(functionId("activate"));
		} catch (error:Dynamic) {
			DynamicHostRouter.end();
			throw error;
		}
		DynamicHostRouter.end();
		for (syntax in manifest.syntaxes)
			context.addSyntax(syntax.definition());
		for (command in manifest.commands) {
			var stableId = functionId(command.functionName);
			context.addCommand(command.name, function(editor:CommandContext) {
				requireModule().callVoid(stableId);
			});
			if (command.key > 0)
				context.bind(command.key, command.modifiers, [command.name]);
		}
	}

	public function deactivate(context:PluginContext):Void {
		requireModule().callVoid(functionId("deactivate"));
		this.context = null;
	}

	public function update(now:Float):Bool {
		var published = publishCompletion();
		if (now < nextPollAt) return published;
		nextPollAt = now + POLL_SECONDS;
		var observedChange = false;
		for (index in 0...manifest.sources.length) {
			var stamp = sourceStamp(manifest.sources[index]);
			if (stamp != sourceStamps[index]) {
				sourceStamps[index] = stamp;
				observedChange = true;
			}
		}
		var audit = false;
		if (now >= nextContentAuditAt) {
			nextContentAuditAt = now + CONTENT_AUDIT_SECONDS;
			audit = true;
		}
		if (observedChange) {
			changedAt = now;
			observationGeneration++;
		} else if (audit) changedAt = now;
		if (changedAt < 0.0 || now - changedAt < DEBOUNCE_SECONDS) return published;
		changedAt = -1.0;
		requestRefresh();
		return published;
	}

	public function requestRefresh():Bool {
		if (compiling || disposed) return false;
		var generation = observationGeneration;
		compiling = true;
		core.Threads.start("exo.plugin.build", function() {
			var build:Null<CompileResult> = null, error:Null<String> = null;
			compilerMutex.acquire();
			try {
				if (updateCompilerSources()) build = compilePlugin();
			} catch (failure:Dynamic) {
				error = Std.string(failure) + haxe.CallStack.toString(haxe.CallStack.exceptionStack());
			}
			compilerMutex.release();
			completionMutex.acquire();
			if (disposed) {
				if (build != null && !build.unchanged) compiler.rejectPublication(build.revision);
				compiling = false;
			} else {
				completion = new DynamicCompileCompletion(generation, build, error);
			}
			completionMutex.release();
		});
		return true;
	}

	public function refresh():Bool {
		try {
			if (compiling) return false;
			var changed = updateCompilerSources();
			if (!changed) {
				lastError = null;
				return false;
			}
			return publish(compilePlugin());
		} catch (error:Dynamic) {
			lastError = Std.string(error) + haxe.CallStack.toString(haxe.CallStack.exceptionStack());
			return false;
		}
	}

	function updateCompilerSources():Bool {
		var changed = false;
		for (index in 0...manifest.sources.length) {
			var content = File.getContent(manifest.sources[index]);
			if (content != contents[index]) {
				contents[index] = content;
				compiler.update(modulePath(manifest.sources[index]), content);
				changed = true;
			}
		}
		return changed;
	}

	function publishCompletion():Bool {
		completionMutex.acquire();
		var finished = completion;
		completion = null;
		completionMutex.release();
		if (finished == null) return false;
		compiling = false;
		if (finished.generation != observationGeneration) {
			if (finished.build != null && !finished.build.unchanged) compiler.rejectPublication(finished.build.revision);
			return false;
		}
		if (finished.error != null) {
			lastError = finished.error;
			return false;
		}
		if (finished.build == null) {
			lastError = null;
			return false;
		}
		return publish(finished.build);
	}

	function publish(build:CompileResult):Bool {
		var settled = build.unchanged;
		function acknowledge():Void {
			if (settled) return;
			settled = true;
			compiler.acknowledgePublication(build.revision);
		}
		function reject():Void {
			if (settled) return;
			settled = true;
			compiler.rejectPublication(build.revision);
		}
		try {
			var reloaded:Result<Void, CodeError> = Ok();
			var artifact = BackendArtifacts.hashLink(build.artifact), patchBytes = artifact.patchBytes;
			if (patchBytes != null && !build.requiresReload) {
				var current = requireModule();
				if (build.revision > revision && patchBytes.length > 0 && build.changedFunctions.length > 0) {
					switch current.apply(new Patch(revision, build.revision, patchBytes, build.changedFunctions)) {
						case Ok(_):
							revision = build.revision;
							acknowledge();
						case Err(_):
							reloaded = reload(build, acknowledge);
					}
				} else {
					reloaded = reload(build, acknowledge);
				}
			} else if (build.requiresReload) {
				reloaded = reload(build, acknowledge);
			} else {
				// Nothing the runtime runs changed, so there is nothing to apply. Handing the revision back keeps the
				// compiler at the one the runtime has, which the next patch must start from. A build the compiler found
				// unchanged (the published revision's source restored after a failed compile) left nothing pending.
				reject();
			}
			return switch reloaded {
				case Ok(_):
					lastError = null;
					true;
				case Err(error):
					reject();
					lastError = error.describe();
					false;
			};
		} catch (error:Dynamic) {
			reject();
			lastError = Std.string(error) + haxe.CallStack.toString(haxe.CallStack.exceptionStack());
			return false;
		}
	}

	static function sourceStamp(path:String):String {
		var metadata = core.LocalFiles.metadata(path);
		return metadata == null ? "missing" : Std.string(metadata.size) + ":" + Std.string(metadata.modified);
	}

	public function dispose():Void {
		completionMutex.acquire();
		disposed = true;
		var finished = completion;
		completion = null;
		if (finished != null && finished.build != null && !finished.build.unchanged) compiler.rejectPublication(finished.build.revision);
		completionMutex.release();
		var loaded = module;
		if (loaded != null)
			loaded.dispose();
		module = null;
	}

	public function callInt(name:String):Int
		return requireModule().callInt(functionId(name));

	public function callStringArg(name:String, value:String):Void
		requireModule().callStringArg(functionId(name), value);

	public function diagnostic():Null<String>
		return lastError;

	public function busy():Bool
		return compiling;

	function compilePlugin():CompileResult {
		try {
			compiler.setExportedFunctions(exportedFunctions());
			return compiler.compile(manifest.entry);
		} catch (error:CompileError) {
			var diagnostic = error.diagnostic;
			throw '${diagnostic.span.file.path}:${diagnostic.span.start}: ${diagnostic.code}: ${diagnostic.message}';
		}
	}

	/**
		The functions the host calls by name: every module-level function of the entry module, and every static function of
		the class named like it, as `<entry>.<name>`. A HashLink build keeps only what its roots reach (`main`, initializers
		and the exports), and nothing in a plugin calls `activate`, its commands or the callbacks it registers by name, so
		each is an export, which is also the name the loaded module gives it.
	**/
	function exportedFunctions():Array<String> {
		var names:Array<String> = [];
		for (index in 0...manifest.sources.length) {
			var path = modulePath(manifest.sources[index]);
			if (path != manifest.entry + ".hx")
				continue;
			var program = new Parser(new Lexer(new SourceFile(path, contents[index])).tokenize()).parseProgram();
			for (fn in program.functions)
				names.push(manifest.entry + "." + fn.name);
			for (declaration in program.classes)
				if (declaration.name == manifest.entry)
					for (method in declaration.methods)
						if (method.isStatic)
							names.push(manifest.entry + "." + method.name);
		}
		return names;
	}

	function reload(build:CompileResult, acknowledge:Void->Void):Result<Void, CodeError> {
		var artifact = BackendArtifacts.hashLink(build.artifact),
			previous = requireModule(),
			previousRevision = revision,
			previousStateVersion = previous.callInt(functionId("stateVersion")),
			state = previous.callString(functionId("saveState")) ?? "";
		var replacement:LoadedModule;
		switch LoadedModule.load(BackendArtifacts.hashLinkBytes(artifact).flatten(), artifact.runtimeIdentity) {
			case Ok(loaded):
				replacement = loaded;
			case Err(error):
				return Err(error);
		}
		var activeContext:Null<PluginContext> = null;
		var swapped = false;
		try {
			var nextStateVersion = replacement.callInt(requiredId(replacement, "stateVersion"));
			if (context == null)
				throw 'plugin "${manifest.id}" has no active host context';
			activeContext = context;
			swapped = true;
			deactivate(activeContext);
			activeContext.dispose();
			activeContext.reset();
			module = replacement;
			revision = build.revision;
			if (previousStateVersion == nextStateVersion)
				replacement.callStringArg(requiredId(replacement, "restoreState"), state);
			activate(activeContext);
		} catch (error:Dynamic) {
			if (swapped && activeContext != null) {
				module = previous;
				revision = previousRevision;
				try replacement.dispose() catch (_:Dynamic) {}
				try {
					activeContext.dispose();
					activeContext.reset();
					activate(activeContext);
				} catch (rollbackError:Dynamic) {
					try activeContext.dispose() catch (_:Dynamic) {}
					this.context = null;
					throw 'plugin reload failed (${Std.string(error)}) and rollback activation failed (${Std.string(rollbackError)})';
				}
			} else {
				try replacement.dispose() catch (_:Dynamic) {}
			}
			throw error;
		}
		acknowledge();
		try previous.dispose() catch (_:Dynamic) {}
		return Ok();
	}

	function functionId(name:String):Int
		return requiredId(requireModule(), name);

	/** The stable id of `name` in `loaded`, as the module names it: a module-level function plainly, else qualified. */
	function requiredId(loaded:LoadedModule, name:String):Int {
		var direct = loaded.functionId(name);
		if (direct != null)
			return direct;
		var qualified = manifest.entry + "." + name;
		var resolved = loaded.functionId(qualified);
		if (resolved != null)
			return resolved;
		throw 'plugin is missing exported function "$qualified"';
	}

	function requireModule():LoadedModule {
		if (module == null)
			throw 'plugin "${manifest.id}" has no loaded module';
		return module;
	}

	/**
		The standard library the plugin compiler reads, which is the one of the Haxeon this program was built with, found
		without depending on the working directory:
		1. the SDK named by `HAXEON_SDK` (Haxeon's launcher and scripts/haxeon_cli.py set it);
		2. the SDK the running program is in (`hl` in an SDK's `bin`, its manifest one folder up);
		3. a `stdlib` beside the program, where an installed Exosuit has it (scripts/stage-runtime.sh);
		4. the Haxeon checkout's: `HAXEON_ROOT`, or the `haxeon` folder above the program, then above the working directory.
		Throws, naming what it tried, when none is there.
	**/
	static function standardLibrary():String {
		var sdk = HaxeonSdk.current();
		if (sdk != null)
			return HaxeonSdk.stdlib(sdk);
		var program = config.ApplicationPaths.installRoot();
		for (home in [haxe.io.Path.directory(program), program])
			if (home.length > 0 && FileSystem.exists(haxe.io.Path.join([home, HaxeonSdk.MANIFEST])))
				return HaxeonSdk.stdlib(home);
		var beside = haxe.io.Path.join([program, "stdlib"]);
		if (FileSystem.exists(beside) && FileSystem.isDirectory(beside))
			return beside;
		var root = Sys.getEnv("HAXEON_ROOT");
		if (root == null || root.length == 0)
			root = LanguageServerCommand.findCompilerRoot(program);
		if (root == null)
			root = LanguageServerCommand.findCompilerRoot(Sys.getCwd());
		var checkout = root == null ? null : haxe.io.Path.join([root, "stdlib"]);
		if (checkout != null && FileSystem.exists(checkout) && FileSystem.isDirectory(checkout))
			return checkout;
		throw 'Plugins need the Haxeon standard library: none in HAXEON_SDK, an SDK or stdlib beside $program, HAXEON_ROOT or a haxeon checkout above the program or the working directory';
	}

	static function modulePath(path:String):String {
		var slash = path.lastIndexOf("/"),
			name = slash < 0 ? path : path.substring(slash + 1);
		return name;
	}
}
