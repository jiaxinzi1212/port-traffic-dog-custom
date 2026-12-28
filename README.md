# 端口流量狗 · traffic-v3

基于上游 1.4.4。双向按收发各一次，单向仅出站。整机和端口分开统计。旧版脚本保留供查阅，请使用 install-v3.sh。

## 钉钉简报 · V3.5

按服务器名称开头的地区或常用缩写显示国旗，例如 🇨🇳 香港-野草云、🇺🇸 美国-xx、🇸🇬 SG-01。建议用短横线分隔。已有旗帜保留，未识别显示 🖥。不查询 IP。

机器名直接作为标题，突出流量与已配置限速。仅有端口时显示简明用量。若钉钉安全关键词为“流量狗”，请确保服务器名称包含该关键词或将机器人关键词改为“流量统计”。

纯入口机保留整机项 00。混用机用 sudo dog 的 1 → 1 添加业务端口，用 2 配置限额。不会自动读取 3XUI。无端口时隐藏端口区。

在原有状态通知中使用 Markdown，隐藏收发明细，整机额度使用十格进度条和百分比，端口限速排在用量前面。配置有效额度后，达到 70%、80%、90%、100% 分别提示关注、预警、紧急、已超限。采样延迟、计数器缺失、到期和重复规则也会置顶提示。按已有推送周期汇报，不另设实时推送。无额度时仅显示实际用量。客户端决定背景、字体和图标。

支持直接升级上一版 traffic-v3。首次安装请在 dog 菜单中配置钉钉并启用状态通知。

## Debian / Ubuntu 安装或升级

先备份 VPS。需要 curl、sudo 和网络，面板运行需要 Python 3。首次安装打开配置菜单，设置端口和钉钉 Webhook。升级仅支持指定的原版 1.4.4 和本仓库对应的 V2、V3、V3.1、V3.2、V3.3 和 V3.4，其他版本拒绝覆盖。

```bash
(set -e; f=$(mktemp); trap 'rm -f "$f"' EXIT; curl -fsSL --retry 3 https://raw.githubusercontent.com/jiaxinzi1212/port-traffic-dog-custom/cbf4bfbf39b6ad9fbfce6dd31a9effe19f8304d9/install-v3.sh -o "$f"; echo "29f9b399ace91401cc9790b748fd053310486aa26716aaaeb97c230ec9917387  $f" | sha256sum -c -; bash -n "$f"; sudo bash "$f")
```

- 默认升级保留累计。仅当本机旧累计有误时，在安装命令末尾将 `sudo bash "$f"` 改为 `sudo bash "$f" --reset-once`。这会备份后重设整机基线、已配置的端口计数和已用配额，可能解除超额阻断。保留额度、原定重置日和其他配置。每台已有安装仅执行一次，勿删除 .rebaseline-v32。清零期间不要并发修改配置。失败请检查备份和现场状态，不要强制重试。
- 下载脚本后可先运行 `sudo bash install-v3.sh --check` 检查现有规则，或 `bash install-v3.sh --self-test` 仅构建。
- 已安装时自动备份主脚本和规则快照至 /etc/port-traffic-dog/dog-backup-*，移除匹配的重复计数和配额规则，保留历史累计和已用配额。旧超限可能持续到重置。不要公开配置或备份。
- `sudo dog --preview-panel` 本地预览。菜单在线更新可能覆盖修改。上游通知模块仍由菜单动态下载。
- 已通过离线模拟测试，未验证所有内核、转发拓扑和钉钉群。多个网卡可能包含重复路径。

原项目 [zywe03/realm-xwPF](https://github.com/zywe03/realm-xwPF) · [MIT 许可证](https://github.com/zywe03/realm-xwPF/blob/main/LICENSE)（Copyright © 2025 zywe）。
