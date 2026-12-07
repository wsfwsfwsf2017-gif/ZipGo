<img src="Resources/ZipGo.svg" width="72" height="72" alt="">

# ZipGo

ZipGo 是一款原生 macOS 压缩和解压工具，可从访达右键菜单、应用窗口或本机命令行使用。

![ZipGo 主窗口](docs/ZipGo.jpg)

## 主要功能

- 在访达右键菜单中选择「在此压缩为 ZIP」或「解压到此处」，成功时全程在后台完成。使用「压缩为…」或「解压到…」可指定输出位置。
- 在压缩包的「打开方式」中选择 ZipGo，即可解压到所在文件夹。此入口也适用于未启用访达扩展的 Mac。
- 创建 ZIP 和 7z，可设置密码。支持解压 ZIP、7z、RAR、TAR、TAR.GZ 和 TGZ。
- 批量解压时逐包处理。单项直接放入目标目录，多项放进以压缩包命名的文件夹，重名时自动编号。
- 命令行输出 JSON，方便脚本和能运行本机命令的 AI 读取实际输出路径与错误。

## 系统要求

macOS 14 或更新版本，Apple Silicon Mac。

## 下载与安装

[下载最新版](https://github.com/wsfwsfwsf2017-gif/ZipGo/releases/latest) · [历史版本](https://github.com/wsfwsfwsf2017-gif/ZipGo/releases) · [更新记录](CHANGELOG.md)

下载 DMG 和同一版本的 `SHA256SUMS.txt`，核对安装包的 SHA-256。打开 DMG，将 ZipGo 拖入「应用程序」。ZIP 版也可以解压后将 ZipGo 移到「应用程序」。

更新时先退出正在使用的 ZipGo，用新版替换「应用程序」中的同名应用，然后推出安装映像。

安装包使用临时签名，未经过 Apple 公证。若 macOS 拦截首次启动，可在确认下载来源和校验值后，按系统提示在「隐私与安全性」中选择「仍要打开」。 [Apple 首次打开说明](https://support.apple.com/102445)

## 常用操作

- 在主窗口点击「启用访达菜单…」，在系统设置中启用 ZipGo。随后在访达选中文件或压缩包，使用右键菜单。
- 在主窗口拖入或选择文件，即可压缩或解压。单选普通文件时，默认包名去掉最后一段扩展名，例如 `报告.pdf` 生成 `报告.zip`。
- 手动打开主窗口时，程序坞会显示 ZipGo。关闭窗口后图标自动隐藏，正在进行的任务继续执行。
- DMG 由 macOS 挂载并显示卷图标。要解压映像里的压缩包，可将它拖进 ZipGo 主窗口，点击「解压到…」并选择可写目录。
- 从终端或 AI 调用以下命令。使用 `--help` 查看参数、密码输入方式和退出码。

```sh
/Applications/ZipGo.app/Contents/Helpers/zipgo --help
/Applications/ZipGo.app/Contents/Helpers/zipgo compress -- "报告.pdf"
/Applications/ZipGo.app/Contents/Helpers/zipgo extract --to "/path/to/output" -- "报告.zip"
```

## 本地构建

在装有 Swift 6.4 或更新版 Xcode 工具链的 Apple Silicon Mac 上运行。脚本会下载并校验官方 7-Zip 引擎和源码。

```sh
./Scripts/test.sh
./Scripts/build-app.sh
```

应用生成于 `dist/ZipGo.app`。打包时运行 `./Scripts/package-release.sh vX.Y.Z`，参数须与 `Scripts/Info.plist` 中的版本一致。

## 许可证

ZipGo 使用 [MIT 许可证](LICENSE)。App 随附 7-Zip 的版权声明、LGPL 全文和对应源码。第三方详情见 [版权声明](Resources/ThirdPartyNotices.txt) 和 [测试样本说明](Tests/ZipGoTests/Fixtures/README.md)。
