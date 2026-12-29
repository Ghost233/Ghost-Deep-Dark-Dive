# 从源码构建与测试

[返回首页](../README.md) · [安装预览版](installation.md) · [使用指南](guide.md)

## 准备环境

使用 macOS 和完整的 Xcode。工程使用 Swift 6 和 Swift Package Manager。首次构建需下载 [Swift AI SDK](https://github.com/teunlao/swift-ai-sdk/tree/v0.20.0) 及其依赖，具体版本由 [Package.resolved](../Package.resolved) 锁定。部署目标为 macOS 14。预览归档脚本只接受 arm64 构建。

```bash
git clone https://github.com/Ghost233/Ghost-Deep-Dark-Dive.git
cd Ghost-Deep-Dark-Dive
swift --version
swift build
swift test --no-parallel
```

只需要运行调试版本时，执行 `.build/debug/DeepDarkDive`。macOS 对命令行进程和应用包的权限判断可能不同。日常使用建议运行完整应用包。

## 通用操作

[工具定义](../Sources/DiveMac/MacAgent.swift)通过 Swift AI SDK 注册。主脑每次返回一次工具调用，参数须通过结构检查和当前窗口校验。只读观察没有操作入口。主脑、脚本、快筛、复核及人工确认分别处理提议、授权和执行反馈。窗口内容没有授予权限的能力。

[FreefallInput](../Vendor/FreefallInput)从 [Freefall 97f98bf](https://github.com/walidboulanouar/freefall/tree/97f98bf46f8c0a16b076d06df7ee9cda64954deb/app/Sources) 的 FreefallCore 和 FreefallClient 提取并适配键位、键盘布局、坐标映射、事件规划及投递。[MIT 许可](../Resources/Freefall-LICENSE.txt)随应用分发。本项目改为绑定已核对的窗口编号，以窗口点为坐标，使用自己的事件标记，并将文字中的换行保留为文字。无需 Freefall 服务。工具名、接收窗口、执行结果和权限见[使用指南](guide.md#操作工具)。

## 生成应用包

| 命令 | 输出和签名方式 |
| --- | --- |
| `scripts/build-app.sh --preview` | 在 `dist/版本号-preview/` 生成测试 DMG 和 `SHA256SUMS.txt`。使用临时签名，不会替换本机开发包 |
| `scripts/build-app.sh` | 用本机唯一的 Apple Development 证书签署 `dist/Deep Dark Dive.app`。多张证书时用环境变量 `CODESIGN_IDENTITY` 指定证书的 SHA-1 指纹 |

两条路径都使用 Release 配置。版本号取自 [Info.plist](../Resources/Info.plist)。预览 DMG 包含应用和指向 `/Applications` 的快捷方式。打包脚本只读挂载映像，核对签名、架构和应用内容。它不会上传本地文件或执行 Apple 公证。

开发包沿用固定签名，更新时先核对现有开发包的签名要求，再整体替换。更换身份或改用临时签名后系统可能重新询问权限。详见 [Apple 对代码签名要求的说明](https://developer.apple.com/library/archive/technotes/tn2206/_index.html)。

## GitHub Actions 发布

[预览版工作流](../.github/workflows/preview.yml)在推送 `v主版本.次版本.补丁号` 标签时运行。标签须与 `CFBundleShortVersionString` 对应，版本记录写在 [CHANGELOG.md](../CHANGELOG.md) 的同名版本小节。也可在 [Actions 页面](https://github.com/Ghost233/Ghost-Deep-Dark-Dive/actions/workflows/preview.yml) 从 `main` 手动选择已有标签重新构建，不需要改写标签。

构建与发布都只使用 GitHub 托管的 Apple 芯片 Mac（arm64），启动时核对运行器类型和本机架构。构建任务从标签导出应用源码，先执行 `swift test --no-parallel`，避免多组计时测试同时争用主线程，再用工作流所在提交的打包脚本生成并挂载验证 DMG。构建任务只读仓库。单独的发布任务下载同一次运行生成的文件，核对源码提交和 SHA-256，然后更新 GitHub 预发布、回下载核验附件。发布页附有构建记录。只上传 DMG 和校验文件，本机开发证书留在本机。

## 工程目录

| 目录 | 职责 |
| --- | --- |
| [DeepDarkDive](../Sources/DeepDarkDive) | 菜单栏、首次引导、模型配置、两种浮窗和逐轮回看 |
| [DiveCore](../Sources/DiveCore) | 会话状态、记忆和变化比较、请求及响应校验、内置检查脚本 |
| [DiveMac](../Sources/DiveMac) | macOS 窗口、辅助功能、画面采集、文字识别、调度和 [SDK 工具循环](../Sources/DiveMac/MacAgent.swift) |
| [DiveProbe](../Sources/DiveProbe) | 独立的开发测试程序。预览 DMG 不包含它 |
| [DiveCoreTests](../Tests/DiveCoreTests) | 自动化测试。网络用例使用临时本机服务 |
| [Fixtures](../Tests/Fixtures) | 离线回放、合成模型测试和自建测试窗口 |

## 本地检查

日常改动先跑相关用例。修改任务理解时，下面三项快速回归覆盖原句传递、输入时不改模式、模型判断不被本机拼接。无需打开任何窗口或启动模型。

```bash
swift test --filter 'originalRequest|unchangedUntilStart|readMeaning'
```

修改操作工具时，可用 `swift test --filter 'agentLoop|scopedRows|revisitList'` 检查工具请求隔离、拒绝派发、范围和轮询。用可复位的真实窗口验证时，独立检查选中状态、详情变化和前台应用。短时间内切换多项时，正确的工具调用不等于已经读到相应正文。

提交前再运行完整检查。

在仓库根目录运行。下面的检查无需真实模型、屏幕录制或输入监控。面板测试需要已登录的图形桌面。测试期间切换前台应用会使焦点检查失败。

```bash
bash -n scripts/build-app.sh
bash -n scripts/publish-preview.sh
plutil -lint Resources/Info.plist
xcrun swift-format lint --strict --recursive Sources Tests scripts/icon.swift Package.swift
swift build
swift test --no-parallel
.build/debug/DeepDarkDive --verify-layout
.build/debug/DeepDarkDive --verify-warning
.build/debug/DeepDarkDive --verify-slow-panels
```

- `--verify-layout` 验证移动、缩放、取消和重新打开。
- `--verify-warning` 检查只读结果被拦截后是否继续观察，以及回看是否保留原答。
- `--verify-slow-panels` 用延迟回复检查生成期间切换窗口的焦点、草稿和请求次数。
- `.build/debug/DeepDarkDive --render-previews "$PWD/.build/previews"` 用模拟内容渲染界面，不截取真实桌面。

下面的离线回放适用于调试目录包含 `DiveCore.o` 和 `DiveMac.o` 的 SwiftPM 构建布局。它们覆盖读数变化、重复提醒、过期处理和部分事实保留。模拟时间与真实模型的速度无关。

```bash
set -eu
out="$PWD/.build/release-offline"
mkdir -p "$out"
for name in ReminderReplay ScheduleReplay ObservationReplay; do
    xcrun --sdk macosx swiftc -parse-as-library -swift-version 6 \
        -package-name ghost_deep_dark_dive -I .build/debug \
        .build/debug/*.o \
        "Tests/Fixtures/$name.swift" -o "$out/$name"
    "$out/$name"
    echo "$name exit=0"
done
```

### 可选的本机模型测试

先确认本机默认接口和模型可用。以下命令使用合成输入，可能花费实际推理时间。模型评估结果会随模型、参数和机器负载变化。不要将其当作对所有场景的准确率承诺。

```bash
.build/debug/DeepDarkDive --verify-panels
.build/debug/DiveProbe --check-layers
.build/debug/DiveProbe --task-replay --guards
```

`--verify-capture`、`--verify-play` 与 `--verify-input` 仅供调试版自建测试窗口使用，涉及相应系统权限。`--verify-input` 会实际激活测试窗口并发送测试输入。请在独立测试环境中使用。不要把实际观察数据或包含隐私的调试输出提交到仓库。

### 用真实面板验收启动与持续观察

日常验收只需一个已有窗口。使用本机模型，查看面板的目标、有效模式及逐轮回看里的真实结果。

| 场景 | 验收标准 |
| --- | --- |
| 选「整个桌面 → 后台操作」，用自然语言要求逐项查看已有应用里的信息 | 连接正确的进程，显示后台观察，首条反馈能与窗口内容核对。前台不变，没有按键或按钮操作 |
| 把应用名换到句末，去掉标点再开始 | 仍选中同一目标，保留原句，不要求用户改成固定句式 |
| 要求查看不存在的应用 | 提示无法确认目标，不启动其他应用，不采集其他窗口 |

改动涉及前台启动、同名选择或真实操作时，再单独验证相应场景。不要向日常使用的应用发送测试输入。

调试版的 `--verify-capture` 另用两个重叠的原生窗口验证窗口隔离、静止与更新、隐藏恢复及关闭。在具备辅助功能权限时，还会验证能读到长列表末尾的详情。它只使用自建的窗口，不替代上面的面板实测。

## 从启动器进入后台观察

先配置应用并退出，再把**已打开应用的完整名称**传给 `--observe-app`，通过标准输入提供一次性 UTF-8 指令。请将示例中的名称替换为目标在本机的实际名称。

```bash
printf '%s\n' '有新错误时提醒我。' | \
  "/Applications/Deep Dark Dive.app/Contents/MacOS/DeepDarkDive" --observe-app "示例应用"
```

此入口仅能启动指定应用的后台只读观察。它会显示菜单栏指示与实时浮窗，不会启用操作。找不到唯一目标、输入为空、参数错误或已有实例时不会启动第二个任务。终端会显示状态信息。含敏感内容的指令应通过面板或上游程序的管道提供，避免写入 shell 历史。
