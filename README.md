# MiaoSpeed Debian 12 一键部署

此项目在 Debian 12 上安装 MiaoSpeed 最新预编译版本，创建并启动 systemd 服务。安装时会随机生成端口、16 位 token 和 16 位 path。

## 安装

```bash
curl -fsSL https://raw.githubusercontent.com/nezha-rs/miaospeed-debian12-deploy/main/deploy_miaospeed.sh | sudo bash
```

完成后，安装程序会打印连接参数。请在服务器或云平台防火墙放行输出的 TCP 端口。

## 服务管理

```bash
systemctl status miaospeed
journalctl -u miaospeed -f
systemctl restart miaospeed
```

配置保存在 `/etc/miaospeed/miaospeed.env`，仅 root 可读。