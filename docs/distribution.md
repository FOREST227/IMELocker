# 构建、验包与人工放行

**推送版本标签只做本地签名的打包演练，不会公开版本。** 正式直发分两次人工操作：先生成已公证的草稿，再按验收过的校验清单放行。脚本存在不代表证书、环境审批、真机验收或发布已完成。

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

## 正式直发前一次性配置

1. 保护版本标签与 `ime-notary`、`ime-release` 两个 GitHub 环境，限制为已审核的标签和独立审批人。准备仅供可信发版任务使用的干净 macOS 节点，标签为 `self-hosted`、`macOS`、`ime-notary`；不在该节点执行 PR。节点需具备完整 Xcode、Python 3、GitHub CLI 和预置的 Developer ID Application 签名身份及公证钥匙串配置。
2. 在两个环境中配置相同的 `IMELOCKER_SIGN_IDENTITY`（证书完整显示名）；在 `ime-notary` 配置 `IMELOCKER_NOTARY_PROFILE`（钥匙串配置名称）与 `IMELOCKER_XCODE_VERSION`（已验证的 Xcode 版本号）。不要把证书私钥、密码、令牌写入仓库、命令参数或日志。缺条件不放行，不能自动降级成 ad-hoc。
3. 检查版本号、构建号、非空的 `docs/releases/v<版本>.md` 及对应标签提交。发布工作流固定使用 standard 变体；CI 分别编译、测试两个变体。若更换分发变体，草稿与放行的配置必须同时调整，重新完成验收。

## 两次人工操作

**一、生成草稿。** 在 [release.yml](../.github/workflows/release.yml) 手动选择版本标签作为运行引用，选择 `draft`。只允许在受保护环境中操作。该流程设置 `IMELOCKER_DISTRIBUTION=developer-id`，使用 Hardened Runtime 和时间戳签 App，再签外层 DMG；提交各镜像，等待返回 Accepted，装订票据并验证。只有最终镜像验证通过后，`bash scripts/publish_release.sh "$TAG"` 才会生成 `SHA256SUMS.txt` 并上传草稿，打印**清单文件自身**的 SHA-256。不要用单个 DMG 的摘要替代。重传会替换尚未公开的同名草稿附件，之前的验收作废。

**二、验收并放行。** 从该草稿下载三份镜像和校验清单，对照草稿任务输出执行 `shasum -a 256 SHA256SUMS.txt`，再执行 `shasum -a 256 -c SHA256SUMS.txt`。记录标签、提交、清单摘要、系统版本、处理器、输入法版本与结果：

- Intel / macOS 12 及 Apple Silicon 当前目标系统：全新安装、从旧版覆盖升级、重启、退出、回退；核对目标、开关、应用例外与单实例。macOS 13+ 另验登录项批准、撤销。
- 测系统拼音、微信输入法与 ABC；覆盖切应用后的中文首字、候选、拖动与修饰键、暂停恢复、锁屏唤醒、目标禁用和重新启用。不得记录实际输入内容。未测试的组合标为未验证。
- 如有阻断或无法确认，保留草稿。全部通过后，对**同一标签**手动选择 `publish`，填写 `accepted_tag`、小写 64 位 `manifest_sha256`，确认 `tests_accepted`，通过人工环境审批。

放行使用 `IMELOCKER_ACCEPTED_TAG` 和 `bash scripts/publish_release.sh "$TAG" --publish "$DIGEST"`。脚本仅下载该草稿的远端附件，核对完整文件列表、清单摘要、镜像字节、签名、票据与只读挂载结果；再核对草稿及附件 ID，最后才公开。不会重新编译或上传。检查和公开不是同一个原子操作，期间不要手工编辑草稿或并发发布。

## 失败处理

仅当分页查询成功且无匹配记录时，草稿阶段才允许新建。无法查询、重复结果、清单变化、额外附件、验包失败都必须先调查。已公开的版本不覆盖。如远端操作结果不确定，先查看实际状态；若已公开且出现问题，停止推广，按已验收的旧包回退，以新版本修复，不替换原附件。
