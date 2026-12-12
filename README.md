# English Dictation V1.1

原生 macOS 英语听写工具，支持单词、短语与固定表达。数据保存在本机，无账号、云同步或付费API。

A native macOS English dictation app with local learning progress, CSV import, full backup/restore, and on-device dictionary examples and speech. No cloud account or online API is required.

## 中文使用指南（新手推荐）

- [在线阅读中文使用指南](USER_GUIDE.md)
- [下载Word版使用指南](https://github.com/weixiaoqi888/english-dictation/raw/refs/heads/main/docs/English-Dictation-USER-GUIDE.docx)
- [下载English Dictation V1.1](https://github.com/weixiaoqi888/english-dictation/releases/tag/v1.1)

使用指南以Markdown版为母本，Word版为方便下载阅读的派生版本。

## 功能

- 每轮最多30题，先听后答；提交后展示判题、差异和系统词典。
- 自动选取本机词典的合适例句：例句一次，再朗读目标词三次。反馈页可分别重播例句和单词。
- A为未作答，B为待巩固错词，C为已答对；B组连续答对两次进入C，再答错则清零连续正确次数。
- 保存已提交记录和未完成会话；未提交草稿不保存。
- 学习统计支持7/30/90天及全部，包括答题次数、正确率与完成轮次。
- 当前B组错词列表按全部历史累计错误次数排序，可搜索及切换字母排序；不随统计时间范围过滤。
- 词库管理、CSV导入/导出、完整学习数据备份与恢复。

## 安装

在本仓库的 **Releases → v1.1** 下载 `English-Dictation-1.1-universal-public.dmg`。要求macOS 14及以上；Universal包包含Apple Silicon和Intel架构。

1. 更新前建议通过App创建完整备份，然后正常退出旧App。
2. 打开DMG，将 `English Dictation.app` 拖到“应用程序”。
3. 推出DMG，从“应用程序”启动。首次使用时按提示创建学习库。

安装包目前只有本地ad-hoc签名，**未经过Apple公证**。下载后可能被系统拦截；不要关闭Gatekeeper、SIP或全局安全设置。请记录提示并反馈问题。

## 导入与练习

导入UTF-8 CSV，至少包含 `word` 表头，例如：

```csv
word
shadow
apple
It's a piece of cake
```

用户不必提供例句。导入前检查预览并确认拼写；已有词不会被覆盖。开始练习后听音输入，提交后查看反馈并手动进入下一题。反馈默认保持安静。

系统词典覆盖率和内容因机器而异，**例句不保证100%覆盖**。查询超过2秒、无词典或无法可靠识别例句时，只播放单词。有效导入例句继续兼容。当前进程同题固定选句，退出后不追溯上次实际播放的例句；“开始朗读确认”不代表已完整播放。

## 数据安全、备份与恢复

正式学习数据位于：

```text
~/Library/Application Support/EnglishDictation/learning.sqlite
```

请不要手工移动、替换、删除数据库或其辅助文件。

在“词库管理 → 完整学习数据备份与恢复”创建 `.edbackup` 文件夹，完整保存该文件夹。备份包含词库、内容、学习记录、A/B/C状态及已保存的未完成会话。CSV导出只保存拼写，不能替代完整备份。

恢复会整体替换当前学习库，不会合并新旧数据。恢复前验证备份、要求确认，并自动保留原库保护备份。当前库存在未完成练习时需先完成该轮才能恢复。操作失败时保留提示和备份，不自行删除恢复记录。忙碌时不要退出App。

## 已知限制

- Intel真机及所有支持的macOS版本没有逐一验证，Universal构建成功不等于全平台实机验证。
- 极少数语音失效的原始根因仍未知，不能保证已经根除。若提示通道未恢复，等待当前操作结束，使用专用正常退出入口，确认退出且无残留声音，再手动重开继续练习。返回首页不会重置语音通道。
- 词典和语音由macOS提供；本项目不分发词典数据库、语音包或字体文件。
- 完整备份请自行妥善保存，软件没有云端备份。

## 从源码构建

需要macOS、完整Xcode和Swift 6工具链；脚本默认Xcode路径为 `/Applications/Xcode.app/Contents/Developer`。没有SwiftPM远程依赖。

```bash
bash scripts/build-release.sh
```

输出在新建的 `evidence/release-*` 目录，脚本不启动App。`scripts/build-app.sh` 用于Debug构建；`scripts/test.sh` 使用独立合成测试根，测试及可选真实系统检查需要本机适当环境。不要对真实学习库运行测试。`RecoveryProbe` 是数据库测试辅助目标，不打包进正式App。

图标及生成脚本位于 `Resources/` 和 `scripts/generate-app-icon.*`；字体只用于本机绘制，发布的是栅格图标。

## 许可

项目原创代码按 [MIT License](LICENSE) 提供；系统组件、词典内容和字体不因此转为MIT许可，见 [第三方说明](THIRD-PARTY-NOTICES.md)。
