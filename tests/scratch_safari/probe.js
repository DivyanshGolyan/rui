const done = arguments[arguments.length - 1], say = [];
(async () => {
  if (!navigator.gpu) return say.push("no WebGPU " + navigator.userAgent);
  const a = await navigator.gpu.requestAdapter();
  if (!a) return say.push("no adapter");
  say.push([...a.features].join(), "limits " + ["maxStorageBuffersPerShaderStage", "maxComputeWorkgroupStorageSize", "maxComputeInvocationsPerWorkgroup"].map((k) => a.limits[k]).join());
  const real = a.requestDevice.bind(a);
  for (const want of [["shader-f16", "subgroups"], ["shader-f16"], []]) {
    const err = [];
    const f = want.filter((n) => a.features.has(n));
    const device = await real({ requiredFeatures: f });
    device.addEventListener("uncapturederror", (e) => err.length < 6 && err.push(String(e.error.message).slice(0, 400)));
    const { TinyNedoWebGPUSolver } = await import("/cloth-trial/nedo/engine.js"), { buildClothGrid } = await import("/cloth-trial/nedo/mesh.js");
    const mesh = buildClothGrid(33, 19, 1, 0.56, { plane: "xz", origin: [0, 0.0075, 0.28], kb: 1.6e-3, pinMask: (x, y, z, i) => i < 33 });
    device.pushErrorScope("validation");
    const s = await TinyNedoWebGPUSolver.load(device, mesh, location.origin + "/cloth-trial/nedo");
    const e0 = await device.popErrorScope();
    if (e0) err.push("making: " + e0.message.slice(0, 600));
    const read = async (buf, n) => {
      const b = device.createBuffer({ size: n, usage: GPUBufferUsage.COPY_DST | GPUBufferUsage.MAP_READ }), e = device.createCommandEncoder();
      e.copyBufferToBuffer(buf, 0, b, 0, n); device.queue.submit([e.finish()]); await b.mapAsync(GPUMapMode.READ);
      return new Float32Array(b.getMappedRange().slice(0));
    };
    const sum = (v) => { let bad = 0, zero = 0, max = 0; for (const x of v) Number.isFinite(x) ? (x ? (max = Math.max(max, Math.abs(x))) : zero++) : bad++; return `bad ${bad} zero ${zero} max ${max.toPrecision(4)} of ${v.length}`; };
    const n = mesh.positions.byteLength, out = { features: f.join(), start: sum(await read(s.posCurrBuf, n)) };
    for (let i = 0; i < 4; i++) {
      device.pushErrorScope("validation");
      const e = device.createCommandEncoder();
      s.encodeStep(e, { substeps: 2, dt: 1 / 60, iterations: 8, usePinTargets: false, damping: 1.2, mu: 110, ka: 160, floorY: -0.0043, windDrag: 0.25, windLift: 0.03 });
      device.queue.submit([e.finish()]);
      const x = await device.popErrorScope();
      if (x) err.push("step: " + x.message.slice(0, 600));
      out["step" + i] = sum(await read(s.posCurrBuf, n));
      if (i < 1) for (const k of ["candidateBuf", "inertialBuf", "gradBuf", "rawGradBuf", "logScaleBuf", "updateOutBuf", "lastUpdateBuf"]) out[k] = sum(await read(s[k], k === "logScaleBuf" ? 32 : n));
    }
    out.err = err;
    say.push(out);
  }
})().catch((e) => say.push("threw " + e + " " + e.stack)).finally(() => done(say));
