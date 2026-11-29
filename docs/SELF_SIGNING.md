# 自签安装（无需 Mac）

推荐使用 `NearTransfer-0.7.4-clipboard-full-self-sign.ipa`：包含主应用、系统分享扩展，并在两个可执行文件中预嵌入共享容器授权 `group.dev.neartransfer.app`。这是供你的签名工具读取权限的 ad-hoc 包，仍必须使用你自己的证书和描述文件重新签名后才能安装。

独立分享模式：如果安装后的签名没有授予共享容器，在相册或文件的分享面板中直接点电脑、核对数字并在电脑确认一次即可。配对保存在分享扩展自己的空间，之后可直接发送，无需共享容器。此模式需要保持分享面板打开直到传完；0.7 在电脑隐藏独立分享设备卡片，凭证和分享功能保留。

## 签名步骤

1. 导入完整包，保留分享扩展；同时签主应用 `dev.neartransfer.app` 和扩展 `dev.neartransfer.app.share`。
2. 两者的描述文件都须授权同一个 App Group：`group.dev.neartransfer.app`。签名工具应保留该权限，不能只签最外层应用。
3. 安装后先打开近传，允许局域网并与电脑配对一次。设置中的共享容器应显示“已授权”。随后即可在相册或文件 App 中选择项目 → 分享 → 近传 → 选择电脑 → 发送。
4. 电脑端保持运行。分享面板完成文件准备并提交传输后可以关闭，后台任务由系统继续安排。

0.7 主 App 开始文件传输时申请 iOS 26 持续后台任务，获准后通过系统实时活动显示进度和速度。建议保留应用原 Bundle ID；如签名工具修改 Bundle ID，也需把主应用 Info.plist 中 BGTaskSchedulerPermittedIdentifiers 的 dev.neartransfer.app.transfer.* 改为新 Bundle ID + .transfer.*，否则持续任务可能被系统拒绝。普通后台文件任务仍可工作。此功能不需要 APNs 推送证书或额外的 Widget 扩展。

配对密钥保存在 App Group 对应的系统钥匙串中，无需另外填写团队前缀。若你的签名工具改写 App Group，主应用与扩展必须改成同一个专用组；本应用会读取最终签名和安装的描述文件，自动检测主应用与扩展共同授权且可访问的组，不要求组名包含 neartransfer。签名工具仅删除权限无法授予共享功能。

`NearTransfer-0.7.4-clipboard-unsigned.ipa` 是不带签名的完整备份；`NearTransfer-0.7.4-clipboard-main-only-unsigned.ipa` 仅供无法签扩展时测试主应用，不提供相册/文件分享入口。未授权 App Group 时主应用和扩展分别使用自己的空间和配对凭证。

由旧主应用私有存储升级时会尝试迁移设备列表、任务和可访问的钥匙串凭证；请先打开主应用再分享。更改签名身份或共享组可能使旧配对凭证不可访问，届时需重新配对。不要把证书私钥、密码上传到仓库或聊天。

## 云端编译

已配置 GitHub 公共仓库的手动 Actions 工作流，默认 macOS 15 + Xcode 26.3，编译真实 iPhone arm64 主应用与分享扩展，校验设备平台后打包。产物附 SHA-256 和构建信息，保留七天。编译不需要提供你的证书。安装、系统分享、锁屏传输仍需在签名后的真机验收。

Windows 本机 xtool 路线需要 WSL、匹配的 Swift 工具链和 Apple SDK；本项目目前使用云端 Xcode 编译，不会为此修改系统或重启电脑。

