# Space Tempo

Space Tempo 是一个调节 macOS 桌面切换节奏的菜单栏应用。正常档以固定 60 Hz 的系统动画为基准，慢速档以 ProMotion 原生动画为基准，快速档缩短收尾。

使用触控板横滑或 Control＋左右方向键切换桌面。高级设置可以调节收尾曲线、选择界面语言和隐藏菜单栏图标。隐藏后，从「应用程序」重新打开 Space Tempo 可以回到设置。

<img src="docs/settings.png" alt="Space Tempo 设置首页" width="464">

## 安装

从 [Releases](https://github.com/homekevin001/space-tempo/releases/latest) 下载 DMG，将其中的 Space Tempo 拖到 Applications。初次启用调速时，按应用内提示开启辅助功能权限。快捷键调速也需要输入监控权限。

应用支持 Apple 芯片 Mac，要求 macOS 14 或更新版本。普通桌面与单应用全屏共用调速逻辑。分屏布局或所需 WindowServer 接口不可用时，切换由 macOS 处理。触屏四指横滑的实际速度可能与触控板和键盘不同。

## 构建

安装 Apple 的 Xcode 命令行工具，在仓库目录执行：

```sh
bash build.sh "$PWD/Space Tempo.app"
```

使用 macOS 26 或更新的 SDK 构建可采用新版系统控件外观。使用 `.zip` 作为目标后缀可生成 ZIP。生成拖放式 DMG 需要在构建用的 Python 环境安装 `dmgbuild`。

GitHub Actions 在提交与拉取请求时检查节奏参数、动画曲线和桌面路由，并生成 Apple 芯片版 DMG。可在主分支的 Run workflow 中选择构建环境。

试用构建沿用下一正式版本号，每次递增 `CFBundleVersion`。正式版使用对应主分支提交的版本标签，并附上经过实机验证的同一个 DMG。

## 反馈

欢迎在 Issues 提供 macOS 版本、显示刷新率、输入方式与所选档位，方便复现。

## 许可证

[MIT](LICENSE)
