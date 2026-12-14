// Starts the browser editor: the Emscripten host (exosuit_web.js/.wasm) owns the linear memory and the
// NativeKit, UIKit and SceneKit C ABIs; the Haxeon guest (exosuit_guest.wasm, wasm32 or wasm-gc) is the editor.
// haxeon-host.js connects them. window.exosuit reports progress for tests: {state, frames, error, unavailable}.
"use strict";

const canvas = document.getElementById("canvas");
const statusLine = document.getElementById("status");
const report = window.exosuit = {state: "loading", frames: 0, error: null, unavailable: []};
report.remoteDeviceStore = window.ExosuitRemoteDeviceStore;
let hostMemory = null;
let guest = null;
let departing = false;
let loopActive = false;
let loopTicking = false;
let loopWoken = false;
let loopFrame = null;
let loopTimer = null;
let canSleep = false;
const pendingRemoteStoreRequests = new Set();

function stopLoop() {
  loopActive = false;
  if (loopTimer !== null) {
    clearTimeout(loopTimer);
    loopTimer = null;
  }
  if (loopFrame !== null) {
    if (typeof cancelAnimationFrame === "function") {
      cancelAnimationFrame(loopFrame);
    }
    loopFrame = null;
  }
  if (Module && Module.haxeonWake === wake) delete Module.haxeonWake;
}

function wake() {
  if (!loopActive || departing) return;
  if (loopTicking) {
    loopWoken = true;
    return;
  }
  if (loopFrame !== null) return;
  if (loopTimer !== null) {
    clearTimeout(loopTimer);
    loopTimer = null;
  }
  // Coalesce input, native and async browser callbacks to the next animation frame so
  // high-rate pointer/wheel events render at most once per display vsync.
  loopFrame = requestAnimationFrame(frame);
}

window.addEventListener("pagehide", () => {
  departing = true;
  stopLoop();
});

function completeRemoteStore(event, success) {
  pendingRemoteStoreRequests.delete(event.request);
  const callback = guest && guest["app.WebMain.remoteCredentialStored"];
  if (callback) {
    callback(event.request, success ? 1 : 0);
    wake();
  }
}

function completeRemotePayload(request, kind, value, success) {
  const chunk = guest && guest["app.WebMain.remoteStorePayloadChunk"];
  const complete = guest && guest["app.WebMain.remoteStorePayloadComplete"];
  if (!chunk || !complete) return;
  if (success) {
    if (typeof value !== "string" || value.length > 32768) {
      complete(request, kind, 0, 0);
      wake();
      return;
    }
    for (let index = 0; index < value.length; index++)
      chunk(request, kind, index, value.charCodeAt(index));
    complete(request, kind, value.length, 1);
  } else {
    complete(request, kind, 0, 0);
  }
  wake();
}

function listRemoteDevices(text) {
  const request = Number(text.slice("exosuit-remote-list:".length));
  if (!Number.isSafeInteger(request) || request <= 0) return;
  const store = report.remoteDeviceStore;
  if (!store) {
    completeRemotePayload(request, 1, "", false);
    return;
  }
  store.list().then(devices => completeRemotePayload(request, 1, JSON.stringify(devices), true),
    () => completeRemotePayload(request, 1, "", false));
}

function loadRemoteDevice(text) {
  let event;
  try {
    event = JSON.parse(text.slice("exosuit-remote-load:".length));
    if (!Number.isSafeInteger(event.request) || event.request <= 0
      || !/^[0-9a-f]{32}$/.test(event.machineId) || !/^[0-9a-f]{32}$/.test(event.deviceId))
      throw new Error("invalid saved-device request");
  } catch (_error) {
    return;
  }
  const store = report.remoteDeviceStore;
  if (!store) {
    completeRemotePayload(event.request, 2, "", false);
    return;
  }
  store.load(event.machineId, event.deviceId).then(credentials => {
    if (!credentials) {
      completeRemotePayload(event.request, 2, "", false);
      return;
    }
    const payload = JSON.stringify({machineId: event.machineId, deviceId: event.deviceId, credentials});
    credentials.staticPrivateKey = "";
    credentials.deviceToken = "";
    credentials.machineStaticPublicKey = "";
    credentials.relayOrigin = null;
    completeRemotePayload(event.request, 2, payload, true);
  }, () => completeRemotePayload(event.request, 2, "", false));
}

function persistRemoteDevice(text) {
  let event;
  try {
    event = JSON.parse(text.slice("exosuit-remote-store:".length));
    if (!Number.isSafeInteger(event.request) || event.request <= 0 || pendingRemoteStoreRequests.has(event.request))
      throw new Error("invalid credential request");
    pendingRemoteStoreRequests.add(event.request);
  } catch (_error) {
    console.error("The browser rejected an invalid remote-device storage request.");
    return;
  }
  const store = report.remoteDeviceStore;
  if (!store) {
    completeRemoteStore(event, false);
    return;
  }
  const credentials = {
    staticPrivateKey: event.staticPrivateKey,
    deviceToken: event.deviceToken,
    machineStaticPublicKey: event.machineStaticPublicKey,
    relayOrigin: event.relayOrigin
  };
  event.staticPrivateKey = "";
  event.deviceToken = "";
  event.machineStaticPublicKey = "";
  store.save(event.machineId, event.deviceId, credentials).then(() => {
    credentials.staticPrivateKey = "";
    credentials.deviceToken = "";
    credentials.machineStaticPublicKey = "";
    completeRemoteStore(event, true);
  }, error => {
    credentials.staticPrivateKey = "";
    credentials.deviceToken = "";
    credentials.machineStaticPublicKey = "";
    // Never include event data or credentials in diagnostics.
    console.error("Could not protect remote-device credentials in browser storage:", error && error.message);
    completeRemoteStore(event, false);
  });
}

function forgetRemoteDevice(text) {
  let event;
  try {
    event = JSON.parse(text.slice("exosuit-remote-forget:".length));
    if (!/^[0-9a-f]{32}$/.test(event.machineId) || !/^[0-9a-f]{32}$/.test(event.deviceId)) throw new Error("invalid forget request");
  } catch (_error) {
    return;
  }
  const store = report.remoteDeviceStore;
  if (store) store.remove(event.machineId, event.deviceId).catch(() => console.error("Could not remove a forgotten remote device."));
}

function fail(message) {
  if (departing) return;
  report.state = "failed";
  report.error = message;
  statusLine.textContent = message;
  statusLine.hidden = false;
  console.error(message);
}

function nativeError() {
  const pointer = Module["_nk_last_error"] ? Module["_nk_last_error"]() : 0;
  if (!pointer) return "";
  const bytes = new Uint8Array(hostMemory.buffer);
  let end = pointer;
  while (bytes[end] !== 0) end++;
  return new TextDecoder().decode(bytes.subarray(pointer, end));
}

// The host's half of the linear-memory partition the guest was compiled against.
function hostContract() {
  const read = name => Module["_nkui_haxeon_memory_contract_" + name]() >>> 0;
  if (Module["_nkui_haxeon_memory_contract_status"]() !== 0)
    throw new Error("the native heap crossed into the guest's memory");
  const contract = {
    version: read("version"), pageSize: read("page_size"), hostBase: read("host_base"), hostLimit: read("host_limit"),
    guestBase: read("guest_base"), guestLimit: read("guest_limit"), memorySize: read("memory_size")
  };
  if (hostMemory.buffer.byteLength !== contract.memorySize)
    throw new Error("the host memory does not have the contract's size");
  return contract;
}

function frame(time) {
  loopFrame = loopTimer = null;
  if (departing || !loopActive) return;
  loopTicking = true;
  loopWoken = false;
  try {
    const result = guest["app.WebMain.frame"](typeof time === "number" ? time : 0);
    if (result < 0) {
      stopLoop();
      fail("The editor stopped with an error; see the console. " + nativeError());
      return;
    }
    report.frames++;
    if (report.state === "loading") {
      report.state = "running";
      statusLine.hidden = true;
    }
    if (result === 0) {
      stopLoop();
      report.state = "stopped";
      return;
    }
    const frameCount = guest["app.WebMain.frameCount"];
    if (typeof frameCount === "function") {
      report.submissions = frameCount(0);
      report.presentations = frameCount(1);
    }
    const delay = canSleep && Module.haxeonWakeSupported ? guest["app.WebMain.wakeDelay"]() : 0;
    if (departing || !loopActive) return;
    if (loopWoken || !(delay > 0)) loopFrame = requestAnimationFrame(frame);
    else if (Number.isFinite(delay)) loopTimer = setTimeout(frame, Math.min(delay * 1000, 2147483647));
  } catch (error) {
    stopLoop();
    fail("The editor failed: " + (error.stack || error.message));
  } finally {
    loopTicking = false;
  }
}

async function startGuest() {
  if (departing) return;
  const started = await HaxeonWasmHost.instantiate(fetch("exosuit_guest.wasm"),
    {emscripten: Module, memory: hostMemory, contract: hostContract(), print: text => {
      if (text.startsWith("exosuit-state:")) report.document = JSON.parse(text.slice("exosuit-state:".length));
      else if (text.startsWith("exosuit-remote-store:")) persistRemoteDevice(text);
      else if (text.startsWith("exosuit-remote-list:")) listRemoteDevices(text);
      else if (text.startsWith("exosuit-remote-load:")) loadRemoteDevice(text);
      else if (text.startsWith("exosuit-remote-forget:")) forgetRemoteDevice(text);
      else console.log(text);
    }});
  if (departing) return;
  guest = started.exports;
  report.snapshot = () => guest["app.WebMain.snapshot"]();
  report.openFirstWorkspace = () => {
    const result = guest["app.WebMain.openFirstWorkspace"]();
    if (result === 0) wake();
    return result;
  };
  report.openDocumentation = () => guest["app.WebMain.openDocumentation"]();
  report.unavailable = started.unavailable;
  if (guest["app.WebMain.configure"](canvas.clientWidth, canvas.clientHeight) !== 0)
    throw new Error("the editor rejected the canvas size");
  if (guest["app.WebMain.main"]() !== 0)
    throw new Error("the editor did not start; see the console. " + nativeError());
  canSleep = typeof guest["app.WebMain.wakeDelay"] === "function";
  loopActive = true;
  if (canSleep) Module.haxeonWake = wake;
  loopFrame = requestAnimationFrame(frame);
}

var Module = {
  canvas,
  instantiateWasm(imports, receiveInstance) {
    WebAssembly.instantiateStreaming(fetch("exosuit_web.wasm"), imports)
      .then(result => {
        if (departing) return;
        hostMemory = Object.values(result.instance.exports).find(value => value instanceof WebAssembly.Memory);
        receiveInstance(result.instance);
      })
      .catch(error => {
        if (!departing) fail("The NativeKit host failed to load: " + error.message);
      });
    return {};
  },
  onRuntimeInitialized() {
    if (departing) return;
    if (!hostMemory) {
      fail("The NativeKit host did not export its memory");
      return;
    }
    startGuest().catch(error => {
      if (!departing) fail("The editor failed to start: " + (error.stack || error.message));
    });
  },
  print: text => console.log(text),
  printErr: text => console.error(text)
};
