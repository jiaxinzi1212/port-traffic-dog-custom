# 端口流量狗 · traffic-v3

基于上游 1.4.4。双向按收发各一次，单向仅出站。整机和端口分开统计。旧版脚本保留供查阅，请使用 install-v3.sh。

## 钉钉 B + C 面板

在原有状态通知中使用 Markdown，显示整机收发、各线路用量和剩余额度。配置有效额度后，达到 70%、80%、90%、100% 分别提示关注、预警、紧急、已超限。采样延迟、计数器缺失、到期和重复规则也会置顶提示。按已有推送周期汇报，不另设实时推送。无额度时仅显示实际用量。客户端决定背景、字体和图标。

支持直接升级上一版 traffic-v3。首次安装请在 dog 菜单中配置钉钉并启用状态通知。

## Debian / Ubuntu 安装或升级

先备份 VPS。需要 curl、sudo 和网络，面板运行需要 Python 3。首次安装打开配置菜单，设置端口和钉钉 Webhook。升级仅支持指定的原版 1.4.4 和本仓库对应的 V2，其他版本拒绝覆盖。

```bash
(set -e; f=$(mktemp); trap 'rm -f "$f"' EXIT; curl -fsSL --retry 3 https://raw.githubusercontent.com/jiaxinzi1212/port-traffic-dog-custom/d18ff4c17013e80b53c52fab246c9cd0674dc31a/install-v3.sh -o "$f"; echo "cefeaa243eabf99ddf472e0202fea39926f515f7211557a89dd1809e583052d3  $f" | sha256sum -c -; bash -n "$f"; sudo bash "$f")
```

- 下载脚本后可先运行 `sudo bash install-v3.sh --check` 检查现有规则，或 `bash install-v3.sh --self-test` 仅构建。
- 已安装时自动备份主脚本和规则快照至 /etc/port-traffic-dog/dog-backup-*，移除匹配的重复计数和配额规则，保留历史累计和已用配额。旧超限可能持续到重置。不要公开配置或备份。
- `sudo dog --preview-panel` 本地预览。菜单在线更新可能覆盖修改。上游通知模块仍由菜单动态下载。
- 已通过离线模拟测试，未验证所有内核、转发拓扑和钉钉群。多个网卡可能包含重复路径。

原项目 [zywe03/realm-xwPF](https://github.com/zywe03/realm-xwPF) · [MIT 许可证](https://github.com/zywe03/realm-xwPF/blob/main/LICENSE)（Copyright © 2025 zywe）。
