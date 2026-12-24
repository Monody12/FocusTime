---
name: update-mechanism-design
description: 公开仓库 GitHub Releases 主源 + focus.dluserver.cn 兜底镜像的三端自动更新方案（v1.14.0 已落地）
type: reference
---

`Monody12/FocusTime` 为公开仓库（免 Token 直连），自 v1.14.0 起采用双源自动更新：

- **主源**：GitHub Releases (`latest.json`、`appcast.xml` 及三端安装包)
- **兜底镜像**：`https://focus.dluserver.cn/downloads/`（由 `tool/deploy_production.sh` 校验 SHA-256 后自动同步，保留最新 2 版）
- **macOS**：Sparkle 2 + EdDSA 验签 + CI 固定自签名 `.p12`（零成本方案；Secrets 备份在 `~/.config/focusmytime-release-secrets/`，严禁入库）
- **Windows**：应用内流式下载 + SHA-256 校验 + 主动退出托盘 + Inno Setup `/VERYSILENT /CLOSEAPPLICATIONS /AUTOUPDATE`
- **Android**：应用内流式下载 + SHA-256 校验 + `FileProvider` 调起系统安装器
