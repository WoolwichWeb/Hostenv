import { WASI, OpenFile, File, ConsoleStdout } from "./wasi.js";
import glue from "./ghc_wasm_jsffi.js";
globalThis.providerSession = location.hash.slice(1) || document.querySelector('meta[name="session"]').content;
history.replaceState(null, "", location.pathname);
globalThis.providerSocket = (location.protocol === "https:" ? "wss://" : "ws://") + location.host + "/api/v1";
globalThis.hostenvValue = key => key === "identifier" ? crypto.randomUUID() : key === "endpoint" ? providerSocket : providerSession;
const wasi = new WASI([], [], [
  new OpenFile(new File([])),
  ConsoleStdout.lineBuffered(line => console.log(line)),
  ConsoleStdout.lineBuffered(line => console.warn(line))
]);
const exports = {};
const {instance} = await WebAssembly.instantiateStreaming(fetch("/api/v1/hostenv-ui.wasm"), {
  wasi_snapshot_preview1: wasi.wasiImport,
  ghc_wasm_jsffi: glue(exports)
});
Object.assign(exports, instance.exports);
wasi.initialize(instance);
await instance.exports.hs_start();
