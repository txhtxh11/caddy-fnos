# caddy-fnos

在飞牛 fnOS / Debian 上用菜单管理 **Caddy 反向代理** 的脚本。

不用记 Caddyfile 语法：装 Caddy、加反代、改后端、启停、看状态、查证书、卸载，全在中文菜单里完成。

## 功能

- **1) 安装 / 更新 Caddy**：使用 Caddy 官方 apt 源，自动配置 systemd 服务
- **2) 配置反代 / 管理反代**：新增、修改后端、删除、启用/停用、连通性测试
- **3) 状态 / 查看已添加的反代**：服务状态、监听端口、配置校验、证书详情、日志
- **4) 使用说明**：内置中文说明，并在数据目录生成 `README.md`
- **5) 卸载 Caddy**：默认保留配置和证书，二次确认后才清空数据

其他特性：

- 每个反代一个 `sites/*.caddy` 文件，改坏一个不影响其他站点
- 修改前自动备份到 `backup/`
- 证书、ACME 账户放在数据盘 `data/`，重装系统不丢
- 支持三种证书方式：自动 HTTPS、内部自签、纯 HTTP
- 支持 Basic Auth 访问密码
- 自动支持 WebSocket
- 写入/重载前自动 `caddy validate`，失败自动回滚

## 环境

- 飞牛 fnOS（Debian 12）或 Debian 12
- x86_64 / arm64
- root 权限（脚本会自动 `sudo` 提权）
- 默认目录：**脚本所在目录**（可用 `CADDY_BASE` 覆盖；下面的示例用 `/vol2/1000/caddy`）

> 如果移动了 caddy 目录，Caddyfile 里的 `storage`、日志 `output file`、`import` 以及 systemd drop-in 仍是旧绝对路径，需要同步修改，或按新位置重新生成配置。脚本本身会自动使用自己所在目录。

## 安装

```bash
sudo mkdir -p /vol2/1000/caddy
sudo cp caddy.sh /vol2/1000/caddy/caddy.sh
sudo chmod +x /vol2/1000/caddy/caddy.sh
sudo bash /vol2/1000/caddy/caddy.sh
```

首次进入菜单选 `1` 安装 Caddy，然后选 `2` 添加反代。

也可以直接用命令：

```bash
sudo bash /vol2/1000/caddy/caddy.sh install
sudo bash /vol2/1000/caddy/caddy.sh add nas.example.com 127.0.0.1:5666
sudo bash /vol2/1000/caddy/caddy.sh list
sudo bash /vol2/1000/caddy/caddy.sh status
sudo bash /vol2/1000/caddy/caddy.sh remove nas.example.com
sudo bash /vol2/1000/caddy/caddy.sh uninstall
```

## 菜单

```
1) 安装 / 更新 Caddy
2) 配置反代 / 管理反代
3) 状态 / 查看已添加的反代
4) 使用说明
5) 卸载 Caddy
0) 退出
```

## 新增反代示例

**公网域名自动 HTTPS**

```
访问地址: nas.example.com
后端地址: 127.0.0.1:5666
证书方式: 1
```

要求：域名 A 记录指向家里公网 IP，路由器把 80 和 443 转发到 NAS。

**内网端口纯 HTTP**

```
访问地址: :8081
后端地址: 127.0.0.1:3000
证书方式: 3
```

访问 `http://NAS_IP:8081`。

**DuckDNS 域名**

当前版本走 HTTP-01 自动 HTTPS，不需要 Token：

```
访问地址: xxx.duckdns.org
后端地址: 127.0.0.1:端口
证书方式: 1
```

需要 80/443 能从公网访问。DNS-01（Token 方式）暂未内置。

## 目录结构

```
/vol2/1000/caddy/
  caddy.sh              本脚本
  Caddyfile             主配置
  sites/*.caddy         已启用的反代
  sites-disabled/       已停用的反代
  data/                 证书、ACME 账户
  logs/access.log       访问日志
  backup/               修改前备份
  README.md             使用说明
```

## 常用命令

```bash
systemctl status caddy
systemctl reload caddy
systemctl restart caddy
journalctl -u caddy -f
```

## 已验证

- Caddy 2.11.9 + Debian 12 / fnOS
- HTTP 反代、内部自签 HTTPS、Basic Auth
- 停用/启用、修改后端、删除
- 卸载后保留数据、重新安装
- DuckDNS 域名 + Let's Encrypt 证书（HTTP-01）外网访问 200

## 注意

- 公网 HTTPS 必须让 80/443 可达，否则证书申请失败。
- 暴露到公网的服务建议加 Basic Auth。
- `data/` 里存着证书私钥，权限 700，不要随意分享或删除。
- 本脚本安装的是 Caddy 标准版，不含 Cloudflare / DuckDNS 等 DNS 挑战插件。
