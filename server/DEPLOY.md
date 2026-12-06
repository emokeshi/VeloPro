# VeloPro 个人骑行数据同步服务端部署指南

本服务基于 **FastAPI + SQLite WAL + gzip 轨迹文件**，独立运行在 `8765` 端口（Docker Compose 容器名 `velopro-sync-server`），与宿主机其他业务零端口、零目录冲突。全部数据按 `X-User-Id` 一人一目录隔离存储在 `data/users/<user_id>/`（含 `velopro.db`、`tracks/*.json.gz` 与保留 7 天的 `backups/` 自动热备份）。

> [!CAUTION]
> **安全与运维绝对红线**：
> 1. 唯一允许操作的远端登录账号与目录为 `user@YOUR_SERVER_IP:/opt/velopro-server/`（使用私钥 `~/.ssh/YOUR_SSH_KEY.pem`）。
> 2. 严禁触碰、重启、修改或探查宿主机上任何其他无关项目、Docker 容器、Nginx 配置、防火墙规则或数据库。
> 3. 增量同步代码时**严禁覆盖、清空或删除远端 `/opt/velopro-server/.env` 与 `/opt/velopro-server/data/`**。
> 4. 严禁将任何真实密钥或私钥明文写入仓库或文档。

---

## 1. 安全增量同步代码至腾讯云

在本地项目根目录执行 `rsync` 增量同步（严格排除 `.env`、`data/` 与本地虚拟环境/缓存）：

```bash
rsync -avz --delete \
  --exclude '.env' \
  --exclude 'data/' \
  --exclude '.venv/' \
  --exclude '__pycache__/' \
  --exclude '.pytest_cache/' \
  -e "ssh -i ~/.ssh/YOUR_SSH_KEY.pem" \
  server/ user@YOUR_SERVER_IP:/opt/velopro-server/
```

登录服务器进入部署目录：

```bash
ssh -i ~/.ssh/YOUR_SSH_KEY.pem user@YOUR_SERVER_IP
cd /opt/velopro-server
```

---

## 2. 放行端口 `8765`（仅首次初始化时）

在腾讯云控制台安全组（防火墙）规则放行入站 `TCP 8765`（个人常用网段或 `0.0.0.0/0`）；仅在全新空白主机且启用了系统防火墙时按需放行 `8765/tcp`。

---

## 3. 配置 `.env` 环境变量（首次初始化或变更密钥时）

在 `/opt/velopro-server/.env` 中写入独立强密钥（可用 `openssl rand -hex 24` 生成；**已有线上环境的 `.env` 严禁覆盖**）：

```bash
cat <<'EOF' > /opt/velopro-server/.env
# 1. 客户端同步鉴权密钥（仅用于 iOS 客户端 /api/* 同步，无法访问 /admin）
VELOPRO_API_KEY=请替换为客户端同步随机强密钥

# 2. /admin 管理后台独立密码（必填；留空时 /api/admin/* 按 Fail-closed 返回 503）
ADMIN_PASSWORD=请替换为独立的管理后台强密码
# 可选：管理后台会话签名密钥（未设置时基于 ADMIN_PASSWORD 派生，绝不复用 VELOPRO_API_KEY）
ADMIN_SESSION_SECRET=请替换为随机签名密钥
# 可选：管理后台登录失败退避秒数
# ADMIN_LOGIN_FAIL_DELAY=1.0

# 3. AI 骑行分析（Schema v4，OpenAI 兼容协议，支持按需切换主/备模型）
LLM_API_KEY=请替换为对应平台的API密钥
LLM_API_BASE=https://open.bigmodel.cn/api/paas/v4
LLM_MODEL=glm-4.7-flash
LLM_FALLBACK_MODEL=glm-4-flash-250414
LLM_MAX_CONCURRENCY=2
# 可选调优参数（默认值已适配长报告与跨平台兼容）
# LLM_REQUEST_TIMEOUT_SECONDS=45
# LLM_MAX_TOKENS=2048
# LLM_THINKING_MODE=disabled   # 仅对智谱思考模型生效：disabled / enabled / omit

# 4. 云端语音播报 TTS（阿里云百炼 CosyVoice v3-flash；未配置 DASHSCOPE_API_KEY 时返回 503，客户端自动极速回退本地语音）
TTS_PROVIDER=dashscope
DASHSCOPE_API_KEY=请替换为阿里云百炼API密钥
# 可选：百炼业务空间与模型/音色覆写（以下为默认值）
# DASHSCOPE_WORKSPACE_ID=
# COSYVOICE_MODEL=cosyvoice-v3-flash
# COSYVOICE_VOICE_FEMALE=longanhuan_v3
# COSYVOICE_VOICE_MALE=longanyang

# 5. 可选：数据根目录（Docker Compose 内默认 /app/data，对应宿主机 ./data）
# VELOPRO_DATA_DIR=/app/data
EOF
chmod 600 /opt/velopro-server/.env
```

### 常用 OpenAI 兼容模型配置参考（按需替换第 3 节）

- **DeepSeek**：
  ```bash
  LLM_API_BASE=https://api.deepseek.com/v1
  LLM_API_KEY=请替换为DeepSeek_API密钥
  LLM_MODEL=deepseek-v4-pro
  LLM_FALLBACK_MODEL=deepseek-flash
  LLM_REQUEST_TIMEOUT_SECONDS=45
  LLM_MAX_TOKENS=2048
  ```
- **智谱商业版（BigModel）**：
  ```bash
  LLM_API_BASE=https://open.bigmodel.cn/api/paas/v4
  LLM_API_KEY=请替换为智谱商业版API密钥
  LLM_MODEL=glm-5.3
  LLM_FALLBACK_MODEL=glm-4.7-flash
  LLM_REQUEST_TIMEOUT_SECONDS=45
  LLM_MAX_TOKENS=2048
  LLM_THINKING_MODE=disabled
  ```
- **阿里百炼（DashScope OpenAI 兼容模式）**：
  ```bash
  LLM_API_BASE=https://dashscope.aliyuncs.com/compatible-mode/v1
  LLM_API_KEY=请替换为阿里百炼API密钥
  LLM_MODEL=qwen3.8-max
  LLM_FALLBACK_MODEL=qwen-plus
  LLM_REQUEST_TIMEOUT_SECONDS=45
  LLM_MAX_TOKENS=2048
  ```

---

## 4. 启动或重建服务（二选一）

### 方式 A：Docker Compose（推荐，线上标准形态）

```bash
cd /opt/velopro-server
docker compose up -d --build
docker compose logs -f --tail=100
```

### 方式 B：Python venv 直接启动（本地调试或无 Docker 场景）

```bash
cd /opt/velopro-server
chmod +x run.sh
./run.sh
```

---

## 5. 验证连通、鉴权与管理后台

在本地或服务器上执行：

```bash
# 1) 未带密钥应返回 401
curl -i http://YOUR_SERVER_IP:8765/api/health

# 2) 携带正确 X-API-Key 应返回 {"status":"ok"}
curl -i -H "X-API-Key: $VELOPRO_API_KEY" http://YOUR_SERVER_IP:8765/api/health

# 3) 管理后台登录页（Cookie-only 鉴权，使用 ADMIN_PASSWORD 登录）
curl -i http://YOUR_SERVER_IP:8765/admin
```

iOS 客户端已内置同步地址与凭据，并通过 Keychain 自动维护 `X-User-Id` 独立账号目录，无需手动填写服务器地址或密钥；可在 App 内 **设置 → 云端同步** 查看与切换同步 ID。
