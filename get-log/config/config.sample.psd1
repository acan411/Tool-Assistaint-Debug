# 配置样例：复制为 config.psd1 后，必须把下列绝对路径替换为本机/服务器实际路径（config.psd1 已被 .gitignore 忽略）
@{
    # 默认日志目录（绝对路径，必须替换为本机实际目录），分组未单独指定 root 时使用
    # 支持 {date} {time} {service} {server} 占位符
    localRoot = 'C:\logs\captured'

    # 服务器：key 为 id（程序引用用），name 仅用于显示，可随意修改
    # auth：key = 密钥登录，password = 密码登录
    servers = @{
        'srv-1' = @{
            name = '示例服务器'
            host = '192.168.31.10'
            user = 'root'
            port = 22
            identity = ''          # auth = 'key' 时填私钥路径
            auth = 'password'
            password = 'change-me' # auth = 'password' 时必填，明文保存
        }
    }

    # 服务定义：path 为服务器上的日志绝对路径（必须替换为服务器上真实存在的路径）
    services = @(
        @{
            id = 'svc-1'
            name = '示例服务'
            path = '/tmp/getlog_demo/app.log'
        }
    )

    # 分组：组内为 服务×服务器 组合；root 留空则沿用 localRoot（若填写也必须替换为实际目录）
    # output 留空默认 {service}_{server}_{time}.log，支持占位符
    groups = @(
        @{
            id = 'grp-1'
            name = '示例分组'
            root = 'C:\logs\demo'
            bindings = @(
                @{ service = 'svc-1'; server = 'srv-1'; output = 'demo.log' }
            )
        }
    )
}
