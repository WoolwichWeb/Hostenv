import { WASI, OpenFile, File, ConsoleStdout } from "./wasi.js";
import glue from "./ghc_wasm_jsffi.js";
const wasi = new WASI([], [], [
  new OpenFile(new File([])),
  ConsoleStdout.lineBuffered(line => console.log(line)),
  ConsoleStdout.lineBuffered(line => console.warn(line))
]);
const exports = {};
const {instance} = await WebAssembly.instantiateStreaming(fetch(document.querySelector('meta[name="wasm"]').content), {
  wasi_snapshot_preview1: wasi.wasiImport,
  ghc_wasm_jsffi: glue(exports)
});
Object.assign(exports, instance.exports);
wasi.initialize(instance);
await instance.exports.hs_start();
