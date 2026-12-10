# Google OAuth 令牌中转

内置 Google Drive 客户端的 token 交换和刷新不直连 Google。桌面端自己做完 PKCE，把令牌请求 POST 到 `https://quillore.nullskymc.site/oauth/google/token`。中转补上 `client_secret` 再转给 Google。服务无状态：不存令牌，日志里也不写令牌。源码在 `Services/oauth-broker/`。自定义客户端不走这里，直连 Google。

---

## 1. 接口契约

只接受 `POST /oauth/google/token`，正文必须是 `application/x-www-form-urlencoded`。别的路径返回 404；对这个路径发 GET 返回 405；编码不对返回 415。

| 约束 | 行为 |
| :--- | :--- |
| 请求体 | 上限 **8KiB**，超出返回 413 |
| 限流 | 每个来源 IP **30 次 / 分钟**，超出返回 429 `{"error":"rate_limited"}` |
| `grant_type` | 只接受 `authorization_code` 和 `refresh_token`，其他返回 `unsupported_grant_type` |
| `authorization_code` | 必填 `code`、`code_verifier`、`redirect_uri` |
| `refresh_token` | 必填 `refresh_token` |
| `redirect_uri` | 必须是 `http` 回环：主机为 `127.0.0.1`、`::1` 或 `localhost`，带端口，不能有用户名、密码、query 或 fragment |
| `client_id` | 若客户端带了，必须与服务端配置的 id 一致，否则 `invalid_client`。不带则由服务端补上 |
| 客户端 secret | 请求里即使带了也丢弃，不转发。上游的 `client_secret` 只用环境变量里的那一份 |
| 转发字段 | 白名单：`grant_type`、`code`、`code_verifier`、`redirect_uri`、`refresh_token`，再加上服务端的 `client_id` 与 `client_secret` |
| 上游失败 | Google 的 HTTP 状态和正文原样返回。连不上上游时返回 502 `{"error":"upstream_unavailable"}` |

日志一行只记时间、`grant`、结果（拒绝原因、上游状态码，或 `unavailable`）和耗时毫秒。不记 code、verifier、refresh token 或 secret。

客户端侧：中转 429、502 或网络错误不清 refresh token。只有上游 `invalid_grant` 才清掉已存 token 并要求重新登录。`QUILLORE_GDRIVE_TOKEN_ENDPOINT` 可以改这个中转地址，只影响内置模式。

---

## 2. 部署

- **Caddy** 按站点名自动申请 HTTPS。`/oauth/google/*` 反代到本机中转进程；其余路径提供首页和 `/privacy`（`Services/oauth-broker/site/`）。
- **systemd** 单元 `quillore-oauth-broker.service`：`DynamicUser=yes`，`NoNewPrivileges`、`ProtectSystem=strict` 等限制，`MemoryMax=64M`，失败自动重启。
- 环境文件 **`/etc/quillore-oauth-broker/env`**，进程通过 `EnvironmentFile` 读取。里面是 `GOOGLE_CLIENT_ID`、`GOOGLE_CLIENT_SECRET`，以及可选的 `GOOGLE_TOKEN_URL`、`BROKER_HOST`、`BROKER_PORT`。文件由 root 持有，权限保持 **0600**。单元文件本身不改这个权限。
- 换密钥：改 env 里的值，然后 `systemctl restart quillore-oauth-broker`。不要把密钥写进仓库或文档。

首页说明 Quillore 是本地优先的文献库。`/privacy` 写明只申请 `drive.file`、令牌只在用户自己的 Mac 上、中转不保存令牌。
