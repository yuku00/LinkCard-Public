# LinkCard 0.9.4 · build 30

LinkCard 是使用 SwiftUI、UIKit、CoreNFC 与 CoreBluetooth 的 iOS 应用，用于卡片内容排版、预览、本地管理及受支持设备的连接。应用最低部署目标为 iOS 16。

本目录提供应用源码、原创几何图标、Xcode 工程与共享 scheme、真实单元/UI 测试，以及构建所需的 Reference 和 Tools。没有附带开发者证书、描述文件或第三方 SDK 二进制。

## 0.9.4 本地卡包

点卡面管理分类、标签、收藏、置顶、备注、图标和颜色。在“查看与编辑”中展开文件结构，查看布局候选及 NDEF 文本或 URI 预览。批量导出分享原始文件。旧版记录兼容，原数据不自动重写。

卡包锁默认关闭。开启后退到后台重新锁定，未保存的编辑会关闭。系统身份验证允许设备密码回退，仅限制应用内访问。整库 JSON 备份含明文数据，最多 1000 份，原始数据合计 8 MiB，归档 16 MiB。请仅恢复自己的可信备份。恢复保留已有同 ID 同内容的本地资料，有同 ID 不同内容时整批取消。完整性校验不验证文件来源。

## 0.9.3 的设备和卡包功能

在设备页连接兼容的 NFCPRO，单击“识别卡片”仍然只做 ISO 14443A 寻卡。单击“读取 NDEF 标签”可尝试读取自有 NTAG213、215、216 的标准数据区，容量分别为 144、496、872 字节。可保存数据区或文本到本地卡包。卡包可分页查看、另存修改副本、比较原始字节和跳转差异。

仅支持空白布局或单条 UTF-8 文本的写入。确认覆盖后重新检查目标、原数据、型号和锁定配置，先写空记录，再写内容，最后提交长度并回读核对。保持单张标签静止，勿退后台。中断可能丢失旧内容，先备份。未提供任意转储写卡、受保护扇区访问、门禁凭据复制或云端同步。

协议依据为 [NXP NTAG21x](https://www.nxp.com/docs/en/data-sheet/NTAG213_215_216.pdf) 与 [PN532 用户手册](https://www.nxp.com/docs/en/user-guide/141520.pdf)。真实硬件兼容性尚待验证。

## 快速检查

```sh
python3 Tools/validate_project.py
python3 -m unittest discover -s Reference -v
```

以上仅验证结构、参考模型及源码契约，不代表 Swift 编译、真实 UI 或硬件验证通过。

## 构建

完整步骤、运行条件、严格验收条件与公开产物范围见 [BUILDING.md](BUILDING.md)。GitHub Actions 仅允许手动 `workflow_dispatch`；不会在 push 或 pull request 时自动构建。

Release IPA 采用 ad-hoc 签名，不使用开发者证书或仓库 secrets。ad-hoc 签名不等于 Apple provisioning、正常签名分发或 CoreNFC 授权，也不保证 TrollStore 安装与真实设备兼容性。

## 验收状态

这个源码包不是成功构建证明。只有完整工作流成功、native unit 通过、四项 fullApp 全部通过且零失败/零跳过、严格 gate 通过，才可称为该次 CI 验证通过。没有运行的测试必须记为未运行。模拟器验证不能替代真实设备验收。

## 许可与来源

代码采用 GPL-3.0-or-later，见 [COPYING](COPYING)。公开协议参考、第三方归属及分发边界见 [NOTICE.md](NOTICE.md)。分发修改版或二进制时请履行 GPL 对应源码与说明义务。
