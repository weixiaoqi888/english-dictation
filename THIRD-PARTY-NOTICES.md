# 第三方及系统组件

- 本项目没有SwiftPM远程依赖，没有随源码附带第三方框架或完整词典数据库。
- SQLite通过macOS系统库链接；SQLite官方声明其核心软件为公有领域：https://www.sqlite.org/copyright.html 。本仓库只有系统头文件桥接，没有复制SQLite实现。
- Swift/Apple SDK、系统框架、语音及Dictionary Services由开发工具或操作系统提供，各自权利及许可保持不变。MIT仅适用于本项目有权授权的原创内容，不授权重新分发系统词典/语音数据。测试中的少量合成或短句回归样例不是词典语料库。
- 图标是本项目用CoreGraphics/CoreText生成的黑底白色S栅格图。生成脚本使用本机Helvetica Neue Medium；仓库和App不包含字体文件或可复用字形库。字体及系统内容不属于本项目MIT授权范围。
- macOS许可参考：https://www.apple.com/legal/sla/docs/macOSTahoe.pdf （Fonts及系统内容条款）。
- MIT标准文本：https://opensource.org/license/mit 。
