@{
    # 单个日志文件的大小上限（MB），超过后自动轮转或截断
    maxSizeMB  = 10

    # 历史文件保留个数：
    #   0 = 不轮转，超过上限时直接截断，只保留后半部分
    #   N = 轮转，保留 app.log.1 ~ app.log.N，最旧的自动删除
    # 总占用约为 maxSizeMB x (maxFiles + 1)
    maxFiles   = 2

    # 操作/报错日志的路径，相对路径以本目录为基准
    appLog     = 'logs/app.log'

    # 控制台输出日志的路径（启动时按同样规则检查一次）
    consoleLog = 'logs/console.log'
}
