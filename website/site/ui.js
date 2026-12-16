import { connect } from "./trial.js";
import { workspace, autosave } from "./workspace.js";

const $ = (s) => document.querySelector(s);
const all = (s) => [...document.querySelectorAll(s)];
let term, fit, proc, vm, saves, bootTimeout;
let diskFault = false;
let phase = "starting";
const isPhone = matchMedia("(pointer: coarse)").matches;
const desktop = !isPhone && /Mac|Linux/.test(navigator.platform);
const root = document.body,
  tty = $("#tty"),
  boot = $(".boot"),
  dialog = $("dialog");
root.addEventListener("keydown", () => root.classList.add("keys"), true);
root.addEventListener("pointerdown", () => root.classList.remove("keys"), true);
function openPanel(which) {
  $("#install").hidden = which !== "install";
  $("#about").hidden = which !== "about";
  $("#title").textContent =
    which === "install" ? "Install Rui" : "About this demo";
  dialog.showModal();
}
$(".dismiss").onclick = () => dialog.close();
dialog.onclose = () => {
  if (!isPhone) term?.focus();
};
dialog.onclick = (e) => {
  if (e.target === dialog) {
    const r = dialog.getBoundingClientRect();
    if (
      e.clientX < r.left ||
      e.clientX > r.right ||
      e.clientY < r.top ||
      e.clientY > r.bottom
    )
      dialog.close();
  }
};
$(".info").onclick = () => openPanel("about");
for (const b of all(".install")) b.onclick = () => openPanel("install");
const command = "curl -fsSL https://ruicode.com/install | sh";
for (const b of all("[data-copy]")) {
  b.innerHTML = `<span>${command}</span><svg aria-hidden="true"><use href="#copy"/></svg>`;
  b.setAttribute("aria-label", "Copy install command");
  b.hidden = !desktop;
  let timer;
  b.onclick = async () => {
    try {
      await navigator.clipboard.writeText(command);
      b.classList.add("copied");
      b.querySelector("use").setAttribute("href", "#check");
      $("#say").textContent = "Copied install command";
      clearTimeout(timer);
      timer = setTimeout(() => {
        b.classList.remove("copied");
        b.querySelector("use").setAttribute("href", "#copy");
        $("#say").textContent = "";
      }, 1650);
    } catch {
      const r = document.createRange();
      r.selectNodeContents(b.firstChild);
      const s = getSelection();
      s.removeAllRanges();
      s.addRange(r);
      $("#say").textContent = "Select Copy to copy this command";
    }
  };
}
if (!desktop)
  $("#install p").textContent =
    "Open the installation guide on a supported computer.";
const keys = {
  Escape: "\x1b",
  Tab: "\t",
  Up: "\x1b[A",
  Down: "\x1b[B",
  Enter: "\r",
};
for (const b of all("[data-key]")) {
  b.onpointerdown = (e) => e.preventDefault();
  b.onclick = () => {
    if (!isPhone) term?.focus();
    send(keys[b.dataset.key]);
  };
}
$(".keyboard").onclick = () => term?.blur();
const view = window.visualViewport;
function viewport() {
  if (view && Math.abs(view.scale - 1) > 0.01) return;
  const height = Math.floor(view?.height || innerHeight);
  root.style.setProperty("--height", height + "px");
  root.style.setProperty("--top", (view?.offsetTop || 0) + "px");
  root.classList.toggle("short", height < 560);
  root.classList.toggle("tiny", height < 310);
}
viewport();
window.addEventListener("resize", viewport);
view?.addEventListener("resize", viewport);
view?.addEventListener("scroll", viewport);
const messages = {
  restricted: [
    "The sponsored model isn’t available to you here.",
    "Install Rui to use your own provider.",
    "Install Rui",
  ],
  limited: [
    "This request exceeds the remaining trial credit.",
    "Try a smaller conversation or install Rui locally.",
    "Install Rui",
  ],
  personal: [
    "You’ve used your free trial.",
    "Install Rui to keep coding with your own provider.",
    "Install Rui",
  ],
  global: [
    "Today’s sponsored trials are full.",
    "Your credit is unchanged. We’ll check again at midnight UTC.",
    "Install Rui",
  ],
  busy: [
    "All sponsored spots are busy.",
    "We’ll check again shortly.",
    "Install Rui",
  ],
  offline: [
    "The model is unavailable.",
    "Your workspace is still here.",
    "Retry",
  ],
  verify: [
    "One quick check before you continue.",
    "Verify to use the sponsored model.",
    "Verify",
  ],
};
let timer;
const trial = connect(showState);
function refresh() {
  return trial.refresh().catch(() => showState("offline"));
}
function showState(next) {
  if (phase === "ended") return;
  clearTimeout(timer);
  const item = messages[next];
  $("#notice").hidden = !item;
  if (!item) return;
  $("#notice b").textContent = item[0];
  $("#notice span").textContent = item[1];
  $("#notice button").textContent = item[2];
  $("#notice button").onclick = () => {
    if (item[2] === "Install Rui") openPanel("install");
    else refresh();
  };
  if (next === "busy") timer = setTimeout(trial.status, 20000);
  if (next === "global") {
    const now = new Date();
    const midnight = new Date(now).setUTCHours(24, 0, 0, 0);
    timer = setTimeout(trial.status, midnight - now.getTime() + 1000);
  }
}
function step(text, value) {
  $(".boot span").textContent = text;
  root.style.setProperty("--progress", value);
}
function fallback(title, text, install = false) {
  phase = "ended";
  clearTimeout(bootTimeout);
  clearTimeout(timer);
  saves?.stop();
  root.classList.remove("live");
  $("#notice").hidden = true;
  $("#challenge").hidden = true;
  boot.hidden = false;
  tty.inert = true;
  $(".boot b").textContent = title;
  $(".boot span").textContent = text;
  $(".track").hidden = true;
  const b = $(".boot button");
  b.hidden = false;
  b.textContent = install ? "Install Rui" : "Try again";
  b.onclick = () => (install ? openPanel("install") : location.reload());
  $(".health").textContent = "Paused";
}
function resize() {
  if (!fit || !tty.clientWidth || !tty.clientHeight) return;
  const size = fit.proposeDimensions();
  if (
    size &&
    size.cols >= 2 &&
    size.rows >= 2 &&
    (term.cols !== size.cols || term.rows !== size.rows)
  ) {
    term.resize(size.cols, size.rows);
    proc?.resize(size.cols, size.rows);
  }
}
async function run(cmd, input) {
  const r = await vm.exec("bash", ["-ec", cmd], { input });
  if (r.exitCode) throw new Error(r.stderr || `Guest exit ${r.exitCode}`);
  return r.stdout.trim();
}
async function sync() {
  if (!(await vm.sync({ timeout: 15000 })) || diskFault)
    throw Error("Storage unavailable");
}
function warning() {
  root.classList.add("fault");
  diskFault = true;
  $(".health").textContent = "Couldn’t save";
  $(".caption").textContent = "Keep this tab open. Changes may be lost.";
}
function send(data) {
  if (!proc || phase === "ended") return;
  proc.write(data);
  if (phase === "ready" && /[\r\n]/.test(data)) saves.submitted();
}
async function mountTerminal() {
  const { Terminal } = await import("./xterm.mjs");
  const { FitAddon } = await import("./addon-fit.mjs");
  await document.fonts.load("14px Jet");
  term = new Terminal({
    fontFamily: "Jet,monospace",
    fontSize: innerWidth < 600 ? 13 : 15,
    lineHeight: 1,
    scrollback: 2000,
    cursorBlink: false,
    theme: {
      background: "#262626",
      foreground: "#deddd8",
      cursor: "#ff9060",
      selectionBackground: "#98533299",
    },
  });
  fit = new FitAddon();
  term.loadAddon(fit);
  term.open(tty);
  resize();
  new ResizeObserver(resize).observe(tty);
  term.onData(send);
  let drag;
  tty.addEventListener("pointerdown", (e) => {
    if (e.pointerType === "touch")
      drag = e.isPrimary
        ? { id: e.pointerId, y: e.clientY, moved: false }
        : null;
  });
  tty.addEventListener("pointermove", (e) => {
    if (drag?.id !== e.pointerId) return;
    const dy = drag.y - e.clientY;
    if (Math.abs(dy) < 12) return;
    drag.moved = true;
    drag.y = e.clientY;
    e.target.dispatchEvent(
      new WheelEvent("wheel", {
        bubbles: true,
        cancelable: true,
        clientX: e.clientX,
        clientY: e.clientY,
        deltaY: dy,
      }),
    );
  });
  tty.addEventListener("pointercancel", () => (drag = null));
  tty.addEventListener("pointerup", (e) => {
    if (drag?.id === e.pointerId && !drag.moved) term.focus();
    drag = null;
  });
}
async function start() {
  if (
    !window.crossOriginIsolated ||
    !window.WebAssembly?.Suspending ||
    !navigator.locks
  )
    return fallback(
      "This browser can’t run Rui",
      "Try a recent desktop browser or install Rui on your computer.",
      true,
    );
  const owner = await new Promise((resolve, reject) =>
    navigator.locks
      .request("rui-homepage-v1", { ifAvailable: true }, (lock) => {
        resolve(!!lock);
        if (lock) return new Promise(() => {});
      })
      .catch(reject),
  );
  if (!owner)
    return fallback(
      "Rui is open in another tab",
      "Switch to that tab, or close it before you try again.",
    );
  bootTimeout = setTimeout(() => {
    fallback(
      "Still opening Rui",
      "The workspace didn’t respond. Please try again.",
    );
  }, 120000);
  const [disk, { createKernel }] = await Promise.all([
    workspace(),
    import("./kernel/web.mjs"),
    mountTerminal(),
    trial.start().catch(() => showState("offline")),
  ]);
  step("Starting Linux in this tab…", 0.22);
  vm = await createKernel({
    worker: true,
    log: () => {},
    memoryMiB: 1024,
    distro: disk.distro,
    disks: disk.disks,
    net: await trial.network(),
    onDiskError: warning,
  });
  vm.onOutput(() => {});
  await disk.restore(run, sync, step);
  await trial.attach(vm, await disk.bridge());
  const session = await run("cat session");
  if (!/^[a-z0-9]{6}$/.test(session))
    throw Error("Invalid introductory session");
  await run("bin/rui host start");
  const inspect = async () =>
    JSON.parse(await run(`bin/rui session inspect --session ${session}`));
  const initial = await inspect();
  if (phase !== "starting") return;
  resize();
  proc = await vm.spawn("/home/user/bin/rui", ["session", "resume", session], {
    cwd: "/home/user/project",
    cols: term.cols,
    rows: term.rows,
    env: { TERM: "xterm-256color" },
  });
  function status(text) {
    if (!diskFault && phase === "ready" && $(".health").textContent !== text)
      $(".health").textContent = text;
  }
  saves = autosave(sync, status, warning, inspect, initial);
  document.addEventListener("visibilitychange", () => {
    if (document.hidden) saves.flush();
  });
  window.addEventListener("pagehide", saves.flush);
  proc.output
    .pipeTo(
      new WritableStream({
        write(bytes) {
          term.write(bytes, () => {
            if (phase !== "starting") return;
            const screen = term.buffer.active;
            const painted = Array.from({ length: term.rows }, (_, i) =>
              screen.getLine(i + screen.viewportY)?.translateToString(true),
            ).filter(Boolean);
            if (painted.length >= 2) {
              clearTimeout(bootTimeout);
              phase = "ready";
              root.classList.add("live");
              status("Running locally");
              boot.hidden = true;
              if (document.activeElement === document.body && !isPhone)
                term.focus();
            }
          });
        },
        close() {
          fallback("Rui has closed", "Reopen this workspace to continue.");
        },
      }),
    )
    .catch(() =>
      fallback("Terminal disconnected", "Reopen this workspace to continue."),
    );
}
start().catch(() => {
  fallback(
    "Rui couldn’t start",
    "Check your connection and browser storage, then try again.",
  );
});
