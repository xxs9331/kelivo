# Kelivo 自托管聊天服务

单用户、自托管对话、消息与附件。配对后服务器是聊天的唯一权威，本地 SQLite 仅作缓存。
每个配对设备均能查看全部聊天数据并撤销设备。正文与附件没有端到端加密；公网使用 HTTPS。
模型生成仍在 Kelivo 或 DSH 当前运行的设备上执行。

## WSL

```sh
go test -race ./...
go build -o kelivo-sync .
./kelivo-sync -db data/sync.db
# 第二个终端：生成一个 5 分钟有效、一次性的配对码
./kelivo-sync -db data/sync.db pair-code
```

默认仅监听 `127.0.0.1:8787`。Android 真机联调需 HTTPS 反代；HTTP 仅允许明确启用的本地开发模式，不用于公网。

## HTTPS 部署

在 `.env` 中填写 `SYNC_DOMAIN=sync.example.com`，域名解析指向服务器，然后运行：

```sh
docker compose up -d --build
docker compose exec sync /kelivo-sync -db /data/sync.db pair-code
```

只有手机时，可事先生成并保存一个长期配对码，在手机同步设置中填写服务器地址
和该码即可配对，无需电脑生成临时码，也不需要更新手机软件：

```sh
docker compose exec sync /kelivo-sync -db /data/sync.db recovery-code
# 关闭长期配对码
docker compose exec sync /kelivo-sync -db /data/sync.db revoke-recovery-code
```

长期配对码为 256 位随机凭据，可重复使用、不自动过期，服务器仅保存哈希。
按登录密码保管；持有者可以连接并读取聊天。重新运行 `recovery-code` 会使旧码失效，
已有设备的登录不受影响。临时配对码继续独立保持 5 分钟、一次性。
未配对的手机不能匿名获取配对码；已配对手机可在同步设置中“显示配对二维码”，
生成临时码给其他设备连接。

若构建机无法连接 `proxy.golang.org`，先运行
`docker compose build --build-arg GOPROXY=https://goproxy.cn`，再启动服务。

数据存在 Docker volume `sync_data`。附件目录为 `/data/sync.db.assets`，必须与数据库一起备份。
备份使用 SQLite `.backup` 加附件目录，或停服务后备份卷，不能单独复制正在写入的 `sync.db`。

## 服务器权威协议

- `POST /v1/chat/activate` 将现有服务切换为服务器权威模式，并为旧消息补齐顺序。随后旧的 `POST /v1/changes` 被永久拒绝；所有设备必须升级。
- `POST /v1/chat/commit` 接收 `changeId` 和 `records`。每条记录带 `kind/id/baseSeq/deleted/payload`；`baseSeq=0` 表示新建。服务器在同一事务内检查版本、父会话和载荷，再生成时间与递增版本。任何版本冲突均返回 409，整批不写入。
- 回执 `records` 返回提交后的完整记录。幂等键按设备隔离；重试原请求返回同一回执，同键不同正文返回 409。回执不能推进拉取游标。
- `import:true` 仅补入不存在的 ID，已有数据以服务器为准。旧协议的附件占位允许补回已上传附件，保留服务器正文。首次迁移前客户端创建 `before-server-chat.sqlite`。
- 会话删除在服务器内级联删除消息；删除后的 ID 不能复活。
- `GET /v1/changes` 分页读取权威变化；`GET /v1/events` 用 SSE 通知新游标。设备不再上传离线合并副本。
- `PUT/GET /v1/assets/{sha256}` 需设备认证，单附件上限 32 MiB，服务器验证哈希。消息只引用 `kelivo-asset:<hash>`，不保存设备文件路径。
- 单记录载荷上限 1 MiB，整个提交上限 16 MiB / 10000 条；客户端首次导入按 500 条分页。模型密钥与设备权限不上传。

完整客户端行为、迁移和验证见 [SERVER-CHAT.md](../docs/sync/SERVER-CHAT.md)。

## 历史同步协议（切换后停用）

- M1 只接受 `conversation`/`message`。删除直接为同 kind 的 `deleted: true` 记录，永久保留；不另发重复 tombstone wire record。
- push 回执 `superseded[].winner` 含完整胜出记录。客户端不能以 push 回执推进 pull 游标。
- 同版本/同正文为 no-op。落败请求不分配空的 sequence；仅实际胜出变化进入 changes。
- 幂等键按 `(deviceId, changeId)` 隔离，并拒绝相同键不同内容。
- pull 不过滤 kind（M1 全范围同步）。首次同步从 cursor=0 分页拉取，沿用同一崩溃恢复逻辑。
- 会话删除不允许旧 ID 复活；恢复需新建 ID。配对码只存 SHA-256 哈希，token 亦只存哈希。
- 单 payload 最大 1 MiB，单批最大 500 条，整个请求最大 16 MiB。

数据库 schema 版本为 1，当前无历史版本迁移。后续变更须先使用 SQLite 一致快照备份，再执行事务迁移；当前程序拒绝更高版本库。
