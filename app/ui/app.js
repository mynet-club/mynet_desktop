(function () {
  const statusBox = document.getElementById("statusBox");
  const apiTarget = document.getElementById("apiTarget");
  const diagTips = document.getElementById("diagTips");
  const actions = document.getElementById("actions");
  const retryBtn = document.getElementById("retryBtn");
  const browserBtn = document.getElementById("browserBtn");
  const subtitle = document.querySelector(".subtitle");

  const AUTO_RETRY_MS = 5000;
  let retryTimer = null;
  let probing = false;

  function getInvoke() {
    if (
      window.__TAURI__ &&
      window.__TAURI__.core &&
      typeof window.__TAURI__.core.invoke === "function"
    ) {
      return window.__TAURI__.core.invoke;
    }
    return null;
  }

  function clearAutoRetry() {
    if (retryTimer !== null) {
      clearTimeout(retryTimer);
      retryTimer = null;
    }
  }

  function scheduleAutoRetry() {
    clearAutoRetry();
    retryTimer = setTimeout(function () {
      runProbe(true);
    }, AUTO_RETRY_MS);
  }

  function setProbingState(isAuto) {
    if (!isAuto) {
      subtitle.textContent = "正在连接本机 MyNet 服务…";
      statusBox.className = "status-box";
      statusBox.textContent = "正在探测本机 API，请稍候…";
    }
    retryBtn.disabled = true;
  }

  function showDiag(kind, titleText, detailText, guiUrl) {
    subtitle.textContent = titleText;
    statusBox.className = "status-box " + kind;
    statusBox.textContent = detailText + "（每 5 秒自动重试）";
    if (guiUrl) {
      apiTarget.textContent = guiUrl;
    }
    diagTips.classList.remove("hidden");
    actions.classList.remove("hidden");
    retryBtn.disabled = false;
  }

  async function runProbe(isAuto) {
    if (probing) return;
    const invoke = getInvoke();
    if (!invoke) {
      showDiag(
        "error",
        "桌面桥接未就绪",
        "未检测到 Tauri IPC 接口，请在 MyNet Desktop 客户端内打开本页面。",
        null
      );
      return;
    }

    probing = true;
    clearAutoRetry();
    setProbingState(Boolean(isAuto));

    try {
      const res = await invoke("probe_local_api");
      if (res && res.gui_url) {
        apiTarget.textContent = res.gui_url;
      }
      if (res && res.ready && res.gui_url) {
        subtitle.textContent = "本机服务已就绪，正在进入主面板…";
        statusBox.className = "status-box";
        statusBox.textContent =
          (res.summary || "本机服务在线") + "，正在跳转到同源控制台…";
        window.location.replace(res.gui_url);
        return;
      }

      const isInvalid = res && res.kind === "invalid_response";
      showDiag(
        isInvalid ? "warn" : "error",
        isInvalid ? "本机服务响应异常" : "本机服务未启动",
        (res && res.summary) ||
          "无法连接到本机 8096 API，请确认 mynetd 服务正在运行。",
        res && res.gui_url
      );
      scheduleAutoRetry();
    } catch (err) {
      showDiag(
        "error",
        "探测本机服务失败",
        "调用探活命令失败：" + String(err),
        null
      );
      scheduleAutoRetry();
    } finally {
      probing = false;
    }
  }

  retryBtn.addEventListener("click", function () {
    runProbe(false);
  });

  browserBtn.addEventListener("click", async function () {
    const invoke = getInvoke();
    if (!invoke) return;
    try {
      await invoke("open_in_browser", { path: "/gui/" });
    } catch (err) {
      statusBox.className = "status-box error";
      statusBox.textContent = "打开浏览器失败：" + String(err);
    }
  });

  runProbe(false);
})();
