# HashVPN

简洁的跨平台代理客户端：Flutter 界面 + Rust 核心 + sing-box 内核。

官网：<https://eternity-sky.github.io/HashVPN>
下载页：<https://eternity-sky.github.io/HashVPN/download.html>

## 项目定位

**HashVPN 是付费软件。** 使用需要购买兑换码激活。

- **客户端开源**：本仓库包含完整客户端源码（Flutter UI + Rust core +
  sing-box 集成），可自行审计、编译与二次开发。
- **服务端不公开**：节点服务、授权与兑换码系统属于付费内容，不在
  本仓库中。

## 功能

- 一键连接，实时上下行速率与流量统计
- VLESS 等主流代理协议（sing-box 内核）
- Windows / Android / iOS 官方安装包
- 应用内检查更新与自动下载安装
- 极简界面：一个按钮，几行数字，真实代理

## 下载

前往官网下载各平台安装包，或使用 GitHub Releases：

- 官网下载页：<https://eternity-sky.github.io/HashVPN/download.html>
- Releases：<https://github.com/Eternity-Sky/HashVPN/releases>

> iOS 提供未签名 IPA，需通过 AltStore / SideStore / TrollStore 等
> 方式签名后安装。

## 从源码构建

需要 Flutter SDK（3.35.x）与 Rust 工具链：

```powershell
cd apps/flutter
flutter pub get
flutter run -d windows   # 或 -d android / 连接的 iOS 设备
```

Rust 核心：

```powershell
cd core/rust
cargo test
cargo build --release
```

macOS / Linux 客户端可自行 `flutter create` 对应平台后编译。

## 仓库结构

- `apps/flutter` — Flutter 客户端（UI + 平台通道 + 更新/授权逻辑）
- `core/rust` — Rust 核心（节点模型、VLESS 解析、sing-box 配置生成、C ABI）
- `apps/flutter/ios` — iOS 原生层（PacketTunnel 网络扩展 + NE 管理）
- `worker` — 授权 Worker 源码（部署在作者的 Cloudflare 账号下）
- `docs` — 架构与协议设计文档

## 说明

- 本仓库仅包含客户端；购买兑换码请通过作者渠道获取。
- 构建产物中的节点配置与授权服务依赖作者运营的后端。
