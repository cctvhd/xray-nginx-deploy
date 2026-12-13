# xray-nginx-deploy

一键部署 Xray + Nginx + Sing-Box 的自动化脚本

## 支持系统
- Ubuntu 20.04 / 22.04 / 24.04
- Debian 10 / 11 / 12
- CentOS / RHEL / Rocky / AlmaLinux 8 / 9

## 支持协议
- VLESS + Reality 直连
- VLESS + gRPC + CDN (Cloudflare)
- VLESS + XHTTP + CDN (Cloudflare)
- Sing-Box AnyTLS
- Cloudflare WARP 本地代理 (127.0.0.1:40000)

## 使用方法
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/cctvhd/xray-nginx-deploy/main/install.sh)
```

## 菜单结构

主菜单按分类组织并直接展开二级项：输入单个数字（如 `5`）进入分类子菜单，输入 `N.M`（如 `5.1`）直达对应动作，完成后回到所在子菜单；按 `q` 返回上一级。设置 `NO_COLOR=1` 可关闭颜色：

- `0` 一键安装（全流程）
- `1` 系统准备（内核升级 / 系统优化 / Unbound / WARP 凭证 / SELinux 管理）
- `2` 域名与证书（申请证书 / 配置表、域名分配与到期）
- `3` 协议服务（选组件 Nginx / Xray / Sing-Box / Hysteria2 / NaiveProxy / mosdns-x，再选安装 / 配置 / 重新配置 / 卸载）
- `4` 升级组件
- `5` 客户端订阅（生成链接 / 重置凭据）
- `6` 安全加固（SSH / nftables / CrowdSec）
- `7` 状态与诊断
- `8` 维护（同步模块 / 系统清理 / 卸载清理 / 全部重装）

旧平铺菜单的编号与字母快捷键已停用，新旧对照见 CHANGES.md 2026-12-13 条目。

## 功能模块
- 自动识别系统和内核版本
- 自动优化系统参数 (BBR/BBRv3)
- 自动申请 Cloudflare SSL 证书
- 自动生成 Nginx 配置
- 自动生成 Xray 配置
- 自动生成 Sing-Box AnyTLS 配置
- 自动安装/配置 Cloudflare WARP (Proxy 模式)
- 自动生成客户端连接链接

## WARP 说明
- 脚本支持在 Linux 上安装 Cloudflare WARP，并切换到 Proxy 模式。
- 当前默认代理地址为 `127.0.0.1:40000`，与你的 Xray / Sing-Box 出站配置保持一致。
- 若使用 Cloudflare One，本地代理模式依赖设备配置文件开启 `Local proxy mode`，并要求 `MASQUE` 隧道协议。

## 已知问题（未修）

- 历史实验域会留下无主的 `DOMAIN_PROTO_<域>` / `DOMAIN_MODE_<域>` 空态键（域本身已
  不在 `DOMAIN_REGISTRY`）。它们不产生任何 nginx 路由或 server 块，只是 state 里的
  陈旧键。

> 注意：根域名按最后两段计算（如 `a.b.example.com` → `example.com`），不支持 `eu.org` / `us.kg` / `co.uk` 这类公共后缀域名。
