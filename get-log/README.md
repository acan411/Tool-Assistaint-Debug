# 日志抓取面板（Get-Log）

在 Windows 上用 PowerShell + WinForms 实现的可视化日志抓取面板：通过 SSH 对多台服务器同时执行 `tail -F`，把日志实时落到本地目录，替代 nyaterm 里手工 `tail -f` 再复制的流程。

## 运行环境

- Windows 10/11
- PowerShell 5.1（系统自带）
- OpenSSH 客户端（`ssh.exe`，Win10 1809+ 默认自带）

## 目录结构

```
start.vbs              双击启动（无控制台窗口，推荐）
start.bat              启动（保留控制台，排查启动问题用）
bin/Get-Log.ps1        主程序
bin/askpass.cmd/.ps1   密码登录时给 ssh 提供密码（SSH_ASKPASS）
config/config.psd1     本地私有配置（含明文密码，已被 .gitignore 忽略）
config/config.sample.psd1  配置样例
config/log.config.psd1 日志滚动策略
logs/app.log           操作与报错日志
logs/console.log       stderr 输出
```

## 快速开始

1. 双击 `start.vbs`。
2. 首次运行若没有 `config/config.psd1`，程序会自动生成一份默认配置，并提示去「编辑配置」。
3. 点「编辑配置」，在「服务器」「服务」「分组」三个页签里分别添加：
   - 服务器：显示名、host、user、port、认证方式（密钥路径 / 密码）
   - 服务：名称 + 服务器上的日志绝对路径
   - 分组：分组名、可选的输出目录，以及组内的「服务 × 服务器」组合和每个组合的输出文件名
4. 在主页树里勾选要抓取的组合（勾分组等于全选该组），点「开始」；再点同一按钮即停止。

## 命名与占位符

- 输出文件名留空时使用 `{service}_{server}_{time}.log`
- 占位符：`{date}`（yyyyMMdd）、`{time}`（HHmmss）、`{service}`、`{server}`
- 输出目录：分组 `root` 优先，留空沿用 `localRoot`
- 日志不按日期分文件，滚动策略在 `config/log.config.psd1`：`maxSizeMB`、`maxFiles`、`appLog`、`consoleLog`

## 常见问题

- **无法执行 .vbs**：部分环境禁用 Windows Script Host，改用 `start.bat`（会短暂出现控制台窗口）。
- **提示未找到 ssh.exe**：安装 OpenSSH 客户端后重试。
- **首次连接密码登录失败**：程序使用 `StrictHostKeyChecking=accept-new` 自动接受新主机指纹；若服务器改过指纹，需要手动清理 `known_hosts`。
- **配置报错**：`logs/app.log` 会记录校验未通过的明细。

## 安全提示

`config/config.psd1` 中密码为明文，仅用于本机内部工具：

- 不要把真实的 `config.psd1` 提交到仓库（`.gitignore` 已忽略，仍请提交前用 `git status` 确认）
- 仓库内只保留 `config.sample.psd1` 这类占位样例
- 共享或截图时注意隐去 host、账号与密码
