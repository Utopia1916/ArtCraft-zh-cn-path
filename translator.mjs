import fs from "node:fs/promises";
import process from "node:process";
import { parseArgs } from "node:util";
import { setTimeout as sleep } from "node:timers/promises";

const origins = new Set(["http://tauri.localhost", "https://tauri.localhost"]);
const requestTimeout = 2500;

function integer(value, name, max) {
  const number = Number(value);
  if (!/^\d+$/.test(value ?? "") || !Number.isSafeInteger(number) || number < 1 || number > max) {
    throw new Error(`Invalid ${name}: ${value ?? "(missing)"}`);
  }
  return number;
}

function isArtCraftPage(target) {
  return target?.type === "page" && target.title === "ArtCraft" &&
    URL.canParse(target.url) && origins.has(new URL(target.url).origin);
}

async function findTarget(port) {
  const host = `127.0.0.1:${port}`;
  const response = await fetch(`http://${host}/json/list`, {
    signal: AbortSignal.timeout(requestTimeout),
    redirect: "error",
  });
  if (!response.ok) throw new Error(`WebView2 target list returned HTTP ${response.status}`);
  const targets = await response.json();
  if (!Array.isArray(targets)) throw new Error("Invalid WebView2 target list");
  const target = targets.find(isArtCraftPage);
  if (!target) throw new Error("ArtCraft local page not found");
  const address = new URL(target.webSocketDebuggerUrl);
  if (address.protocol !== "ws:" || address.host !== host || address.username ||
      address.password || address.search || address.hash || !/^\/devtools\/page\/[A-Za-z0-9_-]+$/.test(address.pathname)) {
    throw new Error("ArtCraft WebView2 returned an invalid local WebSocket address");
  }
  return address.href;
}

function openSession(address) {
  const socket = new WebSocket(address);
  const requests = new Map();
  let nextId = 0;
  let closed = false;
  let failOpen;
  const opened = new Promise((resolve, reject) => {
    const timer = setTimeout(() => disconnect(new Error("WebView2 connection timed out")), requestTimeout);
    failOpen = (error) => {
      clearTimeout(timer);
      reject(error);
    };
    socket.addEventListener("open", () => {
      clearTimeout(timer);
      resolve();
    }, { once: true });
  });

  function disconnect(error = new Error("WebView2 connection closed")) {
    if (closed) return;
    closed = true;
    failOpen(error);
    for (const request of requests.values()) {
      clearTimeout(request.timer);
      request.reject(error);
    }
    requests.clear();
    socket.close();
  }

  socket.addEventListener("error", () => disconnect(new Error("WebView2 WebSocket failed")));
  socket.addEventListener("close", () => disconnect());
  socket.addEventListener("message", (event) => {
    let message;
    try {
      message = JSON.parse(event.data);
    } catch {
      disconnect(new Error("Invalid message from WebView2"));
      return;
    }
    const request = requests.get(message?.id);
    if (!request) return;
    requests.delete(message.id);
    clearTimeout(request.timer);
    if (message.error) request.reject(new Error(message.error.message));
    else request.resolve(message.result);
  });

  async function evaluate(expression) {
    await opened;
    if (closed) throw new Error("WebView2 connection closed");
    const id = ++nextId;
    const result = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => disconnect(new Error("WebView2 evaluation timed out")), requestTimeout);
      requests.set(id, { resolve, reject, timer });
      try {
        socket.send(JSON.stringify({ id, method: "Runtime.evaluate", params: { expression, returnByValue: true } }));
      } catch (error) {
        disconnect(error);
      }
    });
    if (result?.exceptionDetails) {
      throw new Error(result.exceptionDetails.exception?.description ?? result.exceptionDetails.text);
    }
    return result?.result?.value;
  }

  return { evaluate, disconnect };
}

async function main() {
  const { values } = parseArgs({ options: {
    port: { type: "string" },
    "parent-pid": { type: "string" },
    "ready-file": { type: "string" },
    "startup-timeout": { type: "string", default: "30" },
  } });
  const port = integer(values.port, "--port", 65535);
  const parentPid = values["parent-pid"] && integer(values["parent-pid"], "--parent-pid", 0x7fffffff);
  const startupTime = integer(values["startup-timeout"], "--startup-timeout", 600) * 1000;
  const source = await fs.readFile(new URL("./zh-cn.js", import.meta.url), "utf8");
  const isLocalDocument = `${JSON.stringify([...origins])}.includes(location.origin) && window === top && Boolean(document.body) && document.readyState !== "loading"`;
  const statusExpression = `${isLocalDocument} ? Number(window.__ARTCRAFT_ZH_CN__ === true) : -1`;
  const applyExpression = `(() => {
    if (!(${isLocalDocument})) return false;
    ${source}\n    return window.__ARTCRAFT_ZH_CN__ === true;
  })()`;

  let session;
  let stopping = false;
  function stop() {
    stopping = true;
    session?.disconnect();
  }
  process.once("SIGINT", stop);
  process.once("SIGTERM", stop);

  let ready = false;
  let lastError = "ArtCraft page is still loading";
  let deadline = performance.now() + startupTime;
  try {
    while (!stopping) {
      if (parentPid) {
        try { process.kill(parentPid, 0); }
        catch (error) { if (error.code === "ESRCH") break; else throw error; }
      }
      let applied = false;
      try {
        session ??= openSession(await findTarget(port));
        const status = await session.evaluate(statusExpression);
        applied = status === 1 || (status === 0 && await session.evaluate(applyExpression));
        if (!applied) lastError = "ArtCraft page is loading or has navigated away";
      } catch (error) {
        session?.disconnect();
        session = undefined;
        lastError = error.message;
      }
      if (stopping) break;
      if (applied) {
        deadline = performance.now() + startupTime;
        if (!ready) {
          if (values["ready-file"]) await fs.writeFile(values["ready-file"], "ready\n", { flag: "wx" });
          ready = true;
          console.log("ARTCRAFT_ZH_READY");
        }
      } else if (performance.now() >= deadline) {
        throw new Error(`ArtCraft localization timed out: ${lastError}`);
      }
      await sleep(ready && applied ? 750 : 350);
    }
  } finally {
    session?.disconnect();
  }
}

main().catch((error) => {
  console.error(`[ArtCraft 中文补丁] ${error.message}`);
  process.exitCode = 1;
});
