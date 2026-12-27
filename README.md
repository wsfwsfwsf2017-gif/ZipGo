<img src="Resources/ZipGo.svg" width="72" height="72" alt="">

# ZipGo

ZipGo 是一款轻量的 macOS 压缩和解压工具。可以直接用访达右键菜单处理文件，也可以拖入主窗口，或通过命令行让脚本和 AI 调用。

[下载最新版](https://github.com/wsfwsfwsf2017-gif/ZipGo/releases/latest) · [历史版本](https://github.com/wsfwsfwsf2017-gif/ZipGo/releases) · [更新记录](CHANGELOG.md)

<img src="docs/ZipGo.png" width="520" alt="ZipGo 主窗口，显示访达菜单开关、解压与压缩选项及文件拖放区">

## 主要功能

- **后台处理**　从访达原地压缩或解压，成功时不弹窗。需要密码或遇到错误时才显示提示。
- **自动排队**　从访达右键或「打开方式」连续发起的操作按顺序执行。可以查看等待项、移除单项或停止全部任务。
- **智能解压**　每个压缩包只有一个顶层项目时直接解出，多个项目时放入以压缩包命名的文件夹。目标重名时自动编号，保留原文件。
- **格式与加密**　支持解压 ZIP、7z、RAR、TAR、TAR.GZ 和 TGZ。可创建 ZIP 和 7z。加密 ZIP 使用 AES-256，密码限 1–99 个可打印 ASCII 字符。加密 7z 支持中文密码并隐藏包内文件名。
- **命令行**　支持从 JSON 清单批量压缩文件，返回实际输出路径和逐项错误，主程序退出后也能使用。

## 系统要求

搭载 Apple Silicon 的 Mac，运行 macOS 14 或更新版本。

## 下载与安装

1. 从 [GitHub Releases](https://github.com/wsfwsfwsf2017-gif/ZipGo/releases/latest) 下载 DMG 或 ZIP，以及同一版本的 `SHA256SUMS.txt`。在下载目录运行 `shasum -a 256 文件名`，将结果与清单中对应的值核对。
2. 打开 DMG，将 ZipGo 拖到「应用程序」后推出映像。使用 ZIP 时，解压后将 ZipGo 移到「应用程序」。更新前请先完成任务并退出旧版，再替换同名应用。
3. 首次打开 ZipGo，点击「启用访达菜单…」，在系统设置中启用扩展。未启用扩展时，仍可使用主窗口及压缩包的「打开方式 → ZipGo」。

安装包使用临时签名，未经过 Apple 公证。若 macOS 拦截首次启动，请先确认下载来源和校验值，再按 [Apple 的说明](https://support.apple.com/102445) 在「隐私与安全性」中选择「仍要打开」。

## 常用操作

| 访达右键菜单 | 操作 |
| --- | --- |
| 解压到此处 | 逐包解压到压缩包所在的文件夹。通过「打开方式 → ZipGo」也可执行。 |
| 解压到… | 选择输出文件夹，批量解压只选一次。 |
| 在此压缩为 ZIP | 单选 `报告.v2.pdf` 得到 `报告.v2.zip`。在「材料」文件夹中多选得到 `材料.zip`。 |
| 压缩为… | 选择 ZIP 或 7z，修改名称、输出位置或设置密码。 |

跨文件夹选择或从只读磁盘输出时，请用带省略号的命令选择可写目录。也可以将项目拖入主窗口，查看完整路径和失败详情。关闭主窗口会隐藏程序坞图标，正在进行的任务会继续。

**管理批量任务**　一次多选算一批。「跳过此包」继续同批下一包，「取消本批」保留后续任务。点击「等待 N 项」可移除等待项，或确认「停止全部」。已完成的文件会保留，退出应用后不会恢复队列。

**文件属性**　解压时保留普通隐藏文件和来源压缩包的下载隔离标记。仅清理根目录的 `.DS_Store` 文件和确认为纯 AppleDouble 元数据的 `__MACOSX` 目录。只读属性取决于压缩格式和目标卷，资源叉和自定义扩展属性可能丢失。

**命令行与 AI**　以下示例使用应用内置的命令，无需单独安装。

```sh
zipgo=/Applications/ZipGo.app/Contents/Helpers/zipgo
"$zipgo" --help
"$zipgo" compress -- "报告.pdf"
"$zipgo" extract -- "报告.zip"
"$zipgo" compress --format 7z --name 材料 --files-from "清单.json"
```

`--files-from` 读取 UTF-8 JSON 路径数组，例如 `["材料/报告.pdf", "材料/数据.xlsx"]`，不能与文件参数混用。相对路径以命令运行目录为准，跨目录输入须用 `--to` 指定已有文件夹。密码通过 `--password-stdin` 从标准输入读取，解密时每次指定一个压缩包。

压缩和解压命令向标准输出写入一个 JSON 对象。可从 `results` 读取每项的 `output` 或 `error.code`。退出码 `0` 表示全部成功，`1` 表示部分或全部失败，`2` 表示参数错误。

## 本地构建

在安装了 Swift 6.4 或更新版本工具链的 Apple Silicon Mac 上运行以下命令。脚本会下载并校验官方 7-Zip 引擎及对应源码。

```sh
./Scripts/test.sh
./Scripts/build-app.sh
```

应用生成于 `dist/ZipGo.app`。使用 `./Scripts/package-release.sh vX.Y.Z` 打包并校验 DMG 和 ZIP，标签须与 `Scripts/Info.plist` 中的版本一致。

## 许可证

ZipGo 使用 [MIT 许可证](LICENSE)。App 随附 7-Zip 的版权声明、LGPL 全文和对应源码。详见 [第三方声明](Resources/ThirdPartyNotices.txt) 和 [测试样本说明](Tests/ZipGoTests/Fixtures/README.md)。
