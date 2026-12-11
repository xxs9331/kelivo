# 定制手机版本更新

从 `1.3.1+89` 开始，Kelivo Sync Test 使用自己的更新服务器：
`https://sync.swlyes.top/updates/update.json`。正式包和其他平台仍使用原有官方通道。

## 手机

### 1.3.5+133

精力小组件支持一行四格和一行五格（Android 的宽×高记法为 4×1、5×1）。
默认添加为四格宽，长按小组件后拖动左右边框可调整为五格；高度保持一行。
部分桌面若仍缓存旧尺寸限制，可移除小组件后重新添加。

第一次覆盖安装 89 版，保持 `com.psyche.kelivo.sync` 包名和原签名。
以后打开软件时，若“显示更新”开启，会自动检查；发现新构建后在应用内下载、
校验并唤起 Android 安装器。首次需要允许 Kelivo 安装应用，每次需确认系统“安装”。
也可进入“设置 → 关于 → 检查更新”手动检查和重试。聊天侧栏的更新提示也可以
直接触发应用内下载与安装。

覆盖更新保留应用数据目录，包括 `<appData>/environment/rootfs`、工作区、聊天缓存
和配对配置。更新文件仅存入应用临时目录的 `updates` 子目录；不要先卸载应用或
清除应用数据。正在执行的 Linux 进程会随应用升级停止，环境文件保留。

下载失败可重试；完整包通过大小和 SHA-256 校验后才交给安装器。Android 再检查
包名和构建号，系统负责验证覆盖安装的签名。已校验缓存包重试时无需重新下载。

## 发布

在这台 WSL 上，按顺序完成定向测试、静态分析和 APK 构建。以下命令在项目根目录运行，复用现有依赖，从 `pubspec.yaml` 读取版本。构建进程组最多使用 6 GiB 内存、256 MiB 交换空间和两个核心的 CPU 时间。

```sh
kelivo_tools_dir=/home/lenovo/.local/share/kelivo-tools
systemd-run --user --unit=kelivo-sync-apk --wait --pipe --collect --same-dir \
  -p MemoryHigh=5G -p MemoryMax=6G -p MemorySwapMax=256M -p CPUQuota=200% -p Nice=10 \
  --setenv="ANDROID_HOME=$kelivo_tools_dir/android-sdk" \
  --setenv="JAVA_HOME=$kelivo_tools_dir/jdk/usr/lib/jvm/java-21-openjdk-amd64" \
  --setenv=JAVA_TOOL_OPTIONS=-XX:ActiveProcessorCount=2 \
  '--setenv=GRADLE_OPTS=-Dorg.gradle.daemon=false -Dorg.gradle.workers.max=1 -Dorg.gradle.parallel=false -Dorg.gradle.jvmargs=-Xmx1536m' \
  "$kelivo_tools_dir/flutter/bin/flutter" build apk --no-pub --release \
  --split-per-abi --target-platform android-arm64 -Pkotlin.compiler.execution.strategy=in-process \
  -Pkelivo-sync-release=true -Pforce-version-code-ignoring-abi=true
```

发布构建后，手机会在更新清单中发现新版本。

```sh
python3 tool/publish_mobile_update.py \
  --apk build/app/outputs/flutter-apk/app-arm64-v8a-release.apk \
  --notes '填写这个版本实际完成的修改'
```

构建号必须递增。发布工具验证 APK 包名和当前签名证书，自动上传到
`oss://xxs-apk/updates/`，然后通过 `https://download.swlyes.top/updates/` 完整
下载校验大小与 SHA-256，成功后才在原服务器原子替换更新清单。拒绝降级发布，以及用
同一构建号替换不同内容。没有修改完成的新版本时不应仅为演示更新而发布空构建。

90 版及之后的手机支持 OSS 下载域名。发布 90 版时加 `--bootstrap`，同时在旧
服务器保留一份过渡 APK，清单指向旧域名，89 版仍可自动升级。也可直接从 OSS
链接覆盖安装 90 版。后续版本不加此参数，APK 只自动上传到 OSS，清单仍在原服务器。

发布文件可以公开读取，不包含聊天、设备 token、配对码或模型密钥。
Nginx 仅允许该目录内的已发布 APK
文件名和 `update.json`，禁止读取临时上传文件，并设置 `Cache-Control: no-store`。
OSS 的版本 APK 使用不可变文件名和长缓存，禁止覆盖不同内容的同名包。

运行脚本需要当前 WSL Android build-tools、服务器 SSH 权限和 ossutil 2.4.0。
上传凭据用 OSS 环境变量或 `OSSUTIL_CONFIG_FILE` 指定的配置文件，不能放进
源码、APK、发布目录或命令行参数。RAM 发布用户只授予 `xxs-apk/updates/*`
的 `oss:PutObject` 权限；手机使用公共读，不携带上传凭据。

当前 WSL 的凭据配置文件是 `/home/lenovo/.ossutilconfig`（权限 600），填写
`accessKeyID`、`accessKeySecret`，地域保持 `cn-beijing`。发布用户的自定义授权策略：

```json
{
  "Version": "1",
  "Statement": [{
    "Effect": "Allow",
    "Action": ["oss:PutObject"],
    "Resource": ["acs:oss:*:*:xxs-apk/updates/*"]
  }]
}
```

Release 构建通过 `kelivo-sync-release` 保持 `.sync` 包名和既有调试签名，
同时使用正式编译优化；这不是切换到官方包或重新生成签名。
Release 构建保留默认 pub/tooling 步骤，让 Flutter 重新生成不含开发插件的注册文件。

实际 APK 构建、签名与清单校验通过后才可称为已发布。

WSL 无法连接服务器 SSH 而 Windows 可以连接时，发布命令前设置
`KELIVO_PUBLISH_SSH=/mnt/c/Windows/System32/OpenSSH/ssh.exe`。
发布文件通过 SSH 标准输入传输，无需转换 WSL 临时目录路径。
OSS 上传使用 `--proxy env`，沿用 `HTTP_PROXY` / `HTTPS_PROXY` 的网络配置。
若 `NO_PROXY` 排除了阿里云域名且直连不可用，在本次发布命令前使用
`env -u NO_PROXY -u no_proxy`，无需更改全局网络设置。
