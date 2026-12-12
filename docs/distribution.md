# 发布流程

仓库只维护两条工作流：

- [CI](../.github/workflows/ci.yml)：向 main 推送代码或创建、更新 PR 时，分别检查标准版和仅公开接口版，不发布。
- [Release](../.github/workflows/release.yml)：向 GitHub 推送新的 `v主版本.次版本.修订号` 标签时，在 GitHub 托管的 macOS 环境自动测试、打包、验包并公开发布，无需手动批准。普通分支推送不会触发。

## 发布一个新版本

1. 在 `Resources/Info.plist` 更新 `CFBundleShortVersionString` 和递增的 `CFBundleVersion`。建议添加对应的 `docs/releases/v版本号.md`。缺少说明时自动使用通用说明。
2. 先完成适用的[真机验收](acceptance.md)，提交并合入 main，等待 CI 通过。确认当前 HEAD 对应待发布提交。建议限制版本标签的创建和修改权限。
3. 仅在准备好公开发布时执行以下命令。**推送标签即授权公开发布**，不要移动或重复使用旧标签。

```bash
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
git tag -a "v$version" -m "输入法锁定 v$version" && git push origin "refs/tags/v$version"
```

标签必须与该提交的版本号一致。GitHub 使用标签指向的提交内的工作流，所以本次规则只影响包含这次修改的新标签，已发布版本不变。

## 自动执行的检查

1. `package` 只读检出版本、检查标签与提交，运行回归测试，然后编译 arm64 和 x86_64，合并 universal。三份 DMG 分别校验、只读挂载回验，并生成 `SHA256SUMS.txt`。这四份文件作为同一次运行的 Actions 产物保留 7 天。
2. `publish` 只在打包成功后执行。下载这批产物并检查清单摘要、三个文件的 SHA-256 和镜像内容。仅在对应版本不存在时创建草稿并上传。随后重新下载草稿的四份附件，核对摘要、文件、标签指向和草稿身份，再转为公开 Release。不会重新编译，也不会上传本机文件。
3. 自动发布使用 ad-hoc 签名，不使用 Developer ID 或 Apple 公证。发布说明会明确这一点。下载后可在三份 DMG 和校验清单所在目录执行 `shasum -a 256 -c SHA256SUMS.txt`。自动化通过不等于输入法兼容性已在所有设备实测。

已公开版本不会被覆盖；已有同名草稿、查询失败、标签移动、附件不一致时停止。若失败后存在草稿，先人工检查原因与远端状态，勿强推标签或盲目重试。不要在发布过程中手动增删附件。

## 本地构建（不提交公证，不上传）

在仓库根目录使用独立、干净的构建目录。不要在同一份源码中并行运行不同构建。

```bash
set -eu
export IMELOCKER_DISTRIBUTION=local
export IMELOCKER_PUBLIC_ONLY=0
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
bash scripts/test.sh
bash build.sh --target all
for arch in universal arm64 x86_64; do
  bash scripts/build_dmg.sh "$version" "$arch" --skip-build
done
```

- 选择顺序：显式 `DEVELOPER_DIR`、已选完整 Xcode、`/Applications/Xcode.app`、当前工具链。不会更改全局设置。非标准路径或 Intel 兼容库缺失时，对本次命令指定完整 Xcode，例如 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer bash build.sh --target universal`。
- 使用 Swift 6 语言模式及完整并发检查，部署目标 macOS 12.0。单目标输出 `build/输入法锁定.app`；`all` 各编译一次 arm64、x86_64，再合并 universal，分别输出 `build/<架构>/输入法锁定.app`。任一架构失败则中止，不生成降级版通用包。
- `IMELOCKER_PUBLIC_ONLY=1` 编译时排除兼容选源实现。测试、构建、打包、验包都应使用同一值。两种变体使用相同输出路径；签名前把 `standard` 或 `public-only` 写入包内 `Contents/Resources/BuildFlavor.txt`，复用错误变体时拒绝打包。这个开关不代表已满足商店审核要求。
- 输出 `build/IMELocker-v<版本>-<架构>.dmg`。打包后先验证镜像，再只读挂载，核对 Applications 链接、签名、架构、可执行文件、图标、完整 plist 与变体。构建时还比对挂载包与原 app 的可执行文件，退出时卸载。可独立运行 `bash scripts/verify_dmg.sh "build/IMELocker-v$version-universal.dmg" universal`。脚本不打开 App；失败后不要误用上次留下的同名镜像。
- 单独执行 `python3 -B -m unittest discover -s tests -p 'test_*.py'` 可检查构建、签名失败路径与发版状态机。它们使用工具替身，不能替代真实签名、公证、安装或运行测试。

## 可选的 Developer ID 分发

仓库保留签名、公证及按清单手动验收的脚本能力，不再为其配置独立工作流。默认标签发布不使用这些凭据。如果将来要求 Apple 公证，先修改并验证发行策略，再推送新版本标签。不要用同一个标签同时执行两条发布路径。
