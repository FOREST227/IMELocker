# 开发与验证

macOS 12+，构建机使用支持 Swift 6 的完整 Xcode。项目保留原生 AppKit、Carbon TIS 和 ServiceManagement，不需额外运行时。请在根目录执行：

```bash
bash scripts/test.sh
bash build.sh --target universal
IMELOCKER_PUBLIC_ONLY=1 bash scripts/test.sh
IMELOCKER_PUBLIC_ONLY=1 bash build.sh --target universal
```

两种构建共用默认输出目录，后者会覆盖单目标产物。需要同时保留两者时在独立副本构建。Xcode 选择、三份 DMG、发行和人工验收见 [分发说明](distribution.md)。编译通过仅证明切片可构建，不代表在对应设备通过真机测试。

## 源码边界

- `LockPolicy.swift`：纯判断；输入意图、观测、单调时间和尝试历史。返回保持、只读复核、稍后判断或允许一次写入。不可选、未知、模式歧义与不匹配不是同一状态。
- `InputSourceLockService.swift`：主执行域中的 `LockCoordinator` 负责收事件、合并、重采样、执行、回读和发布快照。旧类型名保留为别名。重新进入的通知排队处理；主动操作绑定意图版本、目标与应用身份。
- `LockScheduler.swift`：单调调度，分别持有合并、复核、稳定期和周期检查四种任务。解锁后停止周期检查。系统睡眠、屏幕休眠、会话停用分别记账，不因一次亮屏就恢复。
- `LockPreferences.swift`：保留原 Bundle ID 和旧开关、目标、例外键；按 bundle ID 记录专属规则。仅类型、同包、唯一父子证据都成立时升级旧 ID，保留旧值。设置不包含按键或进程记录。
- `InputSourceSystem.swift`、`SwitchAdapter.swift`：系统查询和传输。只有明确未发送且接口不适用时允许协调器复核后切到公开路径。发送后结果不明先观察；不会立即向两个通道重复发送。关闭兼容功能不等于移除；公开版通过编译条件排除兼容实现。
- `LockStatus.swift`、`StatusMenuBuilder.swift`、`MenuStatusView.swift`：同版快照派生标题、工具提示、状态图、辅助功能和命令。登录项状态仅在菜单开启时采样。检查更新需要明确用户操作。

## 时序约束

自动触发以 80 ms 合并，后来的重复通知不能无限推迟第一次评估。保守使用 600 ms 键盘静默窗；持有鼠标或修饰键时自动恢复延后。显式选源可以豁免后台静默窗，但不得豁免安全输入、应用暂停或未知身份。系统调用前重读身份、输入源和活动。启用时独立周期检查约 5 秒，容差 0.5 秒。

返回成功不是确认。协调器立即观察，必要时约 120 / 350 ms 再读；未恢复时按约 450 / 600 ms 的最小尝试间隔复评。最多三次。稳定约 2.5 秒并重读匹配才清除回弹历史。相同应用暂时失焦不提供新的重试预算。明确换目标或重试可开始新一轮。已经发给系统的请求不能撤回。

## 测试及诊断

`tests/EngineTests.swift` 用手动时钟、模拟系统和 10,000 个可重放种子验证判断和任务取消。用例中的 30 分钟是推进模拟时间，不是能耗实测。另有真实主队列和 NSMenu 回归。脚本不会启动产品、切换用户输入源或请求真实发布服务。

- `IMELOCKER_MENU_PREVIEW_DIR=/tmp/ime-previews bash scripts/test.sh`：导出模拟菜单状态的浅色、深色预览。
- `IMELOCKER_UI_TESTS=1 bash scripts/test.sh`：额外显示短暂测试弹窗，检查模态循环中的异步更新。请在可打断的测试账号中进行。
- 使用 Instruments 的 Points of Interest 区分 Observe、Decide、Request selection、Publish snapshot 阶段，配合主线程时间分析；标记不附加输入内容、应用名或来源 ID。
- 重建图标：本地 Python 安装 Pillow 后运行 `python3 scripts/generate_icon.py`，再执行 `swift tests/IconTests.swift`。主图在 Resources/AppIcon.png，测试核验 ICNS 的 11 个规格。
