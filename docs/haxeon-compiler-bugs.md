# Haxeon compiler bugs

Bugs in the haxeon compiler that we hit while working on exosuit, with what we know about each. Add every one you
find, even when you work around it, so there is a record. A behaviour that may be deliberate (haxeon is stricter
than stock Haxe in places) is listed under "Unclear" until someone decides.

Each entry: the symptom (the exact error), a minimal repro if we have one, what we think causes it, the workaround,
and the status.

This is a history of findings, not a list of current language restrictions. **Current checkout** notes below are
source checks against the Haxeon submodule, not reruns of the original Exosuit reproductions. Branch and upstream
status in the original reports refers to the dates of those reports.

## Open

### Required scalar abstracts can throw during wire decoding (Windows HL, a60e38c3a3c7)

Run this as `haxeon Probe.hx` outside a project:

```haxe
import std.wire.JsonWire;
abstract Distance(Float) from Float to Float {}
typedef Reading = { var length:Distance; }
function main():Void {
    var input:Reading = {length: 1.5};
    trace(JsonWire.decode<Reading>(JsonWire.encode(input)));
}
```

Instead of returning `Ok`, the generated record reader throws `Uncaught exception: Null access`
at `nullable-scalar:require:F64` and the process exits 1. Replacing both uses of `JsonWire` and
its import with `MessagePack` reproduces it. The field is present; the failure is inside the
generated value decoder. Use `Float` in the wire record and wrap the value after decoding.

### Address-only C records hit contradictory initialization checks (a60e38c3a3c7)

With the default strict policy, `haxeon run -W error` on a project containing
`@:value @:repr("C") class Pair { public var x:Float32; public var y:Float32; }`
reports `E1005` (initialize both fields). Giving them initializers instead produces
`E1022` (native value fields cannot have initializers). The strict field check and
the native record rules disagree. Leave the declarations uninitialized and apply
`@:nullSafety(Off)` to this record only. Initialize the pointed-to storage before use.

### Windows guide check sees extra carriage returns (a60e38c3a3c7)

From the Haxeon checkout, `haxeon tests/integration/test-docs-guides.hx --only wire-and-rpc`
builds and runs the example successfully but reports an output mismatch. The captured
`run.log` ends each line with CR CR LF; the fixture uses LF. The check normalizes CR LF
once, leaving a stray CR. Comparing after normalizing the doubled carriage returns
matches exactly. The source of the extra CR in the capture path is unconfirmed;
keep the portable expected output unchanged.

### The language server answered nothing for a file outside every project (found 2026-12-06, goal-1206b track R)

Big.hx is Exosuit's graphical/src/ui/ExosuitApp.hx copied alone into a folder with no project
(`evidence/b-bighx/loose`). Fixed on haxeon branch `goal-1206b-r2` (b240dd6ca, 6112c73ad, 0348213a8, on M's goal-1206b-lspfix d4073c6b2);
evidence and probe: `exosuit-wt/goal-1206b/evidence/r-lsp-robust/`.

- **No configuration, so no SDK packages.** A workspace root no project configures was an unconfigured source root
  (`ProjectWorkspace.discover`) and `configurationFor` returned null for its files: the SDK's bundled packages were
  invisible, so `import haxeon.ui.Color` was `E2001: Missing module "haxeon.ui.Color"`. Fixed: such roots get an
  implicit configuration of the root plus every package in `packages/` beside the stdlib, with their package scopes.
- **The first missing module failed the whole file.** `ModuleReachability.finish` threw E2001 at 1:1 before any
  typing, so nothing was indexed: definition and hover of the file's own methods were null ("No definition found").
  Fixed for analysis-only sessions (the language server; a build still fails the same way, E2001 exit 1): a missing
  module gets a placeholder module whose types are `Dynamic` and E2001 on the import's line; an unknown type in a
  declaration and an unknown bare variable in a body are typed `Dynamic` with their diagnostic.
- **A failed body did not bind bare member names** (`dock = makeDock()`): only locals and `this.member`. Fixed in
  `SemanticIndex.indexRecoveredFunction`.
- **Only the first request said why.** After a failed analysis the first definition answered "analysis failed: ...",
  later ones a silent null (`foregroundAnalysisFailure` was reset and the deferred path returned early). The cause now
  stays until the file changes.
- **Import lines needed typing.** Definition and hover on `import a.b.C` now resolve the module path on the class paths
  without typing; a missing module answers null (its import has the diagnostic).
- **Rename** is refused while the file has an unresolved name (its Dynamic uses are not known), with that diagnostic.
- **Found by review and fixed before landing:** tolerated diagnostics outlived their text (`myV`, `myVa` stayed reported
  after `myVariable` was typed) and kept old sources alive; they lost the "Import X" quick fix; a placeholder shadowed a
  module created later (Missing until restart) and placeholders piled up; placeholders showed in workspace symbols and
  the completion index; import-line navigation read another configuration's compiler, missed lazily loaded stdlib
  modules (`import haxe.Json`) and replaced typed hover; the SDK's packages reached configured projects' compilers.
  A second review: pruning tolerated entries by byte offset hid a body's real error after an edit above it, and kept a
  same-length overtype's; they are now kept per function (`DeclarationIndex.toleratedIn`), dropped when that body is
  typed again and moved by line text otherwise. Placeholders were removed without `remove`'s bookkeeping (now released
  and recorded as removed), were analysis targets and showed in references and hierarchies; opening a project's file
  turned the loose root's SDK configuration off. A third: after a declaration change the new index started empty while
  only the selected bodies were typed again (an untouched body's error vanished and rename was allowed): the bodies
  that had an entry are now typed again with the selected ones (carrying entries over instead kept errors the user had
  fixed by declaring the name, found by the fourth review); a kept diagnostic gathered its import suggestions again each analysis; identical lines all moved
  to one; the function being typed was not restored when a body failed.
- **Known, not fixed:** a static call on a placeholder (`Missing.make()`) and an unknown class in `new X()` or an
  unknown function call still fail their body (navigation in
  it falls back to the syntax index); hover of `total` in `trace(total)` said `String` for an Int local; a release SDK
  (no `packages/` beside its stdlib) gets no implicit packages; LspProtocolMain also fails, on base too, "removing an
  overlapping child folder ..." and, past it, "Unknown source path ...stdlib/haxe/CallStack.hx" in
  callHierarchy/outgoingCalls; placeholder types are fixed at creation; a failed body's syntax binding can bind
  object-literal keys; the TEMP manifest is not written atomically; a missing module's span search can land in a
  comment; a workspace with both a project folder and a loose folder gives the loose one no SDK packages. In a file with any import, `Foo.make()` for a type in another package is E1007 without an import suggestion
  (a build says the same).

### The language server writes text-mode standard output on Windows (found 2026-12-06, goal-1206 t3-mem)

- **Symptom:** every LSP frame from `out/tools/LspMain-*.hl` starts `Content-Length: N\r\r\n\r\r\n`; a client that
  looks for `\r\n\r\n` never finds a header. Exosuit's language client ended the server after 8 KiB and restarted it
  every ~30 s, so on main (haxeon fbfdda405) the Haxe language features never became ready on Windows.
- **Repro:** start `hl.exe out/tools/LspMain-<key>.hl --stdlib=<haxeon>/stdlib`, send `initialize`, read the raw bytes.
- **Cause:** `LspMain.binaryStdio` is `@:hlNative("haxeon_runtime", "__sys_binary_stdio")` only under
  `#if (hl && !haxeon)`; the tool is built by Haxeon, so the switch is an empty function and the C runtime keeps
  stdout in text mode (each `\n` becomes `\r\n`).
- **Workaround:** Exosuit's JsonRpcTransport accepts any number of `\r` before a header line's `\n`.
- **Current checkout:** `src/LspMain.hx` calls `std.io.Stdio.setBinary()` before opening the streams.
  Its native binding (`native/runtime/fs.c`, `__fs_standard_binary`) switches both streams to binary on Windows.

### The language server keeps IR objects it never lowers with (found 2026-12-06, goal-1206 t3-mem)

- **Symptom:** LspMain private bytes 842 MB after one of Exosuit's files, 2.1 GB after two, 2.5 GB after six
  (`evidence/t3-mem/d/lsp-ab-*.log`). A live-heap census at the peak (`HL_GC_CENSUS_AT=0`) puts 460 MB of 1.16 GB
  live in `SessionState.irObjects` (`KeptObject.inputs` 302 MB, `.declaration` 154 MB), then
  `ProgramPurity.signatures` 107 MB and `ModuleState.semanticModel` 122 MB.
- **Cause:** analysis runs the frontend with `lowerToIr = false`, but `publishObjects` still made and kept an IR object
  per class and structure of the typed closure, holding the typed declarations they came from.
- **Fix (haxeon branch goal-1206-t3-lsp-mem 2ad9865e1, not upstream):** `Compiler.analysisOnly`, set by
  `LanguageService` for LspMain, skips the objects; such a compiler refuses to build. Medians (old 4 runs, new 3):
  840 -> 838 MB after one file, 2070 -> 1496 MB after two, 2530 -> 2131 MB after six; the same diagnostics.
- **Status:** the remaining size is the typed closure's semantic models and the GC keeping its pages mapped after the
  peak (536 MB live in 1409 MB mapped at the end before the fix).
- **Current checkout:** `LspMain` constructs its local `LanguageService` with `analysisOnly = true`;
  `FrontendCompilation` skips publishing IR objects for this analysis.

### The language server keeps a typed compiler per project and recovers modules nobody analysed (found 2026-12-06, goal-1206b M)

- **Symptom:** on haxeon c2b9d067f LspMain is 2152-2379 MB private after six of Exosuit's files (graphical, src, agent;
  `evidence/m-lsp/ab-base-*.log`, `tools/lsp-files.py`). A live-heap census at the end (`HL_GC_CENSUS_AT=0`,
  `evidence/m-lsp/census-6files.err`, gc70) has 1041 MB live in 1547 MB mapped: 420 MB in the configuration compilers
  the service is not using (`LanguageService.configurationCompilers`), 245 MB of `ModuleState.recoveredSemanticModel` and
  60 MB of `recoveredTokens`, against 76 MB of semantic models of the active typed closure.
- **Cause:** (1) `LanguageService.configure` kept up to three compilers, one per project configuration (scope and FFI),
  each typing its own copy of the closure; `ProjectWorkspace.configurationFor` picked the project by class-path depth and
  id, so a file of `src`, which every Exosuit app's build owns, could move the server to another configuration. The
  first `configure` at `initialize` makes one more for `configurations[0]`. (2) After any failed analysis (any
  diagnostic error in the closure), `recoverCurrentSyntax` parsed with recovery and indexed every module of the
  workspace without a syntax tree: the server loads every source of every source root (about 2,000 modules here), so
  modules no analysis had read got syntax models too.
- **Fix (haxeon branch goal-1206b-m, c2e8b8ad4 + 761cec1e9, not upstream):** `configurationFor(path, current)` keeps the
  configuration last given to the service when its project owns the file; the service keeps one configuration compiler
  (`configurationCompilerLimit`); recovery after a failed analysis covers the modules an analysis reached and those the
  entry reaches through dependencies and imports. Six files: 2152-2379 -> 1064-1090 MB (4 vs 2 runs), the same
  diagnostics; graphical -> agent -> graphical: 1840-1861 -> 1241-1551 MB, and going back to the graphical project
  answers about 2 s later (its closure is typed again). With one compiler, workspace/diagnostic and a workspace folder
  change analyse their modules grouped by configuration (one compiler change per configuration, not per module) and
  read each module's diagnostics from its configuration's compiler; Exosuit's client sends neither request.
- **Status:** the rest is one typed closure (~0.7-1.3 GB private for the graphical app) and every workspace source held
  as a module. tritao's `feature/partial-source-recovery` (Sep 2026, not merged) improves recovery and edit latency but
  still preloads every source and recovers every module.
- **Current checkout:** `LanguageService.configurationCompilerLimit` defaults to two, not the experimental limit
  of one above. The memory measurements are specific to those earlier builds.

### The language server overflows its stack naming a type for the editor (found 2026-12-06, goal-1206b M)

- **Symptom:** opening `graphical/src/ui/ExosuitApp.hx` in its project (alone, or after other files) and asking for a
  definition answers after 12-14 s "Language analysis could not complete: Stack overflow"; the next request hangs and
  LspMain ends with 0xC0000005 (0xC00000FD under a debugger). Exosuit restarts it three times, then disables it.
  Repros: `evidence/b-bighx/lsp_probe.py` (ExosuitApp.hx alone), `evidence/m-lsp/tools/crash-run.sh` (eleven files).
- **Cause:** `SemanticIndex.displayType`, which names each function's argument and result types for signatures and
  hover while `FrontendCompilation.publishFunctions` indexes a module, and `LanguageService.compilerTypeName` fell back
  to `Std.string(type)` for the types they do not spell (abstracts, anonymous structures, ...). `Std.string` prints a
  `CompilerType`'s whole object graph (declaration ids, anonymous fields, monomorph cells), which for Exosuit's types
  recursed through HashLink's `hl_buffer_rec` until the 8 MB dispatcher thread overflowed. With the recursion capped
  (a diagnostic HashLink patch, `evidence/m-lsp/hl-buffer-depthcap.patch`) the same analysis built a string of several
  GB (9 GB private on ExosuitApp.hx alone). `compiler/types/Type.hx` already says never to stringify a `CompilerType`.
- **Fix (haxeon branch goal-1206b-lspfix, e762943e1, not upstream):** both use `SemanticSignature.display`, the source
  spelling (`Foo<Args>`, `{a:Int}`, a recursive structure by its typedef name), which never throws; `SemanticSignature.type`
  is an identity key (`abstract:Foo<>`, `$anon:<digest>`) and throws on an open structure. ExosuitApp.hx alone:
  definition, hover and completion answer, first definition ready in about 15-25 s, peak about 2.1 GB; of 695 hovers on
  its declarations, the 23 that showed an abstract or a structure now spell it, the rest are unchanged.
- **Current checkout:** both `SemanticIndex.displayType` and `LanguageService.compilerTypeName` use
  `SemanticSignature.display`.

### A failed analysis stopped the language server (found 2026-12-06, goal-1206b M)

- **Symptom:** after the overflow above the language server answered the request with "Language analysis could not
  complete: Stack overflow", then the next request hung (120 s in the probe) and the process later ended with
  0xC0000005. With both fixed, every later request still re-ran the failing analysis (about 11 s each).
- **Cause:** (1) The overflow came inside HashLink's allocator, which held the GC global lock; the exception unwound past
  `gc_global_lock(false)`, so the thread reading stdin and the sweeper blocked at their next allocation (thread stacks
  of the hung server: `evidence/m-lsp/hang-recoveronly/`). (2) Windows removes a thread's stack guard page when it raises
  a stack overflow; HashLink turns the overflow into a Haxe exception, but nothing put the guard page back, so the next
  overflow on that thread ran past the stack with no handler able to run. (3) `LspProtocol.ensureAnalyzed` kept no
  record of a failed analysis: requests on the file analysed it again.
- **Fix (haxeon goal-1206b-lspfix 124a22457 + d4073c6b2, HashLink 3fd3c58e + a634b061, not upstream):** on Windows
  the slow allocation path throws "Stack overflow" before it takes the lock when less than 256 KB of stack is left (only
  the exception's own message is allocated past that);
  `hl_stack_overflow_recover` (`_resetstkoflw`), exposed as `std.thread.Thread.recoverStackOverflow`, which the
  dispatcher calls before each task; the protocol keeps each foreground analysis failure until `analysisGeneration`
  moves (an edit, a watched-file or configuration change) and answers it at once, for the failures the sources decide
  (compile errors, a stack overflow). Without the root-cause fix,
  ExosuitApp.hx now answers the first request with the error after about 11 s and the rest in 0-2 ms, and the server
  stays up. Test: `tests/programs/std-thread-stack-overflow.hx` (exit 42; without the recovery call it ends 0xC0000005).

Found while timing live edits (goal 12-06, track T2, haxeon branch `goal-1206-t2-live`).

### A resumed live session cannot compile: "Ordinary C pointer result ... requires @borrowed or @owned metadata"

- **Symptom:** after the compiler worker of a `run.py --live` session exits (idle, a new watch, a crash), the next build
  prints `resuming the published live module ...` and fails with `Ordinary C pointer result "NativeKit.nk_last_error"
  requires @borrowed or @owned metadata before execution`; every later edit fails the same way until
  `graphical/build/host/live.hl.live.state` and `.live.full` are moved aside.
- **Repro:** a patchable build of graphical (`haxeon build --compiler-only --patchable --output .../live.hl`) with
  `HAXEON_COMPILER_IDLE_SECONDS=15`, wait 40 s (the worker records its history and exits), edit a body, build again.
- **Cause:** `Compiler`'s resuming constructor registered the FFI interfaces before their projections; a new session
  (`CompilerSession.prepare`) registers the projections first.
- **Status:** fixed in haxeon `3f29b0baa` (goal-1206-t2-live): the resumed build publishes revision 2 as a patch. Open: that
  first resumed build took 66-80 s and its patch changes 6794 functions, so the first edit after a restart is still slow.

### Adding a class to a program that calls Type.getClass reloaded instead of patching

- **Symptom:** in `run.py --live`, adding `class LiveAddedLabel { public static function line():String ... }` reloaded
  the app (`global_layout_changed runtime.TypeDescriptor.$of:ui:LiveAddedLabel`), although the live editing guide says a
  new class patches; the window closed and reopened.
- **Cause:** `Type.getClass`'s generated lookup gave every class a type descriptor, a static field, and a patch cannot add
  a static field.
- **Status:** fixed for classes with no instance member (static helpers) in haxeon `8278fdfeb`: they get no
  descriptor from `Type.getClass` (they have no instances). Open: a new class with instances still adds a descriptor and
  reloads; so does deleting a class (`object_removed`).

### A watch rebuild returned 20-26 s after its patch applied: the client retired other workers on every compile

- **Symptom:** in `run.py --live` an edit applied ~1.5 s after the save, but the watch's rebuild returned only ~26 s later
  and the watch took no other save meanwhile (a second edit waited 16-17 s to be noticed).
- **Cause:** after each compile `CompilerClient` took the machine-wide session lock and asked every resident worker over
  the count limit (4; Windows cannot measure their memory) to retire, waiting up to 1 s per busy worker.
- **Status:** fixed in haxeon `8d2ba8581`: a watch's build returns once its compile does and leaves the pass to the
  watch's idle work, at most every 30 s, as a short pass (0.2 s for the lock, 0.1 s per answer, 0.3 s in all; a worker
  that does not answer in time counts as retiring); a one-shot build still retires before it returns. Measured with
  `measure.ps1 -Live -Drive live_edits`: rebuild return after the patch 26.6 s -> 67 ms (string) and
  98 ms (body), medians of 5 (t2-final-sb-a). The pass itself took 31-39 s
  on a machine with ~20 workers; haxeon `462d4e129` stops a one-shot build's pass after 2 s (2.07 s measured).

### A live edit's compile request waited ~45 s for the machine-wide session lock

- **Symptom:** in `run.py --live` a body edit applied 48.6 s after the save; its worker compiled in 1.3 s (run t2-b3-h).
- **Cause:** every compile request took the machine-wide session lock (`CompilerClient.lockSessions`) before connecting
  to its worker, and any build that publishes and launches a worker holds that lock, for tens of seconds when it
  compiles a new worker's bytecode (another project's build on this machine).
- **Status:** fixed in haxeon `e13925265`: a watch that has compiled live with its worker connects holding only that
  worker's start lock; a live worker refuses to retire, which is what the machine-wide lock guarded the connection
  against. In run t2-final-sb-a the longest request of 10 edits took
  1.8 s; the 45 s wait was sporadic, so this run does not prove it gone.

Found during the port to haxeon upstream `ff7e29aac` + our commits (`exosuit-upstream` 5d2c7ab19), 2026-11-17. Each
entry has the minimal source.

### An empty array literal nested in an object inside an array: "element type ... reached IR generation unresolved"

- **Symptom:** `Internal error: the type of the element type of this empty array reached IR generation unresolved`,
  with no file or line, after typing succeeds. Seen at `src/syntax/BuiltinSyntax.hx:227` (`patterns: []`).
- **Repro:** `static function g():Dynamic return {patterns: [{patterns: []}]};` fails; `{patterns: []}` alone and
  `{patterns: [{patterns: ([] : Array<Dynamic>)}]}` compile (`S2/emptyarray`).
- **Cause:** not known. The empty array's element type is left as an open monomorph when the expected type is Dynamic.
- **Workaround:** `([] : Array<Dynamic>)` (BuiltinSyntax).
- **Status:** open.

### A default argument value is resolved in the caller's module, not the declaring one

- **Symptom:** `E1005: Unknown variable "config"` for `delaySeconds:Float = config.Settings.DEFAULT_TOOLTIP_DELAY`
  (`graphical/src/ui/TabTooltip.hx`) unless some other module of the closure loaded `config.Settings`; and
  `E1005: Unknown variable "MessagePackReader"` in any module that uses `haxeon.wire.MessagePackFrame`, whose
  `?maxPayload:Int = MessagePackReader.DEFAULT_MAX_BYTES` names a same-package type the caller does not import.
- **Repro:** `a.Tip` with `new(delay:Float = b.Const.DELAY)` and `app.Main` doing `new a.Tip()` gives
  `Tip.hx:5:36: E1005: Unknown variable "b"` (`U2/repro-default-arg`). A Main that only calls
  `MessagePackFrame.payloadLength(Bytes.alloc(MessagePackFrame.HEADER_BYTES), 100)` (`S1a/wire-repro`).
- **Cause:** the default value expression is typed at the call site, in the caller's import scope.
- **Workaround:** import the type in the declaring module and use its short name (TabTooltip); for MessagePackFrame,
  import `haxeon.wire.MessagePackReader` in the caller as well (NativeRpcTransport, RelayFrameCodec, RelayFrameReader).
- **Status:** the missing-module half is fixed upstream in haxeon `725a77759` ("Load the modules a default argument names, as a
  body's"): the dependency scan reads default values, with a test over `MessagePackFrame`'s case. Checked from the commit
  and its test, not re-probed against Exosuit; the three workaround imports (NativeRpcTransport, RelayFrameCodec,
  RelayFrameReader) stay until it is.

### A type of a parent package, or a generated module of the same package, is found only if something loaded it

- **Symptom:** `package a.b; class Child { var p:Parent; }` with `a.Parent` imported nowhere else gives
  `E1020 Unknown type "Parent"` (stock Haxe resolves parent packages). Hit by `ui.control.EditorControl`
  (`ui.ExosuitApp`) and `exohost.control.ControlRouter`, `ExosuitCtl`, `exohost.remote.MachineRemote`. The same shape:
  `-Entry editor.GutterGeometry` stops in haxeon's generated binding `haxeon/ui/ResolvedLayoutItem.hx:156` with
  `E1005 Unknown variable "NativeKitUIConstants"`; the whole app build loads that module first and is not affected.
- **Repro:** `U8/repro-parentpkg`.
- **Cause:** module lookup does not walk up the package path, and does not load a module of the current package by
  name on demand.
- **Workaround:** explicit imports.
- **Status:** fixed upstream in haxeon `36795075a` ("Resolve type names by Haxe's rule ..."), completed by `f488e9216`:
  a module sees its own package and the packages around it whether or not a build loaded them, so a name no longer
  depends on load order. Checked from the commit messages and tests, not re-probed against Exosuit; the explicit
  imports stay until it is.

### A lambda with an untyped parameter and a declared return type, assigned to `Null<A->B>`: E1020 at an unrelated file

- **Symptom:** `holder.f = function(_):Int return 1;` with `var f:Null<String->Int>` fails with
  `E1020 Unresolved inferred type` reported at `stdlib/EReg.hx:1:1` or `stdlib/StringBuf.hx:76:1`, not at the lambda.
  `function(_) return 1`, or a field type without `Null<>`, compiles.
- **Repro:** `X1/repro-nullfn`.
- **Workaround:** type the parameter (`function(_:String):Int ...`).
- **Status:** open.

### A method of a generic instance passed as a function value: "Conflicting generic method reference"

- **Symptom:** `directories.forAgent(..., ctx.fail)` with `ctx:RpcContext<AgentView>` in one provider and
  `RpcContext<AgentRecord>` in another fails with `Conflicting generic method reference
  "$generic-method-reference:haxeon.rpc.RpcContext:fail..."`.
- **Workaround:** a lambda, `error -> ctx.fail(error)` (ClaudeProvider, CodexProvider, PiProvider).
- **Status:** open, no minimal repro.

### Enum values with class payloads cannot be compared, against what LANGUAGE_SUPPORT.md says

- **Symptom:** `Array<UiEditorTab>.indexOf/remove` and `==` give `E1025 ... does not conform to Equatable`; declaring
  `Equatable` fails too (`E1025 "Settings.settings does not conform"`) because a constructor holds a plain class.
  `docs/reference/LANGUAGE_SUPPORT.md:49-51` says such values compare by identity and that `indexOf`/`remove` use the
  same rule.
- **Repro:** `U8/repro-enum-identity`.
- **Workaround:** compare the held object (`UiWorkbenchHost.tabIndex`, `removeTab`).
- **Current checkout:** the identity comparison of two plain class references does not make the class
  `Equatable`. `ProgramTyper` checks every payload when synthesizing enum equality. Compare the objects after
  matching, or implement `equals` on the enum explicitly (see Haxeon's `tests/programs/enum-custom-equality.hx`).

### Several probe compiles of one package at once: intermittent internal errors in the worker

- **Symptom:** with several `-Entry` probes of one project running at the same time, the worker sometimes fails with
  `Cached function "workspace.client.AgentHistoryWindow.new" has no source owner`, `Missing target for generic method
  reference "$generic-method-reference:haxeon.platform.async.Promise:cancel:..."` or `IR verification failed ...
  Unknown IR closure target "workspace.service.WorkspaceTerminalProtocol.encodeChange"`. Each passes when run again
  alone; the whole-project builds never showed it.
- **Cause:** not known; probably shared cached state between requests of different entries.
- **Status:** open, no repro.

### `Array.remove` and `indexOf` in a generic instance over an array type: "Unknown IR call __array_remove_any"

- **Symptom:** `activeJobs.remove(cast job)` (`activeJobs:Array<ScmJob<Dynamic>>`) in the generic `finish<T>` and
  `newJob<T>` of `src/scm/RpcScmSource.hx` fails only where the instance has `T = Array<ScmBranch>` (tests/workspace-scm):
  `IR verification failed for $generic:scm.RpcScmSource.finish[layout]<Array<class:scm.ScmBranch<>>>: Unknown IR call
  "__array_remove_any"`; `indexOf` gives `__array_index_of_any` the same way. The app's own build does not reach that
  instance.
- **Repro:** put back `activeJobs.remove(cast job)` in RpcScmSource and compile tests/workspace-scm.
- **Cause:** not known; the array-equality helper for an element type that is itself an instance of a generic class
  over an array is not generated.
- **Workaround:** a `forgetJob` loop with `splice` (RpcScmSource).
- **Status:** open, no minimal repro.

### UIKit: a positioned Tooltip inside a TrackedScope that runs alone: "Layout node IDs must be unique"

- **Symptom:** a `TrackedScope` whose body holds a Tooltip with a placement (its tip node is `overlay`, lifted by the
  window's `TooltipOverlayHost`) throws `Layout node IDs must be unique` at the next submit as soon as the scope runs
  alone (no root build): after a signal it read was written between frames, and after a State its body read was
  written in `onResolved`. Seen once as "A render scope body must produce its reserved, unparented root". The same tree
  built at the root runs. Also, `ScopeRootBoundary.transferNodeFields` does not carry a caller-set
  `commandShortcutFilter` to the root a re-run builds, and caller closures that captured the old root read its stale
  geometry.
- **Repro:** `F3/repro` (`main.hl plain|scope|signal`: plain passes, scope and signal throw); in the app,
  tests/terminal-context-menu at 2da8ddb2 (the whole TerminalPane in its scope with the control strip's status
  Tooltip).
- **Workaround:** keep Tooltips and caller-decorated nodes out of a scope that re-runs alone: the terminal's scope
  covers its rows only (b6853624), and the status bar (a TabTooltip on every slot) is not scoped, so caret, selection
  and text changes still rebuild the root.
- **Status:** open.

### An edit to AutomationProbe.hx makes its hlNative extern "not return on every path"

- **Symptom:** seen 2026-11-16 on haxeon fa128931e (exosuit main a457e3dc): adding one line to
  `AutomationProbe.poll()` (`if (sys.FileSystem.exists(directory + "/pause")) return;`) and running
  `scripts/build-windows.ps1 -SkipBootstrap` fails with `devtools/AutomationProbe.hx:21:8: E1006: Function
  devtools.AutomationProbe.preparePrivateDirectory does not return on every path`. Line 21 is an untouched
  `@:hlNative("haxeon_runtime", "__host_prepare_private_directory") extern function ...:Bool;` with no body.
  The unedited file builds.
- **Cause:** not known. The return-path check seems to run on a bodiless native extern once the module is typed again.
- **Workaround:** the same check in the caller (GraphicalMain) instead of the probe. Not tried on a later haxeon.
- **Status:** open, no minimal repro.

### The browser build stops before type checking: noisekit has no wasm32 provider

- **Symptom:** `scripts/haxeon_cli.py build --project web/haxeon.json` (also with `--compiler-only`) ends at once with
  `haxeon: Package noisekit cannot be built for wasm32: noisekit -> native dependency noisekit / no wasm32 provider is
  available`. Nothing in the browser sources is type-checked.
- **Cause:** native-packages/noise declares only native providers. The browser client needs Noise (pairing and every
  machine channel go through `NoiseSession`), so it needs a wasm32 provider of noisekit (an Emscripten build of
  noise-c, like the other kits' wasm32 builds) or a haxeon option to type-check a project without resolving native
  providers.
- **Workaround:** none in exosuit. The browser client (web/src/app: `WebMain`, `BrowserPairedMachines`) is written
  against the shared device client (`DevicePairing`, `RemoteMachines`, `RemoteMachine`, `WorkspaceLink`), which the
  phone build compiles; the browser-only files are checked by reading only.
- **Found:** 2026-11-16, entropy Step 8 (browser rebuilt on exohost). Also needs Emscripten in the worktree to link.

### An empty `package;` declaration is a parse error

- **Symptom:** `PhoneSnapshotFile.hx:1:8: E0002: Expected name, got Semicolon` for a file starting with `package;`.
  Stock Haxe accepts an empty package declaration.
- **Workaround:** leave the line out (the root package is the default).
- **Found:** 2026-11-16, entropy Step 8 (the Android module had stopped compiling).

### A field's type is not inferred from an inline static constant

- **Symptom:** `var ownStatus = NOT_PAIRED;` (with `static inline final NOT_PAIRED = "..."`) gives
  `E1002: Cannot infer type of field "ownStatus" from this initializer`. Stock Haxe infers String.
- **Workaround:** write the type: `var ownStatus:String = NOT_PAIRED;`.
- **Found:** 2026-11-16, entropy Step 8 (`RemoteMachines`).

### NativeKit's local listener stops when a client connects and closes before it accepts (runtime, not the compiler)

- **Symptom:** after `pragtical-ctl list` (whose health check opens a pipe and closes it at once) every later
  connection to that pipe waits forever in `WaitNamedPipe`.
- **Cause:** `ListenerResource::run` (haxeon/vendor/nativekit/src/transport/transport.cpp) treats every
  `ConnectNamedPipe` error other than `ERROR_PIPE_CONNECTED` and `ERROR_PIPE_LISTENING` as fatal. A client that
  connected and closed before the call gives `ERROR_NO_DATA`; the listener emits a failure and its thread returns, so
  no new pipe instance is created. That case should disconnect the instance and listen again.
- **Found:** 2026-11-15, entropy Step 9 (exohost's Pragtical pipes).
- **Why it is hit every time:** the pipe is PIPE_NOWAIT and the listener polls `ConnectNamedPipe` every 5 ms, while
  pragtical-ctl's health check connects and closes in well under a millisecond.
- **Workaround (partial):** exohost starts a stopped listener again (PragticalPipes.listen, ExohostDaemon.listen use the
  `failed` callback of NativeRpcHub.listen/listenBytes), so the pipe does not stay dead. It cannot close the gap: the
  new listener's first instance is made with FILE_FLAG_FIRST_PIPE_INSTANCE, so it can start only after the stopped
  listener's handle is closed, and pragtical-ctl connects again at once, into that gap ("failed to connect to local
  transport named pipe"). Only `pragtical-ctl list` works; every command that connects after its health check fails.
- **Fix (in NativeKit):** on `ERROR_NO_DATA`, `DisconnectNamedPipe(current)` and keep listening on the same instance.
- **Status:** open.

### A small edit "retypes ~15000 functions" (investigated, not an invalidation bug)

- **Symptom:** `build-windows.ps1` (and a cold Android build) report `15087 functions retyped` and a 40 to 70 s compile after a
  one-line edit; the frontend log says `restarted: devtools.InspectionAgent.poll needs haxeon.DynamicOps`.
- **Finding 1, the count is the whole program, so the worker was cold.** On the resident worker the same project retypes 3 to 9
  functions for a one-line edit (Android, 2026-11-04: first compile 56 s / 15064 retyped, then 9, 3, 3). Older build logs show
  warm compiles of other projects at 1.8k to 4.1k and graphical cold ones at 15006 to 15099 (39 to 73 s). The worker exits after
  90 s idle (`HAXEON_COMPILER_IDLE_SECONDS`) and its identity includes `PATH`, and the scripts start minutes apart with
  differing `PATH`, so almost every scripted build starts a cold worker. There is no evidence of an edit invalidating the whole
  program.
- **Finding 2, a cold compile types the frontend twice.** `FrontendCompilation.includeTypedRuntimeDependencies` learns about the
  implicit dependency on `haxeon.DynamicOps` only while typing `devtools.InspectionAgent.poll`, adds it to the owning module's
  dependencies and restarts the whole frontend (`frontendRestarts`). Seeding that dependency before the first pass would remove
  the second pass (not done; untested estimate: a third to half of the cold compile).
- **Finding 3, a warm tiny edit still spends ~10 s in IR assembly.** Android, 3 functions retyped: prepare 3.8 s, compile 13.8 s
  of which ir-assembly 10.2 s. The desktop editor in `--live` of this checkout (2026-11-04, one label in `ExosuitApp.hx`, 102
  functions retyped) spent 23 s to the published patch: prepare 4.5 s, compile 18.5 s with ir-assembly 11.4 s, patch applied in
  42 ms. The 3.4 s a developer's editor shows was not reproduced. IR assembly looks proportional to the program, not to the
  edit: the same 10 to 11 s on both projects.
- **Remedies in place:** `build.ps1` no longer deletes `build/haxe`; `dev.ps1 -Live` keeps the worker resident
  (`docs/mobile/android.md`); the desktop loop is the editor in `--live` (`docs/mobile/e2e-local.md`).
- **Status:** findings only. Open items: seed the DynamicOps dependency; make IR assembly incremental.

### A closure in a switch case cannot capture a local declared in that case

- **Symptom:** `CFG generation failed for app.AgentManager.parse: Local "$l11:folder" used before definition`.
- **Shape:** in a `while` loop, `switch value { case "--folder" | "--scratch": var folder = f(); ...
  Lambda.exists(folders, function(existing) return existing == folder) ... }`. Stock Haxe accepts it.
- **Found:** 2026-10-31, M19 Phase 4 (`AgentManager.parse`).
- **Workaround:** no closure: `folders.indexOf(folder) < 0`.
- **Cause:** an or-pattern arm (`case "a" | "b":`, `case 1, 2:`) is typed once per pattern, and each copy
  declares its own locals. Lambdas were cached by position alone, so the second copy's closure reused the first
  copy's, which captures the first copy's locals.
- **Status:** fixed in haxeon `76b31d20` ("Typer: type a lambda once per set of captured bindings"), which keys
  the cache by the captured bindings too.

### "Unreachable statement" after an exhaustive or-pattern switch

- **Symptom:** `E1012: Unreachable statement` on the `return 0`. Stock Haxe accepts it.
- **Repro:**
  ```haxe
  enum E { A(x:Int); B(x:Int); }
  function f(e:E):Int { switch e { case A(n) | B(n): return n; } return 0; }
  ```
- **Suspected cause:** the reachability analysis treats an enum switch that covers every constructor as always
  returning. It is unchecked whether a switch without an or-pattern does the same.
- **Workaround:** drop the trailing statement.
- **Status:** open.

### Two `@:wire` typedefs of the same shape fail with "Body typing contexts must be left in stack order"

- **Symptom:** `Body typing contexts must be left in stack order`, no file or line, while compiling any project that
  loads the protocol file.
- **Repro:** `@:wire typedef A = {@:id(1) var folders:Array<String>;}` and `@:wire typedef B = {@:id(1) var folders:Array<String>;}`
  as the request and reply of one `RpcMethod<A, B>`. Giving B a second field avoids it.
- **Found:** 2026-10-31, M19 Phase 5 (`WorkspaceFoldersProtocol`). Took ten builds to find, since the message names nothing.
- **Workaround:** make the two shapes differ.
- **Status:** open. The message should name the declaration being typed.

### Declaring a local function ends null narrowing for earlier locals

- **Symptom:** a local that was null-checked before a `function` declaration later in the same function loses its
  narrowing after it.
- **Found:** `mutationDiscovery` in `ScmGitTestMain`. There is no minimal repro yet.
- **Workaround:** copy the local into a new one after the declaration, or declare the function first.
- **Status:** open.

### A function type ending in a parenthesised function type does not parse

- **Symptom:** `E0002: Expected Arrow, got Greater` at the closing `>`.
- **Repro:** `var binding:Null<A->B->(Void->Void)>;` fails with `Expected Arrow, got Greater`, and
  `typedef T = A->B->(Void->Void);` with `Expected Arrow, got Semicolon`. Stock Haxe accepts both. The parser seems to
  read `(Void->Void)` as the argument list of a new-style `(args)->Ret` type.
- **Found:** 2026-10-31, M19 Phase 6 (`WorkspaceRpcServer`).
- **Workaround:** name the inner function type: `typedef CatalogCleanup = Void->Void;` and then
  `A->B->CatalogCleanup`.
- **Current checkout:** `Parser.parseTypeUnit` accepts a single parenthesized type without a following arrow.
  `A->B->(Void->Void)` preserves the callback result; the typedef is no longer required for parsing.

### MessagePack cannot encode an anonymous structure type

- **Symptom:** `E1024: MessagePack does not support type TAnonymous {folders,name,scratch}`.
- **Shape:** `MessagePack.encode(value)` where `value` is a plain `typedef` of fields without `@:wire` and `@:id`.
  Stock Haxe has no MessagePack, so this is a limit of haxeon's, not a divergence; the message could say to add
  `@:wire`.
- **Found:** 2026-10-31, M19 Phase 6 (`WorkspaceCatalogService`).
- **Workaround:** fingerprint the fields as joined strings, or mark the typedef `@:wire` with `@:id`s.
- **Status:** open (message only).

### A String made from MessagePack bytes fails at run time

- **Symptom:** `HashLink String cannot contain NUL; use Bytes for binary data`, thrown by `Bytes.toString()` on encoded
  MessagePack. It is deliberate, but nothing at compile time says that `toString()` is unsafe for binary data.
- **Found:** 2026-10-31, M19 Phase 6 (`WorkspaceCatalogService` compared encoded items as strings).
- **Workaround:** `WorkspaceCatalogService.hex` turns the bytes into hex digits.
- **Current checkout:** this is deliberate (`native/runtime/strings.c`). Keep binary data as bytes; use
  `bytes.toHex()` for lowercase hex text.

### A default parameter value from an `inline final` without a type is unresolved

- **Symptom:** `E1020: Unresolved inferred type` at `function refresh(minAge = REFRESH_SECONDS)` where
  `static inline final REFRESH_SECONDS = 0.1;`. Stock Haxe infers `Float`.
- **Found:** 2026-10-31, M19 Phase 6 review fixes (`WorkspaceCatalogService`).
- **Workaround:** type the parameter (`minAge:Float = 0.1`).
- **Status:** open.

### A cast null in an anonymous structure literal fails CFG generation

- **Symptom:** `CFG generation failed for ...resumeFrom: Uncoerced null literal typed as TNull`.
- **Shape:** `var start = {since: -1, plan: (null : Null<CatalogPlan>)};` (an inferred anonymous structure).
- **Found:** 2026-10-31, M19 Phase 6 review fixes.
- **Workaround:** declare a typedef and type the variable (`var start:CatalogResume = {..., plan: null}`).
- **Status:** open.

### Stack trace names the last line of the function, not the failing statement

- **Symptom:** an uncaught `Array index out of bounds` in `AgentContentStorageTest.run` is reported at
  `AgentContentStorageTest.hx:61`, the closing brace area of the function. The failing statement is
  `Sys.args()[0]` on line 12 (the test was started without its directory argument).
- **Same in:** `PersistenceTestMain.main` (reported at 347, failing line 188) and `ActiveContextTestMain`.
- **Effect:** three suites looked broken for a day; it was only a missing argument.
- **Status:** open. A stack trace should name the line of the faulting access.

### E1005 blames a closure for a local that no closure assigns

- **Symptom:** `E1005: Field "detectGeneration" requires an object: "state" is assigned by a closure, so a call that may run an escaped closure clears its null check.` at `ScmService.discover`, after haxeon `a6ac2ba9` ("Track the effects of fresh object construction"). Stock Haxe accepts the code, and haxeon before `a6ac2ba9` did too.
- **Shape:** `var state = roots.get(key); if (state == null) { state = new ScmRootState(key); roots.set(key, state); }
  if (state.detectJob != null) state.detectJob.cancel(); state.detectGeneration = nextGeneration++;`, and a closure
  declared later that reads `state` and assigns its fields (`state.detectJob = null`). `state` is only assigned outside
  the closure, so "assigned by a closure" is wrong; the closure assigns fields of the object, not the local. The
  constructor of `ScmRootState` is impure (field initializers), which `a6ac2ba9` now treats as an unknown call.
- **Repro:** none yet. A reduced version (a `State` class with a `Null<Job>` field, an impure constructor, a closure
  that reads `state` and assigns `state.job`) compiles without error, so the trigger is something else in
  `ScmRootState` (many initialized fields) or in the surrounding method.
- **Found:** 2026-10-31, building the M19 stack against haxeon `1fd91b54`.
- **Workaround:** build the local without reassigning it (`var known = roots.get(key); var state = known != null ? known : new ScmRootState(key);`).
- **Update 2026-11-11:** the same error fires for any closure-assigned local (`value -> x = value`) whose field is read after a call; tests/scm-git needed `var copy = x.value;` at every such site. Reading a field in the same expression as the null check does not trip it.
- **Status:** open. The message should say which call cleared the check, and not claim that a closure assigns a local
  it only reads. Related to the "Unclear" entry on closure-assigned locals below.

### `Reflect.setField` on a struct-valued field crashes with an access violation

- **Symptom:** `Uncaught exception: Access violation` at `Reflect.reflectSetField`, on the first `Color` field.
- **Shape:** `for (field in Reflect.fields(from)) Reflect.setField(to, field, Reflect.field(from, field));` where the
  class has `haxeon.ui.Color` fields (`ThemeTokens`; `Color` is a `struct` since haxeon `30f034c5`). Valid in stock Haxe.
- **Found:** 2026-10-31, moving exosuit to haxeon `8b953dd0` (`ExosuitPalette.theme(dark, target)`).
- **Workaround:** copy the fields by name (`ExosuitPalette.copyTokens`).
- **Cause:** not investigated; presumably the boxed struct from `Reflect.field` is stored into the inline field
  without unboxing.
- **Current checkout:** `tests/programs/struct-reflection.hx` and `generic-struct-reflection.hx` now cover
  writing struct fields by reflection. The original `ThemeTokens` copy still needs a separate retest.

### Nested `Map<String, Map<String, Array<String>>>` misbehaved in a store: lookups failed, once an access violation

- **Symptom:** in `MachineDeviceStore` (exohost), a `Map<String, Map<String, Array<String>>>` filled and read back
  inside one process gave wrong answers (a grant set just stored was not found) and, intermittently, `Access violation`
  in the unit test run. Not isolated to a small reproduction; the same logic over an `Array<{device, workspace, grants}>`
  passed every run.
- **Found:** 2026-11-03, M19 Phase 9.
- **Workaround:** a flat array of records (`DeviceWorkspaceGrant`).
- **Status:** open, **unconfirmed**: no minimal reproduction yet, so it may have been a mistake in the store that the
  rewrite happened to remove. Worth a small test of nested map values (`map.get(a).set(b, array)`) before relying on it.

### `Map<String, T>.get(null)` is an access violation, not a null-access error

- **Symptom:** `exosuit: frame: Access violation`, with the stack only at the outermost `BuildContext.withScopeUnder`
  rethrow; the real site was `sources.get(view.openWorkspace)` in `WorkbenchPanel.syncState` with `openWorkspace`
  null (a window on no workspace yet, with other workspaces' rows in the map). The `Null<String>` key type-checks.
- **Found:** 2026-11-16, ws_open GUI scenario on entropy-1115.
- **Workaround:** check the key for null before `get`/`exists`.
- **Status:** open. The typer could reject a `Null<String>` key, or the map raise a catchable null error. The
  rethrow in `withScopeUnder` (`throw error`) also drops the original stack, which made this hard to find.

### A conditional over two `Null<Color>` values reports "Type mismatch for conditional branch"

- **Symptom:** `E1003: Type mismatch for conditional branch` at `label.layout.setColor(highlighted ? activeColor : color)`
  with both locals `Null<Color>`.
- **Found:** 2026-10-31, `EditorGutter`, after `30f034c5` (`setColor` takes a non-null `Color`).
- **Workaround:** `var target = highlighted ? activeColor : color; if (target != null) label.layout.setColor(target);`
- **Status:** open. The rejection is right (`Null<Color>` is not a `Color`), but the message blames the branches. It
  should name the argument mismatch.

### Every live patch was rejected: a packed type hashed differently from HashLink

- **Symptom:** every live edit fell back to a full module reload, also the first one after a fresh start:
  `HashLink rejected the patch transaction (status 4): Patch symbol prefix hash does not match module`. The reload
  recreates the app's window, which then moved, lost its size and opened behind other windows.
- **Found:** 2026-11-01, daily use of the editor in live mode.
- **Cause:** `HlPatchWriter.hashTypes` hashed a `Parameterized(Packed, p)` type's kind and parameter, while
  `hash_type_prefix` in `vendor/hashlink/src/hlpatch.c` hashes only the kind of an `HPACKED` type (parameters only for
  `HREF`/`HNULL`). It began once the editor's module had packed field types (value-struct fields; the live module had
  12), probably with upstream `86f7d0b1` "Convert UI data records to value structs" (not bisected).
- **Status:** fixed in haxeon `59b9c786` (cherry-picked from `bb576ede`): a packed type's kind only. Regression test
  `HotReloadMain.testPackedTypeInPrefix`. The runtime is unchanged.

### A resumed live build fails on a lambda whose captures changed: "Unknown IR object $lambda-env"

- **Symptom:** after the minimap fix (`bb6d77ed`, which changes what `EditorPane.build`'s `container.onResolved` closure
  captures), every live rebuild (`scripts/run.py --live`) failed:
  `resuming the published live module ...` then
  `HashLink lowering failed for $lambda:ui.EditorPane.build:build#onResolved(0)@2CCE83B3#1: Unknown IR object "$lambda-env:ui.EditorPane.build:build#onResolved(0)@2CCE83B3#1"`,
  and haxeon kept the old app open. A full build of the same tree passes.
- **Found:** 2026-11-11, the user's live session.
- **Repro:** publish a live module where a closure captures `x`, edit it to capture `y`, then compile in a compiler resumed
  from the published history (`new Compiler(exportIdentityState())`, what `CompilerSession.resumeLiveModule` does).
  Haxeon test `resumed-capture-change-patch` (`tests/runtime/ResumedCaptureChangePatchMain.hx`).
- **Cause:** a lambda whose captures change is a new function with a new environment. The module keeps the old lambda for
  closures the running app may hold, but its environment object is gone from the program. A resident compiler reuses the old
  lambda's lowered code; a resumed one has only its IR, lowers it again, and lowering knew only the program's objects. A
  deleted capturing lambda failed the same way.
- **Workaround (before the fix):** move `graphical/build/host/live.hl.live.state` aside, so the next live run starts a new
  module instead of resuming.
- **Status:** fixed in haxeon `9cd306a7`: lowering resolves an object the program no longer has to the type the running
  module published, and its fields to their published slots. The resumed build patches; no reload needed. Checked on the
  real case: graphical published before `bb6d77ed`, compiler stopped, then built with it: `resuming the published live
  module`, patch revision 2, 46 functions changed, no reload reasons.
- **Seen again on upstream main** (`ff7e29aac`, 2026-11-17, haxeon port): upstream does not have the fix, and since it
  verifies the whole program before a resumed build lowers it, the same test fails one step earlier:
  `IR verification failed for $lambda:Pane.build:build#onResolved(0)@279E7C81#0: Unknown IR object
  "$lambda-env:Pane.build:build#onResolved(0)@279E7C81#0"`. Fixed again on haxeon `exosuit-upstream` ("Live: a resumed
  session patches an edit that changes what a lambda captures, or deletes it"): lowering verifies only the program's own
  functions, not the frozen ones (retired signatures, dropped lambdas), and resolves their objects to the published types
  as before. `resumed-capture-change-patch` passes, with `added-class-patch`, `lambda-renumber-patch` and
  `LiveKeptCheckMain`.

### The compiler worker reports negative allocation bytes for a large compile

- **Symptom:** `worker allocations: bytes=-2147483648 count=459867574 heap=-2147483648` after the graphical app's
  compile. The driver's own report for the same compile says `compile-bytes=17795267928`.
- **Found:** 2026-11-01, clean Windows build on `daily`.
- **Cause:** `CompilerServer` formats the values with `Math.round`, which returns a 32-bit `Int`, so anything past
  2 GiB clamps to `-2147483648` (`src/compiler/tools/CompilerServer.hx`, the `worker allocations` message).
- **Workaround:** none needed; only the report is wrong.
- **Status:** open. Format with `Math.fround` or as a `Float` instead.

### `if (c) {} else f()` at the end of a switch branch or block parsed as a conditional over an empty object

- **Symptom:** none a program can see. Since haxeon `a631f5b40` (`{}` as a value branch), a statement such as
  `if (skip) {} else count(hits);` that is the last thing in a switch branch or in a block is parsed as the expression
  `Conditional(skip, {}, count(hits))`. A Void is expected there, so it types as Void and runs the same branches, but
  the then-branch builds an empty object and drops it. Where nothing is expected the same text does not type:
  `var run = () -> if (skip) {} else count(hits);` gives `E1003: Conditional branches must have matching types`.
- **Found:** 2026-11-12, review of the pushed stack (`Parser.parseExpressionBranch`).
- **Cause:** those places try an expression first (`tryParseExpression`) and fall back to a statement when it fails.
  Before `a631f5b40` the empty block failed as a value ("Expression block requires a result expression"), which is what
  made the fallback happen.
- **Workaround:** none needed.
- **Status:** fixed in haxeon `04f9823e4` (branch `small-fixes`): the `if` that opens a tried expression refuses `{}`
  as a branch, so the statement form is parsed again. `{}` is still an empty object in `c ? {} : value`, in
  `var o:Dynamic = if (c) {} else {a: 1}` and in an arrow body. Test: `tests/programs/if-empty-block-branch.hx` (it
  guards the shapes; it cannot tell the two parses apart).

### `Std.parseInt("09")` is 0: a leading zero reads as octal

- **Symptom:** a Codex or Pi terminal did not record its conversation whenever the record's time had 08 or 09 in a
  field; `workspace-terminals` failed with "A running codex terminal did not keep its conversation" about one run in
  three. `Std.parseInt("09")` returns 0 and `Std.parseInt("010")` returns 8; stock Haxe on HashLink returns 9 and 10.
- **Found:** 2026-11-14 (`AgentTerminalResume.utc` read `03:09:23` as `03:00:23`).
- **Cause:** the runtime's `__std_parse_int` (`native/runtime/strings.c`) is `strtol(text, NULL, 0)`, base 0, which
  takes a leading `0` as octal; the wasm `stdParseInt` in `stdlib/Std.hx` copies that on purpose. HashLink's own
  `hl_parse_int` reads decimal unless the text starts with `0x`.
- **Workaround:** strip leading zeros before `Std.parseInt` (was `AgentTerminalResume.matchedTime`; that code went on
  2026-11-15, when provider terminals began to report their conversation instead of being matched by time). Other
  exosuit callers that parse zero-padded fields are still exposed.
- **Status:** fixed upstream in haxeon `6320ca672` ("Parse integers as Haxe does: Null<Int>, decimal unless 0x"),
  which the port pin includes; `graphical/src/app/LaunchForwarding.hx` no longer works around it.

### `haxeon lint --only integer-text` overflows the stack on WorkspaceSearchPanel.hx (found 2026-12-06, goal-1206b H)

- **Symptom:** `haxeon lint --only integer-text --manifest graphical/haxeon.json graphical/src/ui/WorkspaceSearchPanel.hx`
  ends in `Uncaught exception: Stack overflow` after ~10 s, at `AnalysisTransaction.run` (AnalysisTransaction.hx:131)
  from `LanguageService.analyze` / `TypedLint.analyzeTogether`. The same with no manifest. The untyped rules
  (`--only unused-imports`) pass on the file, and the app builds it, so only the typed analysis that lint runs fails.
- **Repro:** in an Exosuit checkout built on haxeon c2b9d067f (also on ca0b0bd80), run the command above through
  `scripts/haxeon_cli.py`. Bisected from the 604 files of graphical/src and src
  (goal-1206b/evidence/h-haxeon/lint-*.log). It is not the only one: a 200-file set of graphical/src without it overflows
  too.
- **Cause:** unknown; the overflow's own stack is lost because the transaction rethrows it.
- **Workaround:** none needed for builds. It blocks running haxeon's integer-text rule over Exosuit's sources (the rule
  upstream cd4a0cae2 now runs before a push for haxeon's std, ui and editor packages). Linting graphical/src with
  `--manifest graphical/haxeon.json` also stops at `Missing module "noisekit.NoiseSession"` (DevicePairing.hx): the
  manifest's native package bindings do not reach lint.
- **Status:** open.

## Found during the port to haxeon main (2026-12-05)

The mainline port (Exosuit branch `ml-1205-*`, haxeon main `9181559ea`) hit the following. The first group are changes
we made on our haxeon branch (`ml-1205-haxeon-batch2`, on top of main), approved one by one; each is a small patch for
something Exosuit cannot do from outside. The second group are open bugs Exosuit works around. The third are requests
we did not take. Nothing here is pushed.

**Current checkout:** `stdlib/haxeon/rpc` now has the escaping completion on `RpcConnector.connect` (D1) and
public `RpcHandshake.client` and `server` (D2). The UI package has `EmbeddedUiHost` (D3) and the escaping chooser
handler (H-CHOOSE). The T1 caveat still applies: `RpcProtocol.errorFromWire` maps `"busy"` to `Busy`, not a
`Remote` carrying the original text.

### Changes made on our haxeon branch

#### D1: `RpcConnector.connect`'s completion callback must be `@:escaping`

- **Symptom:** `E1034` in every `RpcConnector` implementation that keeps `complete` to call it later
  (`src/workspace/transport/DeviceRpcConnector.hx`, `NativeRpcConnector.hx`, `client/DeviceMachine.hx`).
- **Cause:** the stdlib interface declares `connect(complete:...)` without `@:escaping`, and since `7e2e6307f` and
  `a04378dce` an implementation in an escaping-by-default package is checked against it. The interface's own doc says
  completion may be asynchronous; upstream's only implementation (`tests/programs/rpc-lifecycle.hx`) completes
  synchronously, so nothing there exercised it. E1034 has no level and no `@:noWarning`.
- **Workaround:** none possible in Exosuit.
- **Status:** fixed on our branch in `73197a9fa` ("RpcConnector.connect's completion may escape"): one line,
  `@:escaping` on the parameter. Implementations may still drop the mark. Not on upstream main.

#### D2: `RpcHandshake` public, so a server can handshake on its own transports

- **Symptom:** Exosuit's `WorkspaceRpcServer`, `exohost/.../MachineDeviceSession` and 8 test mains cannot call
  `RpcHandshake.server`; `RpcConnection` alone does no capability negotiation.
- **Cause:** `RpcHandshake` and `RpcProtocol` became `internal` in `4e0358845`. Upstream's own fixture calls them as a
  friend.
- **Workaround:** vendoring both into Exosuit would duplicate the wire protocol and its version constants; not done.
- **Status:** fixed on our branch in `5b9bbd921` ("RpcHandshake is public, so a server can handshake on its own
  transports"), in the approved minimal form: the `client` and `server` entry points are public, no protocol change.
  Not on upstream main.

#### W1: generated wire decoders throw a String instead of failing with `Malformed`

- **Symptom:** `MessagePack.decode` and RPC method decoders, which promise `Result<T, WireError>`, throw for a missing
  required field, an unknown enum constructor or a bad enum shape or payload. On a live connection a request missing a
  field fails as `handler_failed` instead of `invalid_request`, and a response or notification missing one throws out of
  `RpcConnection.poll`.
- **Repro:** `WorkspaceCatalogProtocol.CATALOG.decodeRequest(bytes("8202c003c3"))` throws `Missing required MessagePack
  field "$anon:....ref"` from `WireFailure.settle` (Exosuit `tests/haxeon-rpc`).
- **Cause:** `src/compiler/types/typing/WireCodecGenerator.hx` emits `TThrow(stringLiteral(...))` at those places;
  `WireFailure.settle` catches only `WireFailure`.
- **Workaround:** none sensible: wrapping ~120 generated decoders in a catch-all would hide real bugs. Exosuit's
  `RpcCompatibilityTests.rejects` accepts either an `Err` or a throw.
- **Status:** fixed on our branch in `af50a667f` ("Generated wire decoders fail with Malformed, so decode returns its
  Err"). Not on upstream main.

#### U1: `TextInputBridge.publishCaret`, so a control that is not a `TextField` can place the input method

- **Symptom:** Exosuit's terminal (`graphical/src/ui/TerminalPane.hx`, `syncTextInput`) can no longer tell the platform
  where its caret is or what text the IME sees; the IME candidate window lands in the wrong place and Android's
  keyboard state is wrong.
- **Cause:** `1ffd471a9` made `TextInputBridge.update` and `TextInputWindow` internal. Only `TextField` can publish a
  caret now. Driving NativeKit's `TextInput` directly would desync the bridge's publish cache.
- **Workaround:** the port branch publishes nothing from the terminal until the patch is in.
- **Status:** fixed on our branch in `58c2b85af`: public `TextInputBridge.publishCaret(owner, cursor, inputType)`, which
  publishes an empty window with that caret and keeps `TextInputWindow` internal. Exosuit's
  `TerminalPane.syncTextInput` calls it. Not on upstream main.

#### H-UTF8: naming a stack frame whose function name fills the buffer writes past it (0xC0000409)

- **Symptom:** any exception stack, `haxe.CallStack`, or GC census dump that meets a frame name of the buffer's size or
  more (512 characters on the stack in most callers, 256 in `profile.c`) ends the process with
  `STATUS_STACK_BUFFER_OVERRUN`. A generic function instantiated over 40 structures has such a name (584 characters).
  The census dump of Exosuit's window hit it.
- **Repro:** `tests/programs/long-frame-names.hx`: exits 0xC0000409 on unpatched main, 42 patched.
- **Cause:** `hl_from_utf8(out, outLen, str)` writes up to `outLen` characters and then a terminator at `out[outLen]`;
  every other caller allocates `len + 1` and passes `len`. HashLink's `src/module.c` (`module_resolve_symbol_snapshot`)
  and haxeon's `native/aot/hlc_stack.c` (`hlc_frame_name`) pass the whole room left, so a long name puts the
  terminator, and then the rest of the frame, past the buffer.
- **Workaround:** none; Exosuit could only shorten its names. (Stopping `hl_from_utf8` at `outLen - 1` would be wrong:
  it would cut the last character of every other caller's string.)
- **Status:** fixed on our branches: hashlink `ml-1205-hashlink-utf8` `8c7bd1c6` (`module.c` passes `size - pos - 1`);
  haxeon `0274bb93f` (`hlc_stack.c`), `9b60248d9` (the test), `440f1fa6b` (pin to `8c7bd1c6`). Real crash on upstream
  main too (identical code at tritao hashlink `8c5936b6`). Minor, not fixed: `hl_from_utf8` returns one more than it
  wrote when it stops before a surrogate pair at the end of the room.

#### FrameworkSmoke: the test names an internal type

- **Symptom:** main's `FrameworkSmoke` (UI test) no longer builds; it names the internal `PaintedRect` directly.
- **Cause:** the name rule of `36795075a` and the type becoming internal.
- **Status:** fixed on our branch in `6b2969188` ("Name PaintedRect through its module in the framework smoke test, as
  the name rule requires"), test only. Not on upstream main.

#### D3: `EmbeddedUiHost`, an embedder API for hosts outside the UI package (Android)

- **Symptom:** the Android activity owns the surface and the frame loop, but `UiHost.run` owns its own window and loop,
  and `UiHostRuntime`, `UiHostSession` and `UiHostLifecycle` are internal (`f7577d520`, `5588bd995`).
- **Workaround:** none inside Exosuit (friends are listed in `packages/ui/haxeon.json`). Main has no public embed path.
- **Status:** prepared, not merged: haxeon branch `ml-1205-haxeon-embed` `cfdc57a16` on `f99b23d85` adds a small public
  `EmbeddedUiHost` (`attach`, `resize`, `frame`, `setSafeArea`, `back`, `dispose`); its `EmbeddedUiHostTests` pass
  (drawing is not verifiable with a hidden window). It merges after the desktop build is green; the Android build
  depends on it.

#### H-CHOOSE: `StructuredPropertyEditor.chooseItems`' handler must be `@:escaping`

- **Symptom:** `E1034 Closure parameter handler is captured by a closure that may outlive the call` in Exosuit's
  fallback-font list (`graphical/src/ui/ExosuitSettingsPanel.hx`, `fonts.list.chooseItems`), which opens
  `HostFileDialogs.openFile` and calls the handler from the dialog's answer.
- **Cause:** `packages/ui/src/haxeon/ui/properties/StructuredPropertyEditor.hx` declares
  `chooseItems:Null<(Array<String> -> Void) -> Void>`, so the handler is borrowed (`7e2e6307f` made keeping it E1034).
  Its own doc calls it an "optional host chooser", and a host chooser such as a native file dialog answers after the
  call returns. Upstream sets `chooseItems` nowhere, so nothing exercised it.
- **Workaround:** until the patch, Exosuit assigned `cast function(@:escaping handler) ...` (`TODO(H-CHOOSE)`), safe
  only because borrowed closures are still heap closures (ADR 0015: frame allocation not pursued).
- **Status:** fixed on our branch in `f99b23d85` ("StructuredPropertyEditor.chooseItems may keep its handler"): one
  line, `(@:escaping Array<String> -> Void) -> Void`. The cast is gone from Exosuit. Not on upstream main.

#### M-TD: the runtime type descriptors' one boot function took 1.4 GB to JIT

- **Symptom:** the window's private bytes peaked at 1,663 MB at every start, against 577 MB before upstream
  `25a493102` ("Make a class named as a value its runtime type descriptor"); after the JIT the C heap was 146 MB.
  `HL_JIT_REGSTATS=2` against private bytes sampled every 4 ms put 1,457 MB on one function,
  `__init$type-descriptors` (2,203 descriptors, 140 k JIT instructions); the next largest is 103 MB.
- **Repro:** `hl.exe graphical/build/host/main.hl` with the native package folders off PATH runs the JIT and stops at
  the first native call; the peak is the same 1.66 GB (`W/mtd-run/startup-peak.py`, a copy of
  `W/w5-mem-run/startup-peak.py`).
- **Cause:** `IrTypeDescriptors.initializer` made every descriptor in one function and kept each for a second loop that
  sets `base`. HashLink's register allocation grows faster than linearly in such a function (thousands of allocation
  calls and write-barrier block splits). Its size follows the declarations named as values in the whole program,
  including the compiler Exosuit embeds, so Exosuit cannot shrink it.
- **Workaround:** none possible in Exosuit.
- **Status:** fixed on our branch (H2, `ml-1205-haxeon-embed`) in `e535db7d7` ("Type descriptors are made by boot
  functions of at most 128 each"). Reading the bases from the globals alone (the first half of the approved patch)
  only took the peak to 1,491 MB, so the descriptors are now made in boot functions of at most 128 each, and the bases
  set afterwards, read from the globals, in functions of at most 128; `__init` calls them first. Measured on Exosuit
  `fb547158` (3 runs each): peak private 1,659 -> 285 MB, the descriptor functions' JIT cost 1,457 MB -> 0.3 MB at
  most, and the run to the first native call 2.5 -> 1.6 s. `TypeDescriptorInitializerMain` covers it. Not on upstream
  main.

### Open on main, worked around in Exosuit

#### M1: a bare `case Ctor:` resolves to a same-named module of an enclosing package

- **Symptom:** `E2001 Missing module "haxeon.ui.settings.SettingsRegistry"` when type-checking projects that do not
  depend on the UI (`tests/path-key`, `exohost`, `exohost/tests`, `tests/machine-remote`).
- **Repro:** `case Workspace:` in `workspace.sessions.SessionIndex` (its own `SessionSectioning.Workspace`) adds module
  `workspace.Workspace` as a dependency, and `ModuleReachability.finish` then needs everything it imports.
  `case SessionSectioning.Workspace:` makes it pass.
- **Cause:** `src/compiler/semantic/ModuleAnalyzer.hx` resolves `scanned.optional` names through
  `enclosingPackageModule` before `removeLocal` drops the module's own enum constructors.
- **Workaround:** the pattern is qualified in `SessionIndex.hx` (`TODO(M1)`). Any bare constructor whose name matches a
  module of an enclosing package does it.
- **Status:** open, to be reported. Minimal patch: apply the `removeLocal` names to `scanned.optional` first.

#### T1: `errorFromWire` drops a peer's text when its code is one of haxeon's named codes

- **Symptom:** `ctx.fail(Remote("busy", "Wait for this Codex turn to finish ...", false))` arrives at the client as
  `Busy`; the message is on the wire but lost. About 40 server sites send a named code with their own text
  (`invalid_request` about 33, `busy` 5, `disconnected` 2), and the client showed the bare code where it showed the
  server's message.
- **Cause:** `RpcProtocol.errorFromWire` maps "busy", "timeout", "disconnected", "handler_failed", "cancelled", ... to
  cases that carry no text.
- **Workaround:** Exosuit uses codes of its own, in `src/workspace/service/WorkspaceErrorCodes.hx` (for example
  `agent_busy`), so the error stays `Remote` and the text survives. This changes Exosuit's wire codes.
- **Status:** open on main; Exosuit side done. Suggestion for upstream: keep the text, as `Remote(code, message,
  ambiguous)` when the message differs from the code.

#### A1: 62 of 854 program cases fail on Windows on pure main

- **Symptom:** `haxeon scripts/check-self-hosting.hx` passes the fixed point and the 12 entries; the programs step
  (`dev test-driver N --suite programs --check-reuse`, compile server = the stage-1 build) reports 792 passed, 62
  failed, the same set on pure main and on our branch. Most are "Malformed section `<case>`: invalid type kind" for the
  sized-scalar and narrow-struct cases (`sized-scalar-*`, `struct-nested-narrow-*`, `struct-native-*`,
  `native-type-info-*`, `declared-equality`, ...) in the default and live-warm-edit builds, while their plain builds
  pass. Also `std-input-files` returns 3, and `std-test`'s expected-failure cases print FAIL lines.
- **Cause:** not known and not ours. A loader on the compile-server / live path seems not to know ADR 0024's new type
  kinds.
- **Workaround:** none; these are compiler paths Exosuit's live mode uses, so watch for it there.
- **Status:** open; goes into the report to tritao. Logs: `exosuit-wt/ml-1205/A/haxeon-main/out/self-hosting/programs.log`
  (Windows 11, MSVC 14.51, HashLink pin `8c5936b6`).

#### R1: the regex engine rejects lookaround

- **Symptom:** `EReg` with `(?=a)` gives `RegexError.Unsupported(lookahead)` (`stdlib/std/regex/PatternParser.hx`). The
  engine's doc says backreferences, lookahead and lookbehind need backtracking and are refused. Deliberate, but a
  difference from the engine Exosuit used before.
- **Workaround:** `SearchPattern` reports a pattern the engine refuses as invalid, with a message the user sees, and
  `document-test` expects that.
- **Status:** open (a limit, not a bug).

#### C8-W: no wasm32 `nativekit` provider, so the web project cannot be type-checked

- **Symptom:** `haxeon check --project web/haxeon.json` stops at "Package haxeon-nativekit cannot be built for wasm32: no
  wasm32 provider" before typing anything.
- **Cause:** `src/tools/HaxeonCli.hx` calls `NativeTargetSupport.validate(project, target, webHost != null)`, and
  `webHost` exists only for an `[app]` using the SDK web host. Exosuit's web build (`web/build.sh`) links its own
  Emscripten host with noisekit, terminalkit and textmate_regex and runs the compiler directly, so the web project is a
  program.
- **Workaround:** none; Exosuit has no type check of the web graph. The web build itself does not use the CLI, and is
  outside the gate.
- **Status:** open. Ask: a manifest or CLI switch saying the host provides the natives (`nativesFromHost`, which
  `haxeon test` already sets for Wasm).

#### H-CTOR: a subclass constructor is checked as an override of its parent's `new`

- **Symptom:** `class ExosuitSettingsPanel extends SettingsPanel` with `new(store, models:Void->Array<AgentModel>,
  onChanged:Void->Void, ...)` that keeps `models` and passes `onChanged` to `super`: `E1034 Closure parameter "models"
  is stored, but "haxeon.ui.settings.SettingsPanel.new", which this method stands for, does not let it keep it`
  (position 1 of `SettingsPanel.new` is `store:SettingsStore`, not a function), and the same for `onChanged`.
- **Cause:** `src/compiler/types/typing/BodyTyper.hx` (about line 351) asks `DeclarationIndex.contractBorrowed(owner,
  fn.name, index)` for every escaping-by-default closure parameter, constructors included, and `contractBorrowed`
  matches the parent's method of the same name by argument position without checking that the parent's argument is a
  function. A constructor is not an override; its arguments need not line up with the parent's.
- **Workaround:** the constructor's kept closure parameters are marked `@:escaping` explicitly, which skips the
  default-escaping path (`TODO(H-CTOR)` in `ExosuitSettingsPanel.hx`). Clean enough to keep.
- **Status:** open, not patched; to be reported. Minimal patch: skip the contract lookup for `new` in BodyTyper (as for
  statics); optionally have `contractBorrowed` ignore a parent argument that is not function-typed.

### Requests we did not take

#### P1: a write to a child's input that answers early when the pipe is full

- **Cause:** `c8814e289` removed `sys.io.ChildProcess`, whose `writeStdin` answered the bytes accepted, 0 when full.
  `std.process`'s `ChildInput.write` waits until every byte is taken; `ChildNatives` is internal.
- **Effect:** a child that stops reading (a busy language server, a stuck git) freezes the UI thread; Windows queues 1
  MB, POSIX pipes 64 KB.
- **Decision:** denied for now. Exosuit keeps large child writes off the UI thread and writes through one place,
  `process.ChildProcesses.write`. Revisit with numbers.
- **Proposed patch if wanted:** `ChildInput.writeWithin(timeoutSeconds, buffer, offset, length):Result<Int, IoError>`,
  mirroring `ChildOutput.readWithin`.

#### H-UI1: a public way to deliver the mouse as touch (desktop phone form)

- **Cause:** `NativeInputAdapter` became internal, so its static `mouseAsTouch` (added for Exosuit's phone form,
  `51c538f76`) cannot be set from `graphical/src/app/GraphicalMain.hx` for `EXOSUIT_FORM_FACTOR=phone`.
- **Decision:** deferred; it only affects a dev-only phone form on desktop. The line is dropped with `TODO(H-UI1)`, so
  that form gets mouse events, not touches.
- **Proposed patch:** a host option such as `DesktopWindowOptions.mouseAsTouch`.

#### F-FONTS: Windows font fallback loads every registry font into a family (~200 MB RSS per family)

- **Cause:** `system_font_fallback` (`packages/ui/native/src/prepare/text_engine.cpp`) loads all family-only candidates as
  a group, and on Windows all 86 registry fonts are family-only; each face's glyph bounds are read, which faults in
  each whole file. Measured: 402 MB of mapped fonts for 86 files.
- **Exosuit side (done):** registers Arial and Segoe UI Symbol (and Segoe UI Symbol after Consolas): mapped fonts 402 to
  6.5 MB, window RSS 857 to 460 MB on the old haxeon. Characters outside those fonts (CJK, Devanagari) still load the
  whole group per family.
- **Decision:** not taken. A patch that resolves fallbacks per character through DirectWrite (`IDWriteFontFallback::
  MapCharacters`; haxeon branch `ml-1205-mem-fonts-haxeon` `bc0904903`, +148/-9 in 3 files) is offered to tritao as a
  suggestion. Built and checked for compile errors only; behaviour change: Latin without a default-family font draws in
  Segoe UI, not Arial.

## Building haxeon's own tools with haxeon (2026-11-11)

Tried with the haxeon-built compiler (`hl bootstrap/compiler.hl --entry=<main> --root=src --root=stdlib
--sources-file=<all src and stdlib .hx>`). The compiler stops at the first error, so each entry point was retried
after a fix or a throwaway stub. Result on `exosuit-m19` (9e0a4259) plus the fixes below (haxeon branch `hx-only`):

| Entry point | Compiles | Runs | Blocking |
|---|---|---|---|
| `FfiAuditMain` | yes | yes, identical output | none (after the `Process.run` fix) |
| `Main` (test-program compiler) | yes | yes | none |
| `tools.HaxeonCli` | no | - | stock `sys.io.Process` streams, `FileSystem.stat`, `Bytes.toHex`, `File.read`, null safety |
| `compiler.tools.CompilerServer` | no | - | `sys.net.Socket`/`Host`, `File.read`, then the CLI's list |
| `LspMain` | no | - | `Sys.stdin()`, `FileOutput.write(Bytes)`, `haxe.io.FPHelper`, then the CLI's list |
| `build.HaxeonBuild` | no | - | the CLI's list (it shares the build executor) |

### Fixed while trying

- **Quoted object field names did not parse.** `{version: 1, "package": {...}}` failed with `E0002: Expected
  Identifier, got StringLiteral` (`HaxeonCli.buildLiveHost`). Fixed in haxeon `a631f5b40`; test
  `tests/programs/quoted-object-field.hx`.
- **`{}` in a value branch was "Expression block requires a result expression".** `cond ? {} : value`
  (`ProfilerService.execute`). Now an empty object literal; it was always an error there. Same commit; test
  `object-literal-empty-branch.hx`.
- **An unbraced catch body before another `catch` did not parse.** `try f() catch (a:A) throw a catch (_:Dynamic) {}`
  failed with `E0002: Expected Semicolon, got Catch` (`LspProtocol`). Fixed in `f77471d17`; test
  `try-unbraced-catches.hx`.
- **`catch (_)` without a type did not parse** (`E0002: Expected Colon`, `BuildEnvironment`). It now catches any
  value like `catch (_:Dynamic)`; stock Haxe types the variable as `haxe.Exception`. Same commit; test
  `try-untyped-catch.hx`.
- **`sys.io.Process.run` with arguments threw on Windows** ("Process arguments are not yet supported on Windows"), so
  a haxeon-built FFI audit failed to run clang. Fixed in the runtime, `22852dab6` (quotes like the streaming spawn).
  Needs a rebuilt `haxeon_runtime.hdll`.
- **Missing `Path.extension`, `withoutExtension`, `withExtension`, `addTrailingSlash`, `Sys.print`, `File.copy`.**
  Added in `6562434f6`; test `path-extension.hx`.

### Open

- **Rest parameters do not parse.** `static function path(...parts:String)` fails with `E0002: Expected Identifier,
  got Dot`. The only one in haxeon's sources (`HaxeonBuild.path`) now takes an `Array<String>` (`9d986eda2`). Status:
  supported in the current checkout (`Parser.matchEllipsis`, `Parser.restType` and `stdlib/haxe/Rest.hx`).
- **The stock fallback idiom `@:hlNative(...) function f() return 0;` is rejected** with `E1021: @:hlNative binds
  only an extern function`. `CompilerServer.processId` now uses `Sys.getPid()` under `#if haxeon` (`3986cfbf3`).
  Probably deliberate; listed so nobody re-adds the idiom.
- **`switch` over a class value with only `case _:`** fails with `E1019: Switch requires an Int, String, array, or
  enum value` (`BuildPlanner.project`, rewritten in `3986cfbf3`). Stock Haxe accepts it. Low priority.
- **Null safety in tool code.** `Map.get` returns `Null<T>`, and a null check on a call result
  (`if (f() != null && f().length > 0)`) does not narrow the second call. Stock Haxe accepts both. About 175
  `.get(` calls in `build/`, `tools/`, `project/`, `editor/`, `profiler/`, `compiler/service/` (~18k lines no haxeon
  build has typed yet). Each needs a local, a `??` default or an explicit error. Deliberate in haxeon (see
  "Unclear" below); the work is in the tool sources. Seen at `BuildPlan.hx:92` (fixed), `CompilerClient.hx:323`,
  `Executor.hx:92, 148, 207, 278, 303`.
- **An untyped `cast` needs an expected type** (`E1003: Untyped cast requires an expected type`). Deliberate; noted
  because it rules out bulk `cast` workarounds for the item above.

- **`Std.string` of an array prints `[a, b]`; stock HashLink prints `[a,b]`.** Seen as the only difference between
  Wasm built by a stock-built and a haxeon-built compiler: the code is identical, the debug name section spells
  function types like `Function([Bytes, Array(Bytes)], ...)`. Harmless there; anything that parses or compares such
  strings would differ. Status: open, maybe deliberate.

### Standard library needed by the tools in the 2026-11-11 build

**Current checkout:** the missing API list below is historical. The SDK now includes socket and host classes,
streaming `sys.io.Process`, Haxe I/O streams, file status and the listed Haxe utility modules.

- `sys.net.Socket` and `sys.net.Host` (worker and client: bind, listen, accept, connect, `setTimeout`, `select`,
  `host()`, `input`/`output`). Needs runtime natives; `CompilerServer`, `CompilerClient`, `HldiClient`,
  `ProfileCapture`.
- Stock `sys.io.Process`: `new Process(cmd, args)` with `stdout`/`stderr` as `haxe.io.Input`, `stdin` as
  `haxe.io.Output`, `exitCode(block)`, `kill`, `getPid`. haxeon has `Process.run` (whole-output strings) and the
  nonblocking `ChildProcess`. `ProcessRunner` (the build executor) and `BuildEnvironment` use the stock API; a
  haxeon branch of `ProcessRunner` over `ChildProcess.spawn` (which already takes cwd and environment) is the likely
  route.
- `haxe.io.Input`, `haxe.io.Output`, `haxe.io.Eof`, `haxe.io.Error`; `Sys.stdin()`; `FileOutput.write(Bytes)` and
  `FileOutput` usable as an `Output`; `File.read`/`File.write` streams (`sys.io.FileInput`, `FileSeek`).
- `FileSystem.stat` and `sys.FileStat` (`mode`, `mtime`, `size`, `dev`, `ino`); haxeon has `FileSystem.metadata`
  (size, modified, changed).
- `haxe.Timer` (`stamp`), `haxe.SysTools` (`quoteWinArg`), `haxe.io.FPHelper`, `Bytes.toHex` (listed below too).

## Runtime: hl.exe exits with 0xC0000409 after an uncaught exception (Windows)

- **Seen:** `scripts/test-workspace-terminals.py` stage `history-restore` (and once `contracts`). The Haxe stack of the
  uncaught exception prints, then `hl.exe` exits with 3221226505 (STATUS_STACK_BUFFER_OVERRUN, a fail-fast) instead of
  exit 1, so the failure looks like a crash. The test client holds native terminalkit/sqlite handles and a PTY child.
- **Not the cause of the test failure.** The failure was the product bug fixed in `WorkspaceTerminalManager` (a Windows
  ConPTY clears the visible page on start, erasing the "Shell restarted" separator; it now goes into scrollback). The
  exit code only accompanied that exception: no run with a passing test crashed.
- **Status:** open, not diagnosed further (no minidump taken). If it recurs on a passing run, capture a dump with
  WER LocalDumps for `hl.exe` and look at which native library's `/GS` cookie check fails during teardown.

## Runtime: a Windows pipe listener stops after a client left before it was accepted

- **Seen:** a terminal host that was suspended while a workspace service connected to its pipe and gave up never
  accepted another connection after it was resumed; every later service found it "running but not answering".
- **Cause:** NativeKit's local listener (`vendor/nativekit/src/transport/transport.cpp`, the `ConnectNamedPipe` loop)
  accepts `ERROR_PIPE_CONNECTED` and `ERROR_PIPE_LISTENING` but treats `ERROR_NO_DATA` (the client connected and closed
  before the server called `ConnectNamedPipe`) as a failure: it emits `TransportFailed` for the listener and stops.
- **Workaround:** `NativeRpcHub.listen` takes a `failed` callback for the listener's failure, and the host listens
  again (`TerminalHostMain`, "the pipe stopped accepting connections; it listens again").
- **Status:** open in haxeon; the fix would `DisconnectNamedPipe` on `ERROR_NO_DATA` and loop.

### Calling an optional function field of a structure: "Cannot call non-function field"

- **Symptom:** `E1007: Cannot call non-function field "failed"` for `if (entry.failed != null) entry.failed();` where
  `entry` is `{..., ?failed:Void->Void}` (`NativeRpcHub.onEvent`).
- **Workaround:** read it into a local first: `var failed = entry.failed; if (failed != null) failed();`.
- **Status:** open; stock Haxe accepts the direct call.

## Runtime: the collector does not count large native byte exports

- **Seen:** a process that repeatedly exports a long terminal history (`Emulator.historySnapshot`, up to 16 MiB, and
  its encoded copy) grows by gigabytes: HashLink's heap counters stay under 70 MiB while the process holds 2.7 GiB, so
  no collection starts until other allocation reaches the 64 MB trigger, about a minute later. Measured 2026-11-12 in
  the workspace service (its periodic SQLite history save, since removed).
- **Workaround:** the terminal host, which now writes its last screen (`screen.bin`) every 30 s or more while the
  screen changes, calls `hl.Gc.major()` after a save of 4 MiB or more (`TerminalHostMain.saveScreen`).
- **Status:** open; not reduced to a small repro. A fix would have the runtime count the bytes of large buffers
  towards its collection trigger.

## Standard library gaps

These gaps forced hand-written replacements at the time. **Current checkout:** `Bytes.toHex()`, the calendar
getters on `Date`, `DateTools.format`, `sys.FileSystem.stat`, `sys.io.File.read`, `FileInput.seek` and
`sys.io.File.copy` are available. For durability on native targets, use `std.fs.FileHandle.sync()` to wait for
the file's writes to reach disk, or `std.fs.Files.writeAtomic` for whole-file replacement. `FileOutput.flush()`
is not a disk sync.

- **No `haxe.io.Bytes.toHex()`, and the error does not say so.** `bytes.toHex()` fails with "E1007: Cannot call method
  on non-object" naming the receiver, even when it is a local typed `Bytes` (seen 2026-11-06 in
  tests/haxeon-rpc RpcCompatibilityTests). Workaround: `[for (i in 0...b.length) StringTools.hex(b.get(i), 2)].join("")`.
- **`Date` has only `now()` and `getTime()`:** no `getFullYear`, `getMonth`, `getDate`, `getHours` and so on.
  The workspace migration (removed 2026-11-15) computed the calendar date from the epoch time by hand.
- **No `DateTools`** (`DateTools.format` and the rest).
- **`Bytes` has no `toHex`:** a hex
  fingerprint is a hand-written loop (`WorkspaceCatalogService.hex`).
- **No fsync / flush-to-disk for ordinary file writes, and no `FileOutput.flush` to disk.** `File.saveBytes` and
  `FileOutput` give no durability. Only `sys.io.AtomicFile` flushes (fsync, or FlushFileBuffers, plus the parent
  directory on POSIX), and it publishes a whole file from memory. The migration's backups therefore go through
  `AtomicFile.createBytes`, one file at a time. There is no directory fsync for a created directory.
- **No `sys.FileSystem.stat`, and no `sys.io.File.read` / `FileInput`** ("E1007: Unknown instance method
  sys.FileSystem.stat", seen 2026-11-11). `FileSystem.metadata(path)` gives the size and a whole-second modification
  time. Workaround: `controller.LiveBuildFeed` tails an append-only file by its size and reads it whole when it grows,
  since it cannot seek.
- **Paths of 260 characters or more are not found on Windows** (`FileSystem.exists` false, the other calls fail; seen
  2026-11-12 with a Claude Code record under a deep folder). `hl.exe` has no long-path-aware manifest and the runtime
  passes paths to the C runtime unchanged. The `\\?\C:\...` form with backslashes only works (checked with the same C
  runtime call, `_wstat32`; forward slashes after the prefix do not). Workaround: `workspace.provider.LongPath.of` turns
  a long drive path into that form before the call (Claude and Codex records). A fix in haxeon would add the manifest
  entry, or the prefix, in the runtime's path conversion.
- **No `sys.io.File.copy`.** Workaround: `File.saveBytes(to, File.getBytes(from))`, which reads the whole file into
  memory. Added in haxeon `6562434f6` (it copies through memory the same way).

## Standard library: sys.io.Process built wrong Windows command lines

- **Symptom:** a CLI built by the self-hosted compiler (`HAXEON_SELF_HOSTED_CLI=ON`, 2026-12-01) printed `haxeon 0.3.0
  (compiler unknown, HashLink unknown)`, and `haxeon doctor` reported MSVC missing. Its `git -C <path>` child received
  the path as `^C:\...^`, and `new Process("<dir>\hl.exe", ["--version"])` failed with "Could not start process".
  The CLI built by stock Haxe was fine, because stock Haxe compiles its own `sys.io.Process`.
- **Repro:** `haxeon/tests/programs/stdlib-process.hx` on Windows (it skipped Windows before): the program runs itself
  as a child with arguments containing spaces, quotes, `^ & | < > ( ) % !`, backslashes and trailing backslashes, and
  compares what the child received. Exit 22 before the fix.
- **Cause:** on Windows the runtime (`native/runtime/processes.c`) hands one command line to `CreateProcess`, with no
  cmd.exe in between. `stdlib/sys/io/Process.hx` built that line with `SysTools.quoteWinArg(part, true)`, the variant
  that escapes cmd.exe's meta characters with `^` for `Sys.command`. With no cmd.exe to remove them, the carets reached
  the child: `"C:\x"` became `^"C:\x^"`, and a quoted program path was no longer a program name. Without arguments,
  the line went to `CreateProcess` too, so a shell line (`a > log 2>&1`, as `WatchRun` and `ProfileCapture` pass) was
  not run by a shell at all. Haxe's own HashLink `Process` builds `"cmd" args...` with C-runtime quoting only, and
  `"%COMSPEC%" /C "line"` for the shell form.
- **Fix:** haxeon `6248d8d59` builds the line as Haxe's HashLink `Process` does: `"%COMSPEC%" /C "cmd"` without
  arguments; `"cmd"` and `quoteWinArg(argument, false)` for each argument otherwise. Other platforms pass the argument
  array to the runtime unchanged and are not affected.
- **Status:** fixed. `stdlib-process` passes on Windows (exit 42).

## Standard library: Sys.command on Windows did not escape cmd.exe's meta characters

- **Symptom:** `Sys.command(program, args)` on Windows with an argument holding `^ & | < > ( ) % !` (seen 2026-12-01
  while reviewing the `sys.io.Process` fix) ran the part after `&` or `|` as a command of its own, or redirected to a
  file, instead of passing the text to the program.
- **Repro:** `haxeon/tests/programs/stdlib-process.hx` on Windows: `Sys.command` runs the program itself with such
  arguments, and the child writes what it received to a file. Exit 27 before the fix.
- **Cause:** the runtime's `__sys_command` runs the line through cmd.exe (`system`). `stdlib/Sys.hx` quoted each argument
  as `"..."` with `\"` only, which cmd.exe does not treat as quoting for its own operators, and it did not replace `/` in
  the program name. Haxe's HashLink `Sys.command` builds the line with `SysTools.quoteWinArg(part, true)`, which also
  escapes the meta characters with `^` (cmd.exe removes them), after turning `/` in the program into `\`.
- **Fix:** `Sys.command` builds the Windows line as Haxe does. Other platforms are unchanged.
- **Status:** fixed. `stdlib-process` passes on Windows (exit 42), compiled with `bootstrap/compiler.hl`.

## Self-hosted compiler: exits 1 when the output folder does not exist

- **Symptom:** `hl bootstrap/compiler.hl ... --output=<dir>/program.hl` with `<dir>` missing compiles the whole program,
  then exits 1. It prints only `Uncaught exception: Could not open output file` and a stack, naming no path; a caller
  that hides the compiler's output on success or folds it into its own error (seen 2026-12-01 while moving the Windows
  tools off stock Haxe) shows just "exit 1". Stock Haxe creates the folder.
- **Repro:** any entry, e.g. a one-class `Hello` with `--root=src --root=stdlib --sources-file=... --output=nested\deeper\program.hl`
  in a folder without `nested` (0.7 s, exit 1); the same with `--output=program.hl` passes.
- **Cause:** `CompilerDriver.compile` writes `request.output` and its side files with `File.saveBytes`/`saveContent`,
  which do not create folders.
- **Workaround:** create the folder first (CompilerClient and ToolArtifacts build into a temporary folder they create).
- **Fix:** haxeon `72ab50ef0` (branch `exosuit-windows-build`): the driver creates the parent folder of every output it
  will write (`--output`, the published output, `--xml`, `--ir-output`, `--inputs-output`, the FFI header, the entry id
  and baseline outputs) before writing, and names the folder if it cannot.
- **Status:** fixed in the sources; `bootstrap/compiler.hl` keeps the bug until it is next regenerated. A compiler built
  from the fixed sources by `bootstrap/compiler.hl` writes `nested\deeper\program.hl` (exit 0).

## Unclear: bug or deliberate

These are stricter than stock Haxe. Each needs a decision, and a better message if it is deliberate.

- **A closure-assigned local loses its null check across calls (E1005).** A local that a closure assigns is not
  narrowed by an `if (x != null)` across any call, since the call might run the closure. Workaround: copy it into
  a local first. This is sound flow typing, but the error does not say why.
- **After a call that always throws, only `return null;` or `return;` is accepted** as the following statement.
- **A `Null<function>` field must be called through a typed local** (`var f = this.callback; if (f != null) f();`).
- **Parsed JSON as a typedef.** The current checkout supports structural views over dynamic objects, including
  arrays from `haxe.Json.parse`. A typed view is not schema validation: see `tests/programs/json-typed-object-array.hx`
  and `json-decoded-object-array.hx` for the distinction.
- **A `;` after a block inside a block is a parse error** ("E0002: Expected expression", seen 2026-11-12):
  `for (i in 0...5) { try f() catch (_:Dynamic) {}; g(); }` is accepted by stock Haxe and rejected here at the `;`.
  Workaround: put the statements on lines of their own, with no `;` after the `}`.
- **A `Null<Int>` field does not initialise an `Int` local** ("E1002: Type mismatch for local "total"", seen
  2026-11-12 in `RpcTerminalBackend`): `var total:Int = snapshot.total;` with `total:Null<Int>` in a typedef is
  accepted by stock Haxe on HashLink. Workaround: `var total:Int = snapshot.total == null ? 0 : snapshot.total;`.
  The message does not say that nullability is what differs.
- **An `if` with no `else` cannot be a closure's whole body inside a call** ("E0002: Expected Else, got RightParen",
  seen 2026-11-15 in `ExosuitApp` and `WorkbenchPanel`): `f(function(name) if (ok) title = name);` is accepted by
  stock Haxe. Workaround: braces, `f(function(name) { if (ok) title = name; });`.

## Generated helper code names an enum abstract value without its type

`haxeon/src/compiler/types/typing/EnumEqualityGenerator.hx:98` writes `originKind: Helper`. When a program that also
compiles the haxeon compiler (the editor does) declares another enum abstract with a value named `Helper` (`exohost.ExohostKind`
did), the build fails with E1005 "Ambiguous enum abstract value "Helper"". An abstract in another package should not make
an unqualified value inside the compiler's own package ambiguous. Workaround in exosuit: the exohost kind is `HelperProcess`.
Fix in haxeon: qualify the value (`FunctionOriginKind.Helper`), or prefer the abstract of the expected type.

## UIKit: TreeView.focusItem on a restored context

Seen 2026-11-16 with driven input (`m19_group_entry`): a click on a Workbench row that takes the window back to a
context it showed before (a group entered a second time, or the root after a group) leaves no widget with the
keyboard, so Down and Enter do nothing until the next click. The first entry into a context keeps the row focused, and
`exosuit.ui.focus` on the same row afterwards succeeds, so the row is focusable; the request of `TreeView.focusItem` is
dropped. Likely cause: the row build checks `interactionStates` for `Focused` to decide that the request is met, and a
restored context's retained row node still carries that state from when the context was last shown, so the request is
cleared without focusing (`haxeon/packages/ui/haxe/haxeon/ui/widgets/collections/TreeView.hx`, the row build
callback). Fix in haxeon: treat the request as met only when `focus.focusedId` is the row's id. No workaround in
exosuit; the scenario clicks the root's row once more before using the keyboard.

## UI package: per-keystroke frame costs (goal-1206b track K, 2026-12-06)

Not compiler bugs: haxeon UI package changes made for Exosuit's typing latency, recorded here as the goal asks for every
haxeon change. Haxeon commits on c2b9d067f: dc489b1d7, 21c65a869, 1486997ac. Profile: `measure.ps1 -Drive type_burst -DriveProfile sampling` and render_cost's frame phases (F marks).

- **Wavy underlines tessellated every frame** (`widgets/text/TextDecoration.hx`): each underline was a new transient path,
  and the renderer's path cache is keyed by the path handle, so every visible diagnostic underline was tessellated and
  uploaded again on every frame (render_cost type-editor on Exosuit main: 41 path preparations and 3.8 MB uploaded per
  frame). Fixed on haxeon `goal-1206b-k`: one path per width, kept with a paint per color, stroked moved into place, with
  butt caps and miter joins (the segments meet tangent; round joins only added vertices). Underlines the viewport clips,
  and any past 512 widths, are stroked transiently: kept paths are never evicted, so zooming through many widths fills
  the cache and later widths are tessellated per frame as before.
- **A delayed animation requested a frame** (`animation/AnimationScheduler.hx`, `host/UiHost.hx`): `track` asked for a
  frame even for an animation that starts by waiting, so a refresh scheduled from a paint drew one more frame at once.
  The desktop UiHost reads the wait after each frame, so it now skips the request for such animations tracked while it
  renders; a frame that ends without rendering asks for the frame it skipped.
- **Underline rectangles per grapheme** (`widgets/text/TextDecoration.hx`, `TextEditorLayout.hx`): an underline's
  rectangles came from `selectionRangeRects`, two native caret queries per grapheme, and an edit drops the grapheme
  geometry of its paragraph group, so every underline in it was measured grapheme by grapheme again on the keystroke's
  frame (53% of the frame's paint in the profile). `TextEditorLayout.underlineRects` takes one rectangle per visual row
  from the carets at the row part's ends (a part reaching the row's end ends at the line break's leading edge); wrapped or
  right-to-left text keeps the grapheme path. Render phase 5.5 ms (one run, cached wavy paths only) -> 1.17 ms (3 runs,
  measured together with Exosuit's minimap deferral).
- **Open**: cached path geometry is still copied into the frame's vertex buffer and uploaded every frame (about 0.9 MB per
  frame with 41 underlines); the accessibility bridge sends the whole document text after each edit
  (`TextEditorState.semanticsValue`, about 0.3 ms per key on a 6000-line file).

## Self-hosting check: the self-hosted compile server cannot start on Windows

Seen 2026-11-18 on upstream main `ff7e29aac` (+ our series, `5d2c7ab19`): `haxeon scripts/check-self-hosting.hx` passes
the fixed point (stage 1 = stage 2) and builds all 9 entry points, then fails its "programs" step: the test driver's
compile server exits with "A secure random token requires the Haxeon runtime". `CompilerServer.windowsSecureToken`
(`src/compiler/tools/CompilerServer.hx`) calls the runtime's `__host_secure_random_token` only `#if (hl && !haxeon)`;
built by haxeon itself (the self-hosted server this step tests), it throws. So the step cannot pass on Windows.
Fix in haxeon: bind `__host_secure_random_token` for haxeon-built HashLink too (or use the platform's random source).
Not a port problem; the gate the port relies on (fixed point and entry points) passes.
Fixed upstream in haxeon `87c930436` ("Bind the compile server's secure-token native when Haxeon builds it, so haxeon-aot
can serve on Windows"): `CompilerServer.hx` now binds `__host_secure_random_token` under `#if hl` alone. (A1 above is a
different failure of the same programs step.)
