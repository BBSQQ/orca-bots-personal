# Orca 个人 / 生活 Bots 资产备份仓（`orca-bots-personal`）

本仓库运行于个人 7×24 远程主机（`guigu-server`），托管于个人 **GitHub Private 仓**，与工作环境的资产仓库完全物理隔离。

## 安全防线

`scripts/sync-bots.sh` 在每次提交前自动执行两道拦截：
1. **明文密钥/Token 扫描**：拦截私钥头、GitHub PAT、API Key、App Secret 等；
2. **工作敏感词拦截**：拦截公司内网域名与内部业务关键词，防止任何工作数据误入个人公网仓库。

## 常用命令

```bash
# 手动备份并推送至 GitHub（无变更静默跳过）
/root/.local/share/orca-bots-personal/scripts/sync-bots.sh backup

# 迁移恢复 Bot 文件与周期定时任务
/root/.local/share/orca-bots-personal/scripts/sync-bots.sh restore --all
/root/.local/share/orca-bots-personal/scripts/sync-bots.sh restore-automations
```

## 定时同步（systemd timer，0 Token）

```bash
cp /root/.local/share/orca-bots-personal/scripts/orca-bots-personal-sync.{service,timer} /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now orca-bots-personal-sync.timer
```
