# VeloPro 个人骑行数据同步服务端部署指南

本服务基于 **FastAPI + SQLite + gzip 轨迹文件**，独立运行在 `8765` 端口，与宿主机其他业务零端口、零目录冲突。全部数据集中在 `data/` 目录（`velopro.db` 汇总库 + `tracks/*.json.gz` 压缩轨迹切片），备份或迁移只需打包拷贝 `data/` 目录。

---

## 1. 上传服务端代码至腾讯云

在本地项目根目录执行：

```bash
scp -r server root@YOUR_SERVER_IP:/opt/velopro-server
```

登录服务器进入目录：

```bash
ssh root@YOUR_SERVER_IP
cd /opt/velopro-server
```

---

## 2. 放行防火墙端口 `8765`

1. **腾讯云控制台**：进入轻量应用服务器 / CVM 安全组（防火墙）规则，添加入站规则：
   - 协议：`TCP`
   - 端口：`8765`
   - 来源：`0.0.0.0/0`（或限定个人常用网络段）
2. **系统内部防火墙（若启用了 UFW / firewalld）**：

```bash
# Ubuntu / Debian (ufw)
sudo ufw allow 8765/tcp

# CentOS / OpenCloudOS (firewalld)
sudo firewall-cmd --permanent --add-port=8765/tcp && sudo firewall-cmd --reload
```

---

## 3. 配置同步密钥与独立管理员密码

在 `/opt/velopro-server/.env` 中写入相互独立的强密钥（建议 32 位以上随机字符串）：

```bash
cat <<'EOF' > /opt/velopro-server/.env
VELOPRO_API_KEY=请替换为客户端同步随机强密钥
ADMIN_PASSWORD=请替换为独立的管理后台强密码
# 可选：自定义管理后台会话签名密钥（未设置时仅基于 ADMIN_PASSWORD 派生，绝不复用 VELOPRO_API_KEY）
ADMIN_SESSION_SECRET=请替换为随机签名密钥
EOF
chmod 600 /opt/velopro-server/.env
```

说明：
- `VELOPRO_API_KEY` 仅用于 iOS 客户端普通同步与分析接口（`/api/rides`、`/api/health` 等），**无法访问 `/api/admin/*`**。
- `ADMIN_PASSWORD` 为管理后台 `/admin` 与 `/api/admin/*` 专属凭证；若未配置或留空，所有 `/api/admin/*` 接口将按 Fail-closed 原则返回 `503`，绝不回退到 `VELOPRO_API_KEY`。
- 可用 `openssl rand -hex 24` 分别生成随机密钥。

---

## 4. 启动服务（二选一）

### 方式 A：Docker Compose（推荐）

```bash
cd /opt/velopro-server
docker compose up -d --build
docker compose logs -f
```

### 方式 B：Python venv 直接启动

```bash
cd /opt/velopro-server
chmod +x run.sh
./run.sh
```

若需后台常驻（无 Docker 场景），可配置 `systemd` 服务：

```ini
# /etc/systemd/system/velopro-server.service
[Unit]
Description=VeloPro Sync Server
After=network.target

[Service]
Type=simple
WorkingDirectory=/opt/velopro-server
EnvironmentFile=/opt/velopro-server/.env
ExecStart=/opt/velopro-server/.venv/bin/uvicorn main:app --host 0.0.0.0 --port 8765
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
```

启用并启动：

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now velopro-server
```

---

## 5. 验证连通与鉴权

在本地或服务器上执行：

```bash
# 1) 未带密钥应返回 401
curl -i http://YOUR_SERVER_IP:8765/api/health

# 2) 携带正确密钥应返回 {"status":"ok"}
curl -i -H "X-API-Key: 你的密钥" http://YOUR_SERVER_IP:8765/api/health
```

---

## 6. iOS 客户端配置

打开 VeloPro -> **设置** -> **服务器同步**：
- **服务器地址**：`http://YOUR_SERVER_IP:8765`
- **API 密钥**：填入与 `.env` 中一致的 `VELOPRO_API_KEY`
- 点击 **测试连接**，确认显示 **连接正常** 即可开启自动同步或手动双向同步。
