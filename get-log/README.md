# 日志抓取面板（Get-Log）

在 Windows 上用 PowerShell + WinForms 实现的可视化日志抓取面板：通过 SSH 对多台服务器同时执行 `tail -F`，把日志实时落到本地目录，替代 nyaterm 里手工 `tail -f` 再复制的流程。

## 运行环境

- Windows 10/11
- PowerShell 5.1（系统自带）
- OpenSSH 客户端（`ssh.exe`，抓包还需要 `scp.exe`）；**需 8.4 及以上**，密码登录依赖 `SSH_ASKPASS_REQUIRE=force`，Win10 1809 自带的 7.7p1 会卡在密码输入
- 仅在 PowerShell 5.1 验证；PowerShell 7 未验证（WinForms 行为不同，建议用 5.1）

## 目录结构

```
get-log/
├─ start.vbs                          双击启动（无控制台窗口，推荐）
├─ README.md                          说明文档
├─ bin/
│  ├─ Get-Log.ps1                     主程序
│  ├─ start.bat                       启动兜底入口（禁用 WSH 时用，带控制台）
│  ├─ askpass.cmd                     密码登录时给 ssh 提供密码（SSH_ASKPASS）
│  └─ askpass.ps1
├─ config/
│  ├─ config.psd1                     本地私有配置（含明文密码，已被 .gitignore 忽略）
│  ├─ config.sample.psd1              配置样例
│  └─ log.config.psd1                 日志滚动策略
├─ logs/
│  ├─ app.log                         操作与报错日志
│  └─ console.log                     stderr 输出
└─ tests/
   ├─ test.vbs                        双击打开自动化测试界面（无控制台窗口）
   ├─ bin/
   │  ├─ Run-Tests.ps1                图形化测试启动器
   │  ├─ Invoke-TestRun.ps1           启动器子进程（执行 Pester）
   │  ├─ run-tests.bat                测试兜底入口（禁用 WSH 时用，带控制台）
   │  └─ Install-TestDependencies.ps1 按清单校验并安装依赖
   ├─ config/
   │  ├─ dependencies.psd1            测试依赖清单（Pester 等）
   │  └─ runner.config.json           启动器本地配置（已忽略）
   ├─ cases/
   │  ├─ GetLog.Tests.ps1             单元测试
   │  ├─ GetLog.Integration.Tests.ps1 抓取全链路集成测试（假 ssh）
   │  ├─ GetLog.Pcap.Tests.ps1        抓包命令构造与下载测试
   │  ├─ GetLog.Ui.Tests.ps1          主界面冒烟
   │  └─ GetLog.Ssh.Tests.ps1         真实 SSH 慢测试（默认跳过）
   └─ stubs/
      └─ ssh-stub.ps1                 假 ssh 桩，集成测试用
```

## 快速开始

1. 双击 `start.vbs`。
2. 首次运行若没有 `config/config.psd1`，程序会自动生成一份默认配置，并提示去「编辑配置」。
3. 点「编辑配置」，在「服务器」「服务」「分组」三个页签里分别添加：
   - 服务器：显示名、host、user、port、认证方式（密钥路径 / 密码）
   - 服务：名称 + 服务器上的日志绝对路径
   - 分组：分组名、可选的输出目录，以及组内的「服务 × 服务器」组合和每个组合的输出文件名
4. 在主页树里勾选要抓取的组合（勾分组等于全选该组），点「开始」；再点同一按钮即停止。

## 配置说明

配置位于 `config/config.psd1`，字段以 `config/config.sample.psd1` 为准。首次使用先复制样例：

```powershell
Copy-Item config\config.sample.psd1 config\config.psd1
```

> 复制后必须把样例中的绝对路径替换为本机/目标服务器的实际路径，包括 `localRoot`、`services[].path`、`groups[].root`；未替换会导致本地目录创建或远端日志读取失败。

顶层字段：

| 字段 | 说明 |
| --- | --- |
| `localRoot` | 默认日志输出目录（绝对路径，必须替换为本机实际目录），支持占位符 |
| `servers` | 服务器表，key 为 id |
| `services` | 服务数组 |
| `groups` | 分组数组 |
| `capture` | 抓包参数 |

`servers` 每项：

| 字段 | 必填 | 说明 |
| --- | --- | --- |
| `name` | 否 | 显示名，留空用 id |
| `host` | 是 | 主机名或 IP |
| `user` | 否 | 登录用户 |
| `port` | 否 | 端口，默认 22 |
| `identity` | 否 | 私钥路径，`auth='key'` 时使用 |
| `auth` | 否 | `key`（默认）或 `password` |
| `password` | 条件 | `auth='password'` 时必填，明文保存 |

`services` 每项：`id`（主键，留空自动生成）、`name`（显示名）、`path`（远端日志绝对路径，必填，必须替换为服务器上真实存在的路径）。

`groups` 每项：`id`、`name`、`root`（可选，留空沿用 `localRoot`）、`bindings`（`service`、`server` 与可选 `output`，同组内组合不可重复）。

`capture`：`remoteDir`（远端临时目录）、`iface`（网卡）、`filter`（tcpdump 过滤表达式，可空）。

## 命名与占位符

- 输出文件名留空时使用 `{service}_{server}_{time}.log`
- 占位符：`{date}`（yyyyMMdd）、`{time}`（HHmmss）、`{service}`、`{server}`
- 输出目录：分组 `root` 优先，留空沿用 `localRoot`

## 日志与产物

| 路径 | 内容 |
| --- | --- |
| `logs/app.log` | 程序操作与报错 |
| `logs/console.log` | 启动时的 stderr |
| `<localRoot>/...` | 抓取到的服务日志 |
| `<localRoot>/pcap/<标识>.pcap` | 抓包结果 |

滚动策略在 `config/log.config.psd1`：

| 字段 | 说明 |
| --- | --- |
| `maxSizeMB` | 单文件大小上限（MB） |
| `maxFiles` | 保留历史个数；`0` 表示超限直接截断，只留后半段 |
| `appLog` / `consoleLog` | 日志路径，相对路径以 `get-log` 为基准 |

总占用约 `maxSizeMB × (maxFiles + 1)`。

## 登录认证

- 密钥登录（`auth='key'`）：使用 `BatchMode=yes`，不交互；`identity` 留空时用默认私钥。
- 密码登录（`auth='password'`）：通过 `SSH_ASKPASS` + `bin/askpass.cmd` 自动应答，密码从配置读取，不落命令行。依赖客户端 OpenSSH ≥ 8.4（`SSH_ASKPASS_REQUIRE=force`）；低于该版本时 ssh 会在隐藏控制台上等待手输密码，表现为抓取无输出、结束抓包超时、scp 不结束，此时请升级 OpenSSH 或改用密钥登录。
- 主机指纹：使用 `StrictHostKeyChecking=accept-new`，首次自动接受；服务器换过指纹需手动清理本机 `known_hosts`。
- 连接参数：`ConnectTimeout=10`、`ServerAliveInterval=15`、`ServerAliveCountMax=3`。

## 行为细节

- 「开始」= 对每个勾选组合启动一个 `ssh "exec tail -F <path>"`；「停止」= 结束本地 ssh 进程，远端 tail 随之退出。
- 已在运行中的组合不会重复启动。
- 抓取进程异常退出时，树节点显示「已断开 (code N)」，原因见 `logs/app.log`。
- 输出文件名含 `{time}` 时每次生成新文件；不含 `{time}` 时同名文件会被覆盖（保存配置时会校验同组重名）。
- 日志不按日期自动分文件，分目录请用分组 `root` 或 `{date}` 占位符。
- 主页勾选「同时抓包」时，抓日志会顺带对涉及的服务器开启抓包。
- 程序退出时会自动停止所有日志抓取与抓包进程。

## 抓包

「抓包」页用于在服务器网卡上抓包，停止时自动把 pcap 下载回本地。

- 配置项（`config/config.psd1` 的 `capture`）：
  - `remoteDir`：远端临时目录，默认 `/tmp`
  - `iface`：网卡名，默认 `any`（全部网卡）
  - `filter`：tcpdump 过滤表达式，留空表示全量，例如 `port 12345`
- 使用：切到「抓包」页 → 勾选服务器 → 点「开始」；再点「停止」。
- 停止流程：先远端 `kill -INT` 优雅结束 tcpdump（保证 pcap 完整落盘），读取文件大小，再用 `scp` 下载；带进度对话框，可中途取消。
- 本地文件：`<localRoot>\pcap\<服务器标识>.pcap`。服务器标识优先取 IPv4 末段，例如 `192.168.31.10` → `10.pcap`；每次同名覆盖。
- 同时抓包：主页勾选「同时抓包」后，抓日志开始时会顺带对涉及的服务器开启抓包。
- 依赖：远端需要 `tcpdump`，本地需要 `ssh.exe` 与 `scp.exe`（OpenSSH 客户端自带）。

## 自动化测试

测试基于 Pester，覆盖纯逻辑（模板、配置校验、SSH 参数拼接、抓取目标解析等）与抓取全链路（启动 → 假 ssh 输出 → 停止）。

首次在新设备上准备环境（在仓库根目录执行）：

```powershell
cd get-log\tests\bin
.\Install-TestDependencies.ps1
```

该脚本按 `tests\config\dependencies.psd1` 校验并安装依赖到当前用户，非管理员也可执行。

| 依赖 | 最低版本 | 作用域 | 说明 |
| --- | --- | --- | --- |
| PowerShell | 5.1 | - | 必需 |
| NuGet 提供程序 | 2.8.5.201 | CurrentUser | 必需，`Install-Module` 依赖它 |
| Pester | 5.0.0 | CurrentUser | 必需，测试框架 |
| PSScriptAnalyzer | 1.20.0 | CurrentUser | 可选，静态代码检查 |
| OpenSSH Client | - | - | 可选，仅手动抓取日志/抓包时需要；自动化测试用假 ssh，不需要 |

本机验证版本：PowerShell 5.1.26100.2161、NuGet 2.8.5.208、Pester 6.2.0。实际版本以 `tests\config\dependencies.psd1` 为准。

运行测试（在仓库根目录执行）：

```powershell
Import-Module Pester
Invoke-Pester -Path .\get-log\tests
```

### 图形化测试启动器

双击 `tests\test.vbs` 或 `tests\bin\run-tests.bat`，也可执行：

```powershell
powershell -ExecutionPolicy Bypass -File .\get-log\tests\bin\Run-Tests.ps1
```

- 勾选要跑的项目后点「开始」，输出实时显示，结束给出通过/失败/跳过统计，可随时「停止」。
- 勾选「真实 SSH 慢测试」后可选 WSL 或自定义服务器；WSL 模式固定 `127.0.0.1:22`。
- 「检测 WSL」只检查是否已安装 sshd，**不会自动安装**；缺少时按提示自行安装。
- 勾选状态与服务器信息（**不含密码**）保存在 `tests\config\runner.config.json`，下次自动恢复；密码只用于本次运行，不落盘。

说明：

- 自动化测试不连接真实服务器：集成测试用 `tests/stubs/ssh-stub.ps1` 冒充 ssh，因此无需配置服务器或密码。
- 抓包链路：已覆盖启停脚本、下载参数，以及「结束→取大小→下载→完成/取消」的完整编排（假 ssh/scp）；真机 tcpdump/scp 仍需 Linux 目标验证。
- 主界面冒烟：`GetLog.Ui.Tests.ps1` 会短暂启动程序并断言窗口出现；无桌面环境自动跳过。
- 真实 SSH 慢测试：`GetLog.Ssh.Tests.ps1` 默认跳过，设置环境变量后才会连接真实 Linux 目标。
- 换设备或换账户后需要重新执行一次 `Install-TestDependencies.ps1`。
- 提交前检查：新克隆仓库后执行一次 `git config core.hooksPath .githooks`，钩子会阻止提交 `config.psd1`、`runner.config.json` 与 `*.pcap`。

### 真实 SSH 慢测试（可选）

需要一台 Linux 目标（WSL2/Docker），提供 `tail`、`sh`、`tcpdump`。设置环境变量后再执行：

```powershell
$env:GETLOG_SSH_TEST       = '1'
$env:GETLOG_SSH_HOST       = '127.0.0.1'
$env:GETLOG_SSH_PORT       = '22'
$env:GETLOG_SSH_USER       = 'testuser'
$env:GETLOG_SSH_PASSWORD   = 'your-password'
$env:GETLOG_SSH_REMOTE_LOG = '/tmp/getlog_test.log'
Invoke-Pester -Path .\get-log\tests -Tag Integration
```

### 真机联调清单

以下内容无法用假 ssh 覆盖，改动认证或抓包逻辑后请手工过一遍：

1. 密钥登录：`auth='key'`，确认 `BatchMode` 下能连上并持续输出。
2. 密码登录：`auth='password'`，确认 `askpass.cmd` 自动应答、无交互挂起。
3. 主机指纹变更：确认报错可见，清理 `known_hosts` 后恢复。
4. 抓包：远端 `tcpdump` 能启动；停止后 pcap 落盘且 `scp` 下载成功；进度框可取消。
5. 断线：手动断开网络，确认节点显示「已断开 (code N)」且能重新开始。

## 开发指引

- 入口守卫：`Get-Log.ps1` 末尾用 `$MyInvocation.InvocationName -ne '.'` 包裹界面构建，dot-source 只加载函数、不弹窗，便于测试。
- 可测点（不依赖 UI）：
  - `Invoke-CaptureStart -Cfg -Keys -SshPath -Running`：抓取编排，返回 `Started/Problems/SyncServers`
  - `Invoke-CaptureStop -Running`：结束进程并清理运行态
  - `Start-CaptureProcess -SshPath -ArgumentLine -LogFile`：唯一启动进程处
  - `Get-CaptureTargets -Cfg -Keys`：把配置解析为抓取目标
  - `New-PcapStartScript` / `New-PcapStopScript` / `Build-PcapDownloadArgs`：抓包启停脚本与下载参数构造
- `Start-Capture` 与 `Start-CaptureJob` 都支持可选 `-SshPath`，用于测试或指定自定义 ssh 客户端。
- 只跑某个测试文件：

```powershell
Invoke-Pester -Path .\get-log\tests\cases\GetLog.Tests.ps1
```

- 测试不要导入真实的 `config/config.psd1`（含明文密码），用内存构造的配置。

## 常见问题

- **无法执行 .vbs**：部分环境禁用 Windows Script Host，改用 bat 兜底入口（会保留控制台窗口，报错可直接看到）：启动面板用 `bin\start.bat`，自动化测试用 `tests\bin\run-tests.bat`。
- **提示未找到 ssh.exe**：安装 OpenSSH 客户端后重试。
- **密码登录一直卡住 / 抓日志为空 / 结束抓包超时**：先看客户端版本（`ssh -V`）。密码登录需要 OpenSSH ≥ 8.4，Win10 1809 自带的 7.7p1 不支持 `SSH_ASKPASS_REQUIRE`，会在隐藏控制台等待密码输入。升级 OpenSSH（并确保 `ssh.exe`、`scp.exe` 同版本、PATH 优先）或改用密钥登录。
- **首次连接密码登录失败**：程序使用 `StrictHostKeyChecking=accept-new` 自动接受新主机指纹；若服务器改过指纹，需要手动清理 `known_hosts`。
- **配置报错**：`logs/app.log` 会记录校验未通过的明细。
- **抓包下载失败**：确认本地有 `scp.exe`、远端有 `tcpdump`，失败原因见 `logs/app.log` 与进度对话框提示。
- **抓不到包**：检查 `capture.iface` 与 `capture.filter`；远端执行 `tcpdump` 通常需要 root 权限。

## 安全提示

`config/config.psd1` 中密码为明文，仅用于本机内部工具：

- 不要把真实的 `config.psd1` 提交到仓库（`.gitignore` 已忽略，仍请提交前用 `git status` 确认）
- 仓库内只保留 `config.sample.psd1` 这类占位样例
- 共享或截图时注意隐去 host、账号与密码
