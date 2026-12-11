# 定制版合并官方 v1.3.5

合并目标为官方稳定标签 `v1.3.5`（`a03255cb8ae093547b98a0a27793dd37da9f740e`），不包含其后的 master 提交。原开发目录 `/home/lenovo/projects/kelivo` 保留；集成在 `integrate/upstream-1.3.5` 分支、`/home/lenovo/projects/kelivo-upstream-1.3.5` 工作目录进行。

## 保留与接入

- 保留服务器权威聊天同步、DSH 协议、语音通话、手机控制、系统分享导入和定制版更新入口。
- 接入官方上下文压缩、交互界面、模型适配及桌面改进，沿用各功能的原有开关和权限。
- 语音对话仍走自己的快慢模型流程，不自动触发普通聊天的上下文压缩请求。
- 新工具结果同时支持新版 `ClientToolResult` 与文本结果；手机控制只记录必要诊断，不将屏幕正文写入通话诊断历史。
- 同步写入与交互界面共用提交队列；排队后仍保留定时任务的重试、取消和写入权限上下文。

## 数据与同步边界

数据库版本为 **6**：原定制版版本 4 的同步表、官方版本 5 的交互界面状态表均保留；版本 1–5 通过已发布快照逐步升级。旧快照不修改，版本 6 另存快照。安装低版本客户端不能直接读取升级后的数据库。

聊天同步新增引用、上下文边界/压缩操作记录；断网写入立即回滚本地结果，未确认请求仍按原协议保存并在恢复连接后使用同一 changeId 重试。操作中断后的回执恢复不会重复追加同一次变更。

压缩配置、模板、自动运行控制、交互界面输入/视图状态以及设备工具授权仍留在本机。设备路径、工作区绑定和工具授权不会随聊天复制。新增上下文操作需要配对客户端都升级后使用；旧客户端和 DSH 尚未实现这些操作的语义，不应依赖它们执行相同的压缩边界。

Windows 的 `KELIVO_SYNC_TEST=true` 构建继续使用独立 `sync-test` 数据目录和本地偏好前缀，不参与正式版数据目录迁移。Android 测试包继续使用 `com.psyche.kelivo.sync` 和原签名。

## 测试包

版本 **1.3.5+108**，高于当前更新源的 1.3.1+107。只构建本地测试包；本次合并不修改服务器、GitHub 远端或在线更新清单。

```sh
JAVA_HOME=/home/lenovo/.local/share/kelivo-tools/jdk/usr/lib/jvm/java-21-openjdk-amd64 \
ANDROID_HOME=/home/lenovo/.local/share/kelivo-tools/android-sdk \
flutter build apk --release --split-per-abi --target-platform android-arm64 \
  --build-name 1.3.5 --build-number 108 \
  -Pkelivo-sync-release=true -Pforce-version-code-ignoring-abi=true
```

## 验证记录

- 主项目静态检查通过。按用户要求停止全量 Flutter 回归，未将中断的运行记为通过。
- 随后单并发定向复测 8 个文件，108 项全部通过，无失败或跳过，测试耗时 1 分 13 秒。覆盖同步抢占与重试、真实同步服务、配置隔离、备份取消、MCP 会话、迁移界面、录音和语音 API；本轮未修改产品代码。
- markstream 静态检查及全部 352 项测试通过。
- 同步服务 `go test -race ./...` 通过；真实服务同步、重试、写入权限及语音 API 定向回归全部 24 项通过。
- Android 原生单元测试 333 项通过；四个翻译目标语言均无待同步条目。
- Android arm64 release APK 构建通过，包名、版本和原签名校验通过；构建输入中的 1195 个产品 Dart 文件与当前源码一致。
- APK 大小为 44003810 字节，SHA-256 为 `7f1521e9386793cfebc3b4a73a61d948d19ccf49885824e151822edc7af7349d`。

尚未进行真机安装、跨设备手工验收及 Windows/iOS 构建；自动化回归不能代替这些验收。本次未发布更新，也未修改在线服务。
