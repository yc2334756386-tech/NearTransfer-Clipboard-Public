# 共享容器适配

近传优先通过当前进程的 `SecTaskCreateFromSelf` 与 `SecTaskCopyValueForEntitlement` 读取生效的 `com.apple.security.application-groups`，再以签名文件解析和描述文件读取作为兼容路径。候选组按主应用 Bundle ID、配置组名及稳定顺序排列，并逐组验证容器可访问性。主应用与分享扩展优先选择共同组。

参考项目：

- [Erosion-CN](https://github.com/Kianuni/Erosion-CN)：`Erosion/Exploits/WorseQuerySwift.swift` 的运行时授权读取、签名段回退和候选组遍历。
- [GestaltX](https://github.com/huamidev/GestaltX)：`GestaltX/GXEntitlementsReader.m` 的运行时查询、逐组检查，以及 `Shared/SharedAppGroups.swift` 的主应用与分享扩展共享组处理。

此处为独立实现，不包含上述项目的设备访问、系统配置或沙盒操作代码。
