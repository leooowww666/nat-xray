# NAT 小鸡搭梯子专用脚本

**专为低配置 NAT VPS 打造的轻量级 Xray 安装与管理脚本。**

设计目标是直接给NAT小鸡安装VLESS+XHTTP过CDN，出口可附加WARP洗洗...

---

## 功能介绍

```text
===========================================
         NAT 小鸡搭梯子专用脚本
                               by：ChatGPT
===========================================

1. 搭建 VLESS + XHTTP + CDN
2. 搭建 VLESS + XHTTP + TLS + CDN

3. 线路管理
4. WARP 分流
5. 【核心】Xray 设置

9. 脚本设置
0. 退出脚本
00. 卸载脚本

============== 当前服务器情况 ==============

【核心】Xray：未安装
【线路】当前服务器未安装线路
【出口】未启用 WARP

===========================================
```

## 运行脚本

直接执行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/leooowww666/nat-xray/refs/heads/main/leocf.sh)
```

下载并执行：

```bash
curl -fsSL -o leocf.sh https://raw.githubusercontent.com/leooowww666/nat-xray/refs/heads/main/leocf.sh && bash leocf.sh
```

区别是脚本里有个快捷启动方式，下载并执行的话以后简单的输入 leocf 就能唤起脚本（命令也可后续设置）
或者你可以把leocf.sh下载下来扔到服务器里然后手动bash （脚本位置）这样执行

（以下内容都是找别人复制粘贴的，随便看看就行）

## 适用场景

- NAT 小鸡（端口映射环境）
- Alpine / LXC 容器
- 低配机器（128MB 内存即可）
- 不想装 3x-ui 等面板

## 前置条件

### 服务器

- Linux（Debian/Ubuntu/Alpine/CentOS 均可）
- root 权限
- Bash 4+
  - Debian/Ubuntu 默认自带
  - Alpine 需要安装：`apk add bash`
  - CentOS 默认自带
- 脚本会自动安装 `curl`、`jq`、`unzip`（通过 apk/apt/yum）
- xray-core 由脚本自动下载安装（不依赖官方安装脚本，兼容非 systemd 环境）

### init 系统

- **systemd**（Debian/Ubuntu/CentOS 等）：自动使用 systemd 管理 xray 服务
- **OpenRC**（Alpine 等）：自动创建 `/etc/init.d/xray` 服务脚本

### Cloudflare

- 域名已托管在 Cloudflare
- 在没有80、443等常见HTTP/HTTPS端口的情况，找到CF的回源端口，大概应该是在这个位置
- https://dash.cloudflare.com/一串用户代码/你的域名/rules/overview?type=http_request_origin
- 找到CF的回源证书位置，当然也可以不用，直接HTTP回源就是
- https://dash.cloudflare.com/一串用户代码/你的域名/800211.xyz/ssl-tls/origin/origin-certificates

### NAT 环境

如果服务器是 NAT（内网 IP，通过端口映射暴露服务），需要提前知道：

- SSH 端口映射（用于登录）
- 可用的端口映射（每条线路一个）

## 功能

```
1.安装xray的VLESS+XHTTP或者再加TLS加密
2.安装WARP分流
```


## 工作原理

```
客户端 -> Cloudflare CDN (443/TLS) -> Origin Rules (改端口) -> 服务器外部端口 -> NAT -> xray 内部端口

客户端 -> Cloudflare CDN (443/TLS) -> Origin Rules (改端口) -> 服务器外部端口 -> NAT -> xray 内部端口 -> WARP出口
```



- 一台服务器同时只支持一组部署（再次安装需先卸载）

## 致谢

感恩AI大人
