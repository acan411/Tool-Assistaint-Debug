# tool-assistaint-debug

个人运维辅助工具集合。

## 项目

| 项目 | 说明 |
| --- | --- |
| [get-log](get-log/README.md) | Windows 日志抓取面板：SSH 远程 `tail -F` 多服务器日志，按分组落到本地目录 |

## 使用

进入对应项目目录查看 README，例如：

```
get-log/start.vbs    # 双击启动日志抓取面板
```

## 安全

各项目中的本地私有配置（含服务器地址、账号、明文密码）与运行日志均不纳入版本控制，提交前请用 `git status` 确认。

## 许可

[MIT](LICENSE)
