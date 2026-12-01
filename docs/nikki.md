# Nikki / mihomo（第三方 apk 源）

`nikki` 是 mihomo（Clash.Meta）的 LuCI 封装，**不在 ImmortalWrt 官方 feeds 里**，
需要走第三方 apk 源。

## 25.12 起是 apk，不是 opkg

25.12 换成了 apk，第三方源必须**同时**具备两样东西，缺一个都装不上：

| 要素 | 位置 |
|---|---|
| 源签名公钥 | `/etc/apk/keys/nikki.pem` |
| 源地址条目 | `/etc/apk/repositories.d/nikki.list` |

只加公钥（`wget -O /etc/apk/keys/nikki.pem ...public-key.pem`）而不同时配置源，
`apk add` 会报找不到包 —— 反过来说，只有源没有公钥则会报签名不匹配。

## 本仓库做了什么

当 `config.yml` 中 `features.proxy.nikki: true` 时，构建会把这两样都固化进镜像：

```
/etc/apk/keys/nikki.pem                     # 源公钥（仓库内已固化，离线可用）
/etc/apk/repositories.d/nikki.list          # <base>/SNAPSHOT/<arch>/nikki
```

源地址由 `features.proxy.nikki_repo_base` + `target.arch` 拼出，
本项目默认渲染为：

```
https://nikkinikki.pages.dev/SNAPSHOT/x86_64/nikki
```

关闭 `features.proxy.nikki` 时，上面两个文件与空目录都会被移除。

## 为什么源 URL 直接写目录

那个源是 **apk v3 格式**：目录下有 `packages.adb`（ADB 索引，magic `ADBd`）和若干
`.apk`，**没有** v2 的 `APKINDEX.tar.gz`。所以不能按老办法探测 `APKINDEX.tar.gz`，
直接把这个目录当源即可。

## 在固件里安装

```sh
apk update
apk add nikki luci-app-nikki mihomo-meta
# 或 mihomo-alpha（更新更激进的版本分支）
```

装完在 LuCI 里会出现 Nikki 菜单；`/etc/init.d/nikki enable` 可设开机自启。

## 注意

- 这些包**不会**在构建期编译进镜像（不在官方 feeds），所以不会增加构建时间与
  镜像体积；镜像只负责把「钥匙 + 门牌号」准备好。
- 公钥已随仓库固化在 `custom/files/etc/apk/keys/nikki.pem`，构建时无需联网取公钥。
  若上游轮换密钥，重新下载覆盖该文件即可。
- 源为公共第三方源，可用性不受本仓库控制；若某天不可达，`apk update` 会为该源
  报警告，不影响官方源装包。
