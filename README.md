# OpenWrt firstboot 基线

`openwrt-firstboot-baseline.sh` 会把设备当前的可写 overlay 固化为 firstboot 基线。安装后执行 `firstboot`，系统不会回到固件原始状态，而会回到安装/更新基线时的状态。

快照覆盖整个 overlay upperdir，因此包括：

- `/etc/config` 等系统与 UCI 配置；
- 已安装软件包写入 overlay 的程序和文件；
- 软件配置、密钥、证书、自定义脚本以及通常的 overlay whiteout 删除标记。

## 安装

把脚本上传到路由器后，以 root 执行：

```sh
chmod +x /tmp/openwrt-firstboot-baseline.sh
/tmp/openwrt-firstboot-baseline.sh install
/usr/sbin/firstboot-baseline status
```

首次生成快照需要额外的 overlay 空间，容量约为当前 upperdir 的压缩大小。执行 firstboot 时还需要足够的空闲 RAM（`/tmp`）暂存同一个压缩快照。创建期间不要安装软件或修改配置。

## 使用

恢复基线并立即重启：

```sh
firstboot -y -r
```

不带 `-r` 时，脚本完成回灌后会提示手动执行 `reboot`。重启前，当前运行中的 overlay 视图可能仍显示为刚清空的状态，这是内核仍持有旧 upperdir 所致。

当前状态改变后，重新固化：

```sh
/usr/sbin/firstboot-baseline update
```

检查快照完整性：

```sh
/usr/sbin/firstboot-baseline status
```

删除功能并恢复固件原生 firstboot：

```sh
/usr/sbin/firstboot-baseline uninstall
```

## 工作方式与边界

运行中的 OpenWrt 无法改写只读 `/rom`。脚本会在 overlay 后端保存压缩快照，并把 `/sbin/firstboot` 替换为包装器。包装器执行以下顺序：

1. 校验基线并复制到 `/tmp`（RAM）；
2. 调用 `/rom/sbin/firstboot`，但暂不允许它重启；
3. 重建 upper/work 目录并回灌完整快照；
4. 将 fstools 的 `.fs_state` 标回 `READY`；
5. 恢复基线文件，使后续 firstboot 仍可重复使用；
6. 如果用户传了 `-r`，在成功恢复后重启。

限制：

- 仅支持根文件系统为只读 `/rom` 加 overlay 的 OpenWrt；纯 ext4 可写根文件系统不适用。
- `/tmp`、运行时状态、外接磁盘、独立挂载点以及原始 MTD/块设备内容不在快照内。
- OpenWrt 自带 BusyBox tar 不保存任意扩展属性（xattr）和 ACL；依赖文件 capabilities、SELinux 标签或特殊 opaque xattr 的定制系统应改用重新构建固件镜像的方式。
- 快照含密码、私钥等敏感信息，目录权限被设为仅 root 可读，仍应限制设备管理权限。
- 只有调用 `firstboot` 才会进入恢复流程；直接调用 `factoryreset` 或 `jffs2reset` 会绕过包装器。
- sysupgrade 是否保留该基线取决于升级时是否保留 overlay；刷入不保留配置的新固件会移除它。
