# TextMark（荧光标记）

图片标注工具：OCR 荧光笔、矩形、箭头、文字、模糊、聚光灯、序号。
Objective-C / UIKit，部署目标 iOS 15.0，Bundle ID `com.jack.textmark`
（共享扩展 `com.jack.textmark.share`）。

## 云端编译

GitHub Actions（macos-latest，官方 Xcode + iPhoneOS SDK）自动编译：
push 到 main 或手动 Run workflow，产物 `TextMark-unsigned.ipa`
在构建的 Artifacts 里下载，下载后用自己的自签工具签名安装。

本地构建脚本 `build.sh` 只依赖 Xcode 自带 clang，无需 Theos。
图标以 base64 文本存放在 `Resources/*.png.b64`，构建时解码。
`Makefile` / `control` 是旧 Theos 构建的参考文件，云端构建不用。
