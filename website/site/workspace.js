const pinKey = "rui.workspace.v1";
const archives = ["rui.tar.gz", "source.tgz", "seed.tgz"];

export async function workspace() {
  const pin = localStorage.getItem(pinKey);
  let config;
  if (pin !== null) {
    config = JSON.parse(pin);
  } else {
    const response = await fetch("/release.json", { cache: "no-store" });
    if (!response.ok) throw Error("Release unavailable");
    config = {
      release: await response.json(),
      backend: navigator.storage?.getDirectory ? "opfs" : "idb",
      installed: false,
    };
  }
  const { release, backend } = config;
  const { version, base, sha256 } = release;
  if (
    typeof version !== "string" ||
    !/^\d+\.\d+\.\d+$/.test(version) ||
    base !== `/assets/${version}/` ||
    !["opfs", "idb"].includes(backend) ||
    typeof config.installed !== "boolean" ||
    ![...archives, "bridge"].every((name) =>
      /^[0-9a-f]{64}$/.test(sha256[name]),
    )
  )
    throw Error("Invalid release or workspace metadata");

  async function asset(name) {
    const response = await fetch(base + name, { cache: "no-cache" });
    if (!response.ok) throw Error(`Failed to load ${name}`);
    const bytes = new Uint8Array(await response.arrayBuffer());
    const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
    const hex = Array.from(digest, (n) => n.toString(16).padStart(2, "0")).join(
      "",
    );
    if (hex !== sha256[name]) throw Error(`Checksum mismatch for ${name}`);
    return bytes;
  }
  return {
    distro: base + "debian.erofs",
    disks: [
      { kind: "data", name: "rui-workspace", template: "bundled", backend },
    ],
    bridge: () => asset("bridge"),
    async restore(run, sync, step) {
      if (!/upper=data/.test(await run("cat /run/kw-base")))
        throw Error("Persistent disk unavailable");
      const marker = await run(
        "if test -e ready; then cat ready; else echo missing/; fi",
      );
      if (marker !== version) {
        if (marker !== "missing/" || config.installed)
          throw Error("Workspace release mismatch");
        step("Unpacking Rui and its source…", 0.45);
        const [bin, src, seed] = await Promise.all(archives.map(asset));
        localStorage.setItem(pinKey, JSON.stringify(config));
        await run("mkdir -p project; tar xzf - --strip-components=1", bin);
        await run("tar xzf - -C project", src);
        await run("umask 077; tar xzf -; ./bin/rui store check", seed);
        await sync();
        await run(
          "cat >ready.tmp && mv ready.tmp ready",
          new TextEncoder().encode(version),
        );
        await sync();
      }
      if (!config.installed) {
        config.installed = true;
        localStorage.setItem(pinKey, JSON.stringify(config));
      }
      step(
        marker === version
          ? "Restoring your workspace…"
          : "Opening your first conversation…",
        0.84,
      );
    },
  };
}

export function autosave(sync, status, warning, inspect, initial) {
  let pending,
    stopped = false,
    failed = false;
  let pollTimer,
    submission = 0;
  let lastTurn = initial.recent_messages[0]?.turn;

  // A flush that started before a turn ended cannot confirm that turn.
  function flush() {
    if (failed) return Promise.resolve(false);
    pending = Promise.resolve(pending).then(async () => {
      if (failed) return false;
      try {
        await sync();
        return true;
      } catch {
        failed = true;
        warning();
        return false;
      }
    });
    return pending;
  }
  // Includes local settings, other sessions and long-running tools.
  const interval = setInterval(() => {
    if (!failed && !document.hidden) flush();
  }, 10000);

  function submitted() {
    const id = ++submission;
    clearTimeout(pollTimer);
    status("Running locally");
    let idleChecks = 0;
    async function check() {
      if (stopped || failed || id !== submission) return;
      let report;
      try {
        report = await inspect();
      } catch {
        // A session may have been archived or removed from the terminal.
        await flush();
        return;
      }
      if (stopped || id !== submission) return;
      const message = report.recent_messages[0];
      const idle =
        ["finished", "idle", "failed", "stopped"].includes(
          report.work.state.kind,
        ) && report.pending_messages === "0";
      if (
        idle &&
        message?.turn &&
        message.turn !== lastTurn &&
        (["completed", "failed", "stopped"].includes(message.outcome) ||
          message.outcome?.startsWith("provider_"))
      ) {
        status("Saving…");
        if ((await flush()) && !stopped && id === submission) {
          lastTurn = message.turn;
          status("Saved locally");
        }
        return;
      }
      // Enter also navigates menus without submitting a message.
      if (idle && ++idleChecks >= 3) {
        await flush();
        return;
      }
      pollTimer = setTimeout(check, 1000);
    }
    pollTimer = setTimeout(check, 600);
  }
  return {
    submitted,
    flush,
    stop() {
      stopped = true;
      clearInterval(interval);
      clearTimeout(pollTimer);
      flush();
    },
  };
}
