; mynet-agent.nsi — Windows 安装向导（E-7）
;
; 产物命名对齐 AGENTS.md §1.5：mynet_agent_{platform}_{arch}_{version}.exe
; 用法（由 scripts/build-nsis.sh 调用，也可手工）：
;   makensis -DVERSION=v1.0.0 -DARCH=amd64 -DSRCDIR=... -DOUTFILE=... mynet-agent.nsi
;
; 安装过程：
;   1. 选目录（默认 C:\Program Files\MyNet）
;   2. 落盘 mynet / mynetd / mynet_tray（WebUI 已 embed 进 mynetd，无 webui.html）
;   3. **服务装配委托 `mynet install`**（SEC_START）：它写 $ProgramData\MyNet\mynetd.env、
;      `sc create mynetd` + start、注册托盘自启、并拉起 WebUI —— 安装器只落文件。
;   4. 加 PATH、写卸载项
;
; ⚠️ 本向导**不自建登记**：旧版用 `schtasks` 计划任务（当时 mynetd 无 SCM 句柄），
;    现 mynetd 已接 golang.org/x/sys/windows/svc，登记统一归 `mynet install`，
;    即合同「系统登记只有一个 owner」。旧计划任务在 `mynet install` 里会被清掉。

!ifndef VERSION
  !define VERSION "v0.0.0-dev"
!endif
!ifndef ARCH
  !define ARCH "amd64"
!endif
; 驱动依赖二进制（随包分发）：仓内 nsis/vendor/wintun/wintun.dll（provenance/SHA 见
; nsis/wintun-provenance.md）。build-nsis.sh 会校验 SHA 并 -D 传入。
!ifndef WINTUN_DLL
  !define WINTUN_DLL "${__FILEDIR__}\vendor\wintun\wintun.dll"
!endif
!ifndef SRCDIR
  !error "SRCDIR 未定义：请传入包含 mynet.exe/mynetd.exe 的目录"
!endif
!ifndef OUTFILE
  !define OUTFILE "mynet_agent_windows_${ARCH}_${VERSION}.exe"
!endif

!ifdef DESKTOP_EXE
  !define PRODUCT_NAME  "MyNet Desktop"
!else
  !define PRODUCT_NAME  "MyNet Lite"
!endif
!define PRODUCT_PUBLISHER "MyNet Club"
!define PRODUCT_DIR     "MyNet"
; SCM 服务名（由 `mynet install` 注册/管理；sc query mynetd 可见）
!define SVC_NAME        "mynetd"
!define UNINST_KEY      "Software\Microsoft\Windows\CurrentVersion\Uninstall\MyNetAgent"

; 本机 API/WebUI 地址，SSOT = mynet_agent/mynet/port_owner.go 的 DefaultLocalAPI。
; mynetd 的 -listen 与「MyNet 面板」快捷方式必须同源，否则装完点开是空页面
; （8711 是 mynet_gateway 的历史端口，181 节点真机踩过）。改端口只改这一处。
!define LOCAL_API       "127.0.0.1:8096"

Unicode true
; 必须管理员：写 Program Files、注册计划任务（SYSTEM）、建 TUN 要提权。
; 详见 docs/INSTALL.md「提权说明」。
RequestExecutionLevel admin

Name "${PRODUCT_NAME} ${VERSION}"
OutFile "${OUTFILE}"
InstallDir "$PROGRAMFILES64\${PRODUCT_DIR}"
InstallDirRegKey HKLM "Software\MyNet" "InstallDir"
BrandingText "${PRODUCT_NAME} ${VERSION}"
Icon "app.ico"
UninstallIcon "app.ico"

Page directory
Page components
Page instfiles
UninstPage uninstConfirm
UninstPage instfiles

Function .onInit
  ; 仅在真正缺少管理员权限时拦截提示（RequestExecutionLevel admin 正常会先弹 UAC）。
  UserInfo::GetAccountType
  Pop $0
  StrCmp $0 "Admin" +3
    MessageBox MB_ICONSTOP "MyNet 安装需要管理员权限，请右键安装程序选择「以管理员身份运行」。"
    Abort
FunctionEnd

; ── 组件 ──────────────────────────────────────────────────────
Section "核心组件（必选）" SEC_CORE
  SectionIn RO

  ; ProgramData：NSIS 没有 $COMMONAPPDATA 常量。
  ; SetShellVarContext all 之后 $APPDATA = C:\ProgramData（机器级）。
  SetShellVarContext all

  ; 覆盖升级前先停旧版受管服务与 $INSTDIR\bin\* 下残余进程（如 mynet_tray/gnb/utcd），
  ; 避免 Windows 锁文件（EXE/DLL/wintun.dll）导致覆写失败或混代。
  ; 按可执行路径过滤，禁止按进程名强杀。
  nsExec::ExecToLog 'sc stop ${SVC_NAME}'
  Pop $0
  nsExec::ExecToLog 'sc stop mynet_gnb'
  Pop $0
  nsExec::ExecToLog 'sc stop utcd'
  Pop $0
  nsExec::ExecToLog 'sc stop utc-edge'
  Pop $0
  Call StopInstalledProcesses
  Sleep 1000

  ; 清理旧版 driver\gnb\bin 遗留（D4-E 后 gnb 与 wintun.dll 统一落 $INSTDIR\bin）
  Delete "$INSTDIR\driver\gnb\bin\wintun.dll"
  Delete "$INSTDIR\driver\gnb\bin\gnb.exe"
  Delete "$INSTDIR\driver\gnb\bin\gnb_ctl.exe"
  Delete "$INSTDIR\driver\gnb\bin\gnb_crypto.exe"
  Delete "$INSTDIR\driver\gnb\bin\gnb_es.exe"
  RMDir  "$INSTDIR\driver\gnb\bin"
  RMDir  "$INSTDIR\driver\gnb"
  RMDir  "$INSTDIR\driver"

  SetOutPath "$INSTDIR\bin"
!ifndef V2_PACKAGES_DIR
  File "${SRCDIR}\mynet.exe"
  File "${SRCDIR}\mynetd.exe"
!endif
  ; D4-E 标准位：wintun.dll 统一落 $INSTDIR\bin（同目录满足 wintun.dll 加载）
  File "${WINTUN_DLL}"
!ifndef V2_PACKAGES_DIR
!ifdef GNB_DIR
  File "${GNB_DIR}\gnb.exe"
  File /nonfatal "${GNB_DIR}\gnb_ctl.exe"
  File /nonfatal "${GNB_DIR}\gnb_crypto.exe"
  File /nonfatal "${GNB_DIR}\gnb_es.exe"
!endif
!endif
!ifdef UTC_DIR
  File "${UTC_DIR}\utcd.exe"
!endif
!ifdef DESKTOP_EXE
  ; 完整桌面版与 Lite 托盘互斥：移除旧 Lite 托盘及自启项，防止双托盘
  Delete "$INSTDIR\bin\mynet_tray.exe"
  Delete "$SMPROGRAMS\MyNet\MyNet 面板.lnk"
  Delete "$SMPROGRAMS\MyNet\MyNet 托盘.lnk"
  nsExec::ExecToLog 'reg delete "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run" /v MyNetTray /f'
  Pop $0
  File "/oname=mynet-desktop.exe" "${DESKTOP_EXE}"
!else
  ; Lite 托盘版与完整桌面版互斥：移除旧 Desktop 客户端及快捷方式
  Delete "$INSTDIR\bin\mynet-desktop.exe"
  Delete "$SMPROGRAMS\MyNet\MyNet Desktop.lnk"
  Delete "$DESKTOP\MyNet Desktop.lnk"
  File /nonfatal "${SRCDIR}\mynet_tray.exe"
!endif

  ; 来源记录（DC-3）：SOURCES.txt 随包落 $INSTDIR，装完可核对多仓 SHA。
  SetOutPath "$INSTDIR"
  File "${SRCDIR}\SOURCES.txt"

  ; 离线知识库基线与全组件版本映射清单随包落 $INSTDIR\share
  SetOutPath "$INSTDIR\share"
!ifdef TIPS_KB_FILE
  File "/oname=tips-kb.json" "${TIPS_KB_FILE}"
!endif
!ifdef RELEASE_MANIFEST_FILE
  File "/oname=release-manifest.json" "${RELEASE_MANIFEST_FILE}"
!endif
!ifdef RELEASE_MANIFEST_SIG
  File "/oname=release-manifest.json.sig" "${RELEASE_MANIFEST_SIG}"
!endif

  ; MYNET_HOME 默认放 ProgramData（可写，服务/用户都能落状态）
  CreateDirectory "$APPDATA\MyNet\conf"
  CreateDirectory "$APPDATA\MyNet\conf\local"
  CreateDirectory "$APPDATA\MyNet\var"
  CreateDirectory "$INSTDIR\etc"
  ; PU20：加固 ProgramData\MyNet ACL（仅 SYSTEM 与 Administrators 完全控制，防普通用户篡改受管载荷）
  nsExec::ExecToLog 'icacls "$APPDATA\MyNet" /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F"'
  Pop $0
!ifdef REQUIRE_V2
  !ifndef UPDATER_EXE
    !error "REQUIRE_V2=1 时必须定义 UPDATER_EXE"
  !endif
  !ifndef V2_PACKAGES_DIR
    !error "REQUIRE_V2=1 时必须定义 V2_PACKAGES_DIR"
  !endif
!endif
!ifndef V2_PACKAGES_DIR
!ifdef UPDATER_EXE
  SetOutPath "$INSTDIR\bin"
  File "/oname=mynet-updater.exe" "${UPDATER_EXE}"
!endif
!endif
!ifdef V2_PACKAGES_DIR
  SetOutPath "$INSTDIR\share\v2-packages"
  File /r "${V2_PACKAGES_DIR}\*.*"
  ; 无重复二进制：从签名 v2 小包就地解出 mynet-updater.exe 引导 native-apply，用完即删
  RMDir /r "$PLUGINSDIR\mynet-upd"
  CreateDirectory "$PLUGINSDIR\mynet-upd"
  nsExec::ExecToLog 'powershell -NoProfile -Command "Expand-Archive -Force -Path \"$INSTDIR\share\v2-packages\mynet-updater.zip\" -DestinationPath \"$PLUGINSDIR\mynet-upd\""'
  Pop $0
  StrCmp $0 "0" +4
    SetErrorLevel 2
    MessageBox MB_ICONSTOP "解压 mynet-updater 引导包失败（退出码 $0）。" /SD IDOK
    Abort
  ; 调用独立 mynet-updater native-apply 激活受保护代际（保留兼容较新小包，拒绝非法降级）
  !ifdef DESKTOP_EXE
    nsExec::ExecToLog '"$PLUGINSDIR\mynet-upd\bin\mynet-updater.exe" native-apply --from-dir "$INSTDIR\share\v2-packages" --root "$APPDATA\MyNet" --edition mynet --native-version "${VERSION}"'
  !else
    nsExec::ExecToLog '"$PLUGINSDIR\mynet-upd\bin\mynet-updater.exe" native-apply --from-dir "$INSTDIR\share\v2-packages" --root "$APPDATA\MyNet" --edition mynet-lite --native-version "${VERSION}"'
  !endif
  Pop $0
  RMDir /r "$PLUGINSDIR\mynet-upd"
  StrCmp $0 "0" +4
    SetErrorLevel 2
    MessageBox MB_ICONSTOP "MyNet v2 组件校验或防降级检查失败（退出码 $0），请检查服务状态。" /SD IDOK
    Abort
!endif
!ifdef TIPS_KB_FILE
  ; 首次安装与升级立即可用的离线 tips-kb 基线
  CopyFiles /SILENT "$INSTDIR\share\tips-kb.json" "$APPDATA\MyNet\conf\local\tips_kb.json"
!endif

  ; 启动包装与服务登记**都不在本节**：SCM 服务由 `mynet install` 注册（见 SEC_START）。
  ; 旧版曾写 mynetd-start.cmd + `schtasks` 计划任务（自建登记），已撤。
  ; 卸载注册表
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  WriteRegStr HKLM "${UNINST_KEY}" "DisplayName"     "${PRODUCT_NAME}"
  WriteRegStr HKLM "${UNINST_KEY}" "DisplayVersion"  "${VERSION}"
  WriteRegStr HKLM "${UNINST_KEY}" "Publisher"       "${PRODUCT_PUBLISHER}"
  WriteRegStr HKLM "${UNINST_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKLM "${UNINST_KEY}" "UninstallString" "$INSTDIR\Uninstall.exe"
  WriteRegStr HKLM "${UNINST_KEY}" "DisplayIcon"     "$INSTDIR\bin\mynet.exe"
  WriteRegDWORD HKLM "${UNINST_KEY}" "NoModify" 1
  WriteRegDWORD HKLM "${UNINST_KEY}" "NoRepair" 1
  WriteRegStr HKLM "Software\MyNet" "InstallDir" "$INSTDIR"

  ; PATH（机器级，用户新开的终端才看得到）。不依赖 EnVar 插件：
  ; 直接读写 HKLM\...\Session Manager\Environment\Path，makensis 开箱能用。
  Call AddToPath

  ; 开始菜单与桌面快捷方式
  CreateDirectory "$SMPROGRAMS\MyNet"
!ifdef DESKTOP_EXE
  CreateShortCut "$SMPROGRAMS\MyNet\MyNet Desktop.lnk" "$INSTDIR\bin\mynet-desktop.exe"
  CreateShortCut "$DESKTOP\MyNet Desktop.lnk" "$INSTDIR\bin\mynet-desktop.exe"
!else
  CreateShortCut "$SMPROGRAMS\MyNet\MyNet 面板.lnk" "http://${LOCAL_API}/"
  IfFileExists "$INSTDIR\bin\mynet_tray.exe" 0 +2
    CreateShortCut "$SMPROGRAMS\MyNet\MyNet 托盘.lnk" "$INSTDIR\bin\mynet_tray.exe"
!endif
SectionEnd

Section /o "配置网关地址" SEC_GW
  ; 默认网关 gw.mynet.club（约定 2026-09-26）。静默安装用 /GATEWAYS=… 覆盖。
  !ifdef GATEWAYS
    FileOpen $0 "$INSTDIR\etc\gateways.txt" w
    FileWrite $0 "${GATEWAYS}"
    FileClose $0
  !else
    FileOpen $0 "$INSTDIR\etc\gateways.txt" w
    FileWrite $0 "wss://gw.mynet.club"
    FileClose $0
    MessageBox MB_ICONINFORMATION "默认网关已写入 wss://gw.mynet.club。$\r$\n如需修改请编辑 $\r$\n$INSTDIR\etc\gateways.txt$\r$\n然后以管理员执行：mynet install --gateways <新网关>$\r$\n（service.ps1 已废弃；服务启停用 `mynet service start|stop|status`）"
  !endif
SectionEnd

Section "立即启动" SEC_START
  ; 服务装配**全部委托 `mynet install`**：写 env、sc create mynetd + start、
  ; 托盘登录自启、拉起 WebUI。安装器只落文件 —— 合同「系统登记只有一个 owner」的落点。
  SetShellVarContext all
  StrCpy $1 "wss://gw.mynet.club/v1/node/connect"
  !ifdef GATEWAYS
    StrCpy $1 "${GATEWAYS}"
  !else
    IfFileExists "$INSTDIR\etc\gateways.txt" 0 gw_default
      FileOpen $2 "$INSTDIR\etc\gateways.txt" r
      FileRead $2 $1
      FileClose $2
    gw_default:
  !endif
  ; PU20：v2 代际激活后通过 $APPDATA\MyNet\current（NTFS 目录联接）注册 Windows SCM，
  ; 确保 SCM 真正拉起 active 代际进程并在回滚时跟随切换。
  IfFileExists "$APPDATA\MyNet\current\bin\mynet.exe" 0 install_flat
    nsExec::ExecToLog '"$APPDATA\MyNet\current\bin\mynet.exe" install --gateways "$1" --prefix "$APPDATA\MyNet\current" --home "$APPDATA\MyNet"'
    Pop $0
    Goto install_done
  install_flat:
    nsExec::ExecToLog '"$INSTDIR\bin\mynet.exe" install --gateways "$1" --prefix "$INSTDIR" --home "$APPDATA\MyNet"'
    Pop $0
  install_done:
  StrCmp $0 "0" +4
    SetErrorLevel 3
    MessageBox MB_ICONSTOP "MyNet 服务安装失败（退出码 $0）。" /SD IDOK
    Abort
!ifdef DESKTOP_EXE
  IfSilent +2
  Exec '"$INSTDIR\bin\mynet-desktop.exe"'
!endif
SectionEnd

; ── 卸载 ──────────────────────────────────────────────────────
Section "Uninstall"
  SetShellVarContext all
  ; 停服务/清登记委托 `mynet uninstall`（sc stop/delete mynetd + 删托盘自启键 + 删 env）；
  ; --keep-bin：二进制在 $INSTDIR\bin 由本卸载器删，不劳 CLI 去 $home\bin 找。
  ; 下面那条 PowerShell 只兜「服务已停但进程还占着文件」的残余，且**按可执行路径过滤**
  ; —— 不用 taskkill /im（红线：禁止按名字杀进程，同名 mynetd 可能来自别的实例）。
  nsExec::ExecToLog '"$INSTDIR\bin\mynet.exe" uninstall --home "$APPDATA\MyNet" --keep-bin'
  Pop $0
  Call un.StopInstalledProcesses

  Delete "$INSTDIR\bin\mynet.exe"
  Delete "$INSTDIR\bin\mynetd.exe"
  Delete "$INSTDIR\bin\mynet-updater.exe"
  Delete "$INSTDIR\bin\mynet_tray.exe"
  Delete "$INSTDIR\bin\mynet-desktop.exe"
  Delete "$INSTDIR\bin\wintun.dll"
  Delete "$INSTDIR\bin\gnb.exe"
  Delete "$INSTDIR\bin\gnb_ctl.exe"
  Delete "$INSTDIR\bin\gnb_crypto.exe"
  Delete "$INSTDIR\bin\gnb_es.exe"
  Delete "$INSTDIR\bin\webui.html"   ; 旧版落盘件，卸载清遗留（G1-c 后产物不再带）
  Delete "$INSTDIR\SOURCES.txt"      ; 来源记录（DC-3）
  Delete "$INSTDIR\share\tips-kb.json"
  Delete "$INSTDIR\share\release-manifest.json"
  Delete "$INSTDIR\share\release-manifest.json.sig"
  RMDir /r "$INSTDIR\share\v2-packages"
  RMDir  "$INSTDIR\share"
  Delete "$INSTDIR\driver\gnb\bin\wintun.dll"
  Delete "$INSTDIR\driver\gnb\bin\gnb.exe"
  Delete "$INSTDIR\driver\gnb\bin\gnb_ctl.exe"
  Delete "$INSTDIR\driver\gnb\bin\gnb_crypto.exe"
  Delete "$INSTDIR\driver\gnb\bin\gnb_es.exe"
  RMDir  "$INSTDIR\driver\gnb\bin"
  RMDir  "$INSTDIR\driver\gnb"
  RMDir  "$INSTDIR\driver"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir  "$INSTDIR\bin"
  RMDir  "$INSTDIR\etc"
  RMDir  "$INSTDIR"
  Delete "$SMPROGRAMS\MyNet\MyNet Desktop.lnk"
  Delete "$DESKTOP\MyNet Desktop.lnk"
  Delete "$SMPROGRAMS\MyNet\MyNet 面板.lnk"
  Delete "$SMPROGRAMS\MyNet\MyNet 托盘.lnk"
  RMDir  "$SMPROGRAMS\MyNet"

  ; 状态目录**故意不删**——节点身份与密钥在 ProgramData\MyNet，
  ; 误删等于丢节点身份。要清干净请手工删该目录。
  DeleteRegKey HKLM "${UNINST_KEY}"
  DeleteRegKey HKLM "Software\MyNet"

  Call un.RemoveFromPath

  MessageBox MB_ICONINFORMATION "已卸载。$\r$\n节点数据保留在 $APPDATA\MyNet（如需彻底清除请手工删除）。"
SectionEnd

; ── 停安装目录下残余进程（按可执行路径过滤） ──────────────────
Function StopInstalledProcesses
  FileOpen $0 "$TEMP\mynet-stop-procs.ps1" w
  FileWrite $0 '$$p1 = "$INSTDIR\bin\*"$\r$\n'
  FileWrite $0 '$$p2 = "$APPDATA\MyNet\generations\*"$\r$\n'
  FileWrite $0 '$$p3 = "$APPDATA\MyNet\current\*"$\r$\n'
  FileWrite $0 'Get-CimInstance Win32_Process | Where-Object { $$_.ExecutablePath -like $$p1 -or $$_.ExecutablePath -like $$p2 -or $$_.ExecutablePath -like $$p3 } | ForEach-Object { Stop-Process -Id $$_.ProcessId -Force -ErrorAction SilentlyContinue }$\r$\n'
  FileClose $0
  nsExec::ExecToLog 'powershell -NoProfile -ExecutionPolicy Bypass -File "$TEMP\mynet-stop-procs.ps1"'
  Pop $0
  Delete "$TEMP\mynet-stop-procs.ps1"
FunctionEnd

Function un.StopInstalledProcesses
  FileOpen $0 "$TEMP\mynet-stop-procs.ps1" w
  FileWrite $0 '$$p1 = "$INSTDIR\bin\*"$\r$\n'
  FileWrite $0 '$$p2 = "$APPDATA\MyNet\generations\*"$\r$\n'
  FileWrite $0 '$$p3 = "$APPDATA\MyNet\current\*"$\r$\n'
  FileWrite $0 'Get-CimInstance Win32_Process | Where-Object { $$_.ExecutablePath -like $$p1 -or $$_.ExecutablePath -like $$p2 -or $$_.ExecutablePath -like $$p3 } | ForEach-Object { Stop-Process -Id $$_.ProcessId -Force -ErrorAction SilentlyContinue }$\r$\n'
  FileClose $0
  nsExec::ExecToLog 'powershell -NoProfile -ExecutionPolicy Bypass -File "$TEMP\mynet-stop-procs.ps1"'
  Pop $0
  Delete "$TEMP\mynet-stop-procs.ps1"
FunctionEnd

; ── PATH 增删 ────────────────────────────────────────────────
; 为什么写临时 .ps1 再跑：nsExec 的命令行里 PowerShell 的 $ 会被
; NSIS 当变量吃掉（实测 19 条 warning，PATH 改了个寂寞）。
; 落盘后再执行，$ 一律安全。不用 setx：它有 1024 上限会截断 PATH。

Function AddToPath
  FileOpen $0 "$TEMP\mynet-path-add.ps1" w
  ; $$ → 字面 $（给 PowerShell）；$INSTDIR / $APPDATA / $\r$\n 仍由 NSIS 展开
  ; 让 ProgramData\MyNet\bin（含 active generation 转发 shim *.cmd）排在 Program Files\MyNet\bin 前面，
  ; 避免直接敲 mynet 时命中底层旧静态 mynet.exe。
  FileWrite $0 '$$shim = "$APPDATA\MyNet\bin"$\r$\n'
  FileWrite $0 '$$b = "$INSTDIR\bin"$\r$\n'
  FileWrite $0 '$$parts = @(([Environment]::GetEnvironmentVariable("Path","Machine") -split ";") | Where-Object { $$_ -and $$_ -ne $$shim -and $$_ -ne $$b })$\r$\n'
  FileWrite $0 '$$n = (@($$shim, $$b) + $$parts) -join ";"$\r$\n'
  FileWrite $0 '[Environment]::SetEnvironmentVariable("Path", $$n, "Machine")$\r$\n'
  FileClose $0
  nsExec::ExecToLog 'powershell -NoProfile -ExecutionPolicy Bypass -File "$TEMP\mynet-path-add.ps1"'
  Pop $0
  Delete "$TEMP\mynet-path-add.ps1"
FunctionEnd

Function un.RemoveFromPath
  FileOpen $0 "$TEMP\mynet-path-del.ps1" w
  FileWrite $0 '$$shim = "$APPDATA\MyNet\bin"$\r$\n'
  FileWrite $0 '$$b = "$INSTDIR\bin"$\r$\n'
  FileWrite $0 '$$n = (([Environment]::GetEnvironmentVariable("Path","Machine") -split ";") | Where-Object { $$_ -and $$_ -ne $$shim -and $$_ -ne $$b }) -join ";"$\r$\n'
  FileWrite $0 '[Environment]::SetEnvironmentVariable("Path", $$n, "Machine")$\r$\n'
  FileClose $0
  nsExec::ExecToLog 'powershell -NoProfile -ExecutionPolicy Bypass -File "$TEMP\mynet-path-del.ps1"'
  Pop $0
  Delete "$TEMP\mynet-path-del.ps1"
FunctionEnd
