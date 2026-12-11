(function () {
  const statusBox = document.getElementById("statusBox");
  const apiTarget = document.getElementById("apiTarget");
  const diagTips = document.getElementById("diagTips");
  const actions = document.getElementById("actions");
  const startServiceBtn = document.getElementById("startServiceBtn");
  const retryBtn = document.getElementById("retryBtn");
  const browserBtn = document.getElementById("browserBtn");
  const subtitle = document.querySelector(".subtitle");

  const AUTO_RETRY_MS = 5000;
  let retryTimer = null;
  let probing = false;
  let startingService = false;
  let autoStartAttempted = false;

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

  function setBusyButtons(busy) {
    retryBtn.disabled = busy;
    if (startServiceBtn) startServiceBtn.disabled = busy;
  }

  function setProbingState(isAuto) {
    if (!isAuto) {
      subtitle.textContent = "正在连接本机 MyNet 服务…";
      statusBox.className = "status-box";
      statusBox.textContent = "正在探测本机 API，请稍候…";
    }
    setBusyButtons(true);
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
    setBusyButtons(false);
  }

  async function tryStartLocalService(isAuto) {
    if (startingService) return;
    const invoke = getInvoke();
    if (!invoke) return;

    startingService = true;
    clearAutoRetry();
    setBusyButtons(true);
    subtitle.textContent = isAuto
      ? "检测到本机服务未运行，正在自动启动 mynetd…"
      : "正在启动本机 mynetd 服务…";
    statusBox.className = "status-box warn";
    statusBox.textContent =
      "正在通过系统服务管理器拉起 mynetd（如弹出系统授权框请确认）…";

    try {
      const res = await invoke("start_local_service");
      if (res && res.gui_url) {
        apiTarget.textContent = res.gui_url;
      }
      if (res && res.ready && res.gui_url) {
        subtitle.textContent = "本机服务已启动，正在进入主面板…";
        statusBox.className = "status-box";
        statusBox.textContent =
          (res.summary || "本机服务在线") + "，正在跳转到主面板…";
        window.location.replace(res.gui_url);
        return;
      }
      showDiag(
        "warn",
        "本机服务正在初始化",
        (res && res.summary) || "mynetd 已拉起但尚未就绪，稍后会自动重试。",
        res && res.gui_url
      );
      scheduleAutoRetry();
    } catch (err) {
      showDiag(
        "error",
        "启动本机服务未完成",
        String(err),
        apiTarget.textContent && apiTarget.textContent !== "检测中…"
          ? apiTarget.textContent
          : null
      );
      scheduleAutoRetry();
    } finally {
      startingService = false;
    }
  }

  async function runProbe(isAuto) {
    if (probing || startingService) return;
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
          (res.summary || "本机服务在线") + "，正在跳转到主面板…";
        window.location.replace(res.gui_url);
        return;
      }

      // 首次冷启动检测到服务未运行时，自动联动拉起 mynetd（只自动尝试一次，避免反复弹授权框）
      if (res && res.kind === "service_down" && !autoStartAttempted) {
        autoStartAttempted = true;
        probing = false;
        await tryStartLocalService(true);
        return;
      }

      const isInvalid = res && res.kind === "invalid_response";
      showDiag(
        isInvalid ? "warn" : "error",
        isInvalid ? "本机服务响应异常" : "本机服务未启动",
        (res && res.summary) ||
          "无法连接到本机 8096 API，请点击「启动本机服务」拉起 mynetd。",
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

  if (startServiceBtn) {
    startServiceBtn.addEventListener("click", function () {
      tryStartLocalService(false);
    });
  }

  retryBtn.addEventListener("click", function () {
    runProbe(false);
  });

  browserBtn.addEventListener("click", async function () {
    const invoke = getInvoke();
    if (!invoke) return;
    try {
      await invoke("open_in_browser", { path: "/gui/lite" });
    } catch (err) {
      statusBox.className = "status-box error";
      statusBox.textContent = "打开浏览器失败：" + String(err);
    }
  });

  runProbe(false);
})();
