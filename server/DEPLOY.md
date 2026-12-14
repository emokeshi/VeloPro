# VeloPro 服务端部署说明

`server/` 是 VeloPro 的可选自建后端，基于 **FastAPI + SQLite WAL + gzip 轨迹文件**，默认监听 `8765` 端口（Docker Compose 容器名 `velopro-sync-server`）。

所有骑行数据按请求头 `X-User-Id` 分目录隔离存放在 `data/users/<user_id>/` 下（包含 `velopro.db`、压缩轨迹 `tracks/*.json.gz` 以及自动轮转保留 7 天的 `backups/` 热备份）。不需要云端同步或 AI 复盘时，可以完全不部署本服务，iOS App 默认支持纯本地运行。

> 注意：线上同步代码时请务必保留服务器上的 `.env` 与 `data/` 目录，不要覆盖或清空。

---

## 1. 同步服务端代码到服务器

在项目根目录使用 `rsync` 同步（排除 `.env`、`data/` 及本地缓存）：

```bash
rsync -avz --delete \
  --exclude '.env' \
  --exclude 'data/' \
  --exclude '.venv/' \
  --exclude '__pycache__/' \
  --exclude '.pytest_cache/' \
  -e "ssh -i ~/.ssh/your-key.pem" \
  server/ ubuntu@<YOUR_SERVER_IP>:/opt/velopro-server/
```

SSH 登录并进入部署目录：

```bash
ssh -i ~/.ssh/your-key.pem ubuntu@<YOUR_SERVER_IP>
cd /opt/velopro-server
```

---

## 2. 端口与反向代理

- 如果直接通过端口访问，请在云服务器安全组或系统防火墙放行 `TCP 8765`。
- 如果有域名，建议在 Nginx / Caddy 后配置 HTTPS 反向代理到 `127.0.0.1:8765`（例如 `https://your-domain.example.com`），再将该地址填进客户端 `Config/Secrets.xcconfig` 的 `VELOPRO_SERVER_BASE_URL`。

---

## 3. 配置环境变量 `.env`

首次部署时从模板复制并编辑 `.env`（密钥可用 `openssl rand -hex 24` 生成）：

```bash
cp .env.example .env
chmod 600 .env
```

各字段含义见 `server/.env.example`：

- `VELOPRO_API_KEY`：iOS 客户端访问 `/api/*` 的同步密钥（与 `/admin` 权限隔离，不能用于登录后台）。
- `ADMIN_PASSWORD`：Web `/admin` 管理后台独立登录密码；留空时后台接口默认关闭并返回 `503`。
- `LLM_*`（可选）：OpenAI 兼容接口配置，用于骑行详情页的 AI 复盘分析，支持主/备模型回退。
- `DASHSCOPE_API_KEY`（可选）：阿里云百炼 CosyVoice 语音合成密钥；未配置时客户端自动回退 iOS 本地 `AVSpeech`。

### 常见 OpenAI 兼容模型配置示例

- **智谱 BigModel**：
  ```env
  LLM_API_BASE=https://open.bigmodel.cn/api/paas/v4
  LLM_API_KEY=your-bigmodel-api-key
  LLM_MODEL=glm-4.7-flash
  LLM_FALLBACK_MODEL=glm-4-flash-250414
  LLM_THINKING_MODE=disabled
  ```
- **DeepSeek**：
  ```env
  LLM_API_BASE=https://api.deepseek.com/v1
  LLM_API_KEY=your-deepseek-api-key
  LLM_MODEL=deepseek-chat
  LLM_FALLBACK_MODEL=deepseek-chat
  ```
- **阿里云百炼（OpenAI 兼容模式）**：
  ```env
  LLM_API_BASE=https://dashscope.aliyuncs.com/compatible-mode/v1
  LLM_API_KEY=your-dashscope-api-key
  LLM_MODEL=qwen-plus
  LLM_FALLBACK_MODEL=qwen-turbo
  ```

---

## 4. 启动服务

### 方式 A：Docker Compose（推荐）

```bash
cd /opt/velopro-server
docker compose up -d --build
docker compose logs -f --tail=100
```

### 方式 B：Python 虚拟环境直接运行（本地调试）

```bash
cd /opt/velopro-server
chmod +x run.sh
./run.sh
```

---

## 5. 验证服务状态

```bash
# 1) 未带密钥请求健康检查，应返回 401
curl -i https://your-domain.example.com/api/health

# 2) 携带正确 X-API-Key，应返回 {"status":"ok"}
curl -i -H "X-API-Key: $VELOPRO_API_KEY" https://your-domain.example.com/api/health

# 3) 访问 Web 管理后台（使用 ADMIN_PASSWORD 登录）
curl -i https://your-domain.example.com/admin
```

服务端跑通后，在 iOS 工程的 `Config/Secrets.xcconfig` 中填入 `VELOPRO_SERVER_BASE_URL` 与 `VELOPRO_SYNC_API_KEY` 并重新编译即可。客户端会在 Keychain 中自动生成并维护独立的 `X-User-Id`，也可以在 App 内的 **设置 → 云端同步** 查看或切换同步 ID。
