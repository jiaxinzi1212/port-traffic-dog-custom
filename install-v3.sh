#!/usr/bin/env bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
mode=${1:---apply}
case "$mode" in --reset-once|--check|--apply|--self-test) ;; *) exit 2;; esac
if [[ $mode != --self-test && $EUID != 0 ]]; then echo '请使用 sudo bash'; exit 1; fi
if ! command -v python3 >/dev/null; then
    [[ $mode == --apply || $mode == --reset-once ]] || exit 1
    apt-get update && apt-get install -y python3 || exit 1
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/fix.py" <<'PYFIX'
#!/usr/bin/env python3
"""端口流量狗 旧版兼容升级。默认只检查，--apply 才修改。"""
import os,sys,re,json,hashlib,subprocess,tempfile,shutil,fcntl,argparse
from pathlib import Path
ROOT=Path('/etc/port-traffic-dog')
COMMON=r'''
import re,json,sys,subprocess
from pathlib import Path
def key(p,c):
    if c.get('counter_key'): return str(c['counter_key'])
    if ',' not in p: return p.replace('-','_')
    h=0
    for ch in p: h=(31*h+ord(ch))%8192
    return 'g'+str(h or 1)
def snapshot(conf):
    n=conf['nftables']
    return json.loads(subprocess.check_output(['nft','-j','-a','list','table',n['family'],n['table_name']],timeout=10))['nftables']
def duplicates(conf,objects):
    n=conf['nftables']
    owned={'port_'+key(p,c)+'_'+d for p,c in conf['ports'].items()
           if p!='00' and c.get('billing_mode','double')=='double' for d in ('in','out','quota')}
    seen=set()
    for obj in objects:
        r=obj.get('rule',{})
        if r.get('chain') not in ('input','output','forward') or r.get('family')!=n['family'] or r.get('table')!=n['table_name']: continue
        expr=r.get('expr',[])
        if not expr or 'comment' in r or not isinstance(r.get('handle'),int): continue
        q=expr[-1]=={'drop':None}
        if q and len(expr)<2: continue
        name=expr[-2].get('quota') if q else expr[-1].get('counter')
        if not isinstance(name,str) or name not in owned or q!=name.endswith('_quota'): continue
        prefix=expr[:-2] if q else expr[:-1]
        if not prefix or not all(set(e) in ({'match'},{'mangle'}) for e in prefix): continue
        sig=(r['chain'],json.dumps(expr,sort_keys=True))
        if sig in seen: yield r
        seen.add(sig)
'''
WAN=r'''
import re,json,subprocess
import ipaddress
def wan_devices():
    # Only consult the kernel routing table. Never send probes.
    selected=set()
    for family,dst in (('-4','1.1.1.1'),('-6','2606:4700:4700::1111')):
        try:
            rows=json.loads(subprocess.check_output(['ip','-j',family,'route','get',dst],stderr=subprocess.DEVNULL,timeout=3))
            for row in rows:
                dev=row.get('dev','')
                if not re.fullmatch(r'[A-Za-z0-9_.-]+',dev) or re.fullmatch(r'lo|ifb.*|docker.*|br-.*|veth.*|virbr.*|wg.*|tun.*|tap.*|tailscale.*',dev): continue
                src=row.get('prefsrc') or row.get('src')
                if src:
                    addr=ipaddress.ip_address(src)
                    if addr.is_loopback or addr.is_link_local or addr.is_multicast or addr.is_unspecified: continue
                selected.add(dev)
        except (OSError,ValueError,subprocess.SubprocessError): continue
    return sorted(selected)
'''
COMMON+=WAN
exec(COMMON)
PANEL=r'''
from datetime import datetime,timedelta,timezone
tz=timezone(timedelta(hours=8))
now=datetime.now(tz)
root=Path(sys.argv[1])
cfg=json.loads((root/'config.json').read_text())
ports=cfg['ports']
def clean(s): return ' '.join(str(s).split())[:64]
def size(b):
    for i,u in enumerate(('B','KiB','MiB','GiB','TiB','PiB')):
        if b<1024 or i==5: return ('%d'%b if i==0 else '%.2f'%b)+' '+u
        b/=1024
md=cfg.get('notifications',{}).get('webhook',{}).get('platform')=='dingtalk'
def safe(s):
    s=clean(s)
    return s.translate(str.maketrans('[]()<>*_!`#@~\\','［］（）＜＞＊＿！｀＃＠～＼')) if md else s
alerts=[]
sections=[]
def alert(level,text):
    alerts.append((level,text))
def bold(text): return '**'+text+'**' if md else text
def heading(text): return ('#### ' if md else '▌')+text
footer=[]
def usage(title,c,rx=None,tx=None,notes=()):
    host=title=='整机'
    single=c.get('billing_mode')=='single'
    b=tx if single or tx is None else rx+tx
    q=c.get('quota') or {}
    m=re.fullmatch(r'(\d+)([MGT])B?',str(q.get('monthly_limit','')).upper())
    cap=int(m[1])*1024**('MGT'.index(m[2])+2) if m and q.get('enabled',True) else 0
    rate=c.get('bandwidth_limit') or {}
    speed='未设限速'
    if rate.get('enabled') and rate.get('rate') not in (None,'unlimited'):
        speed=re.sub(r'(?<=\d)(?=[A-Za-z])',' ',safe(rate['rate']))
    priority=0
    lines=[]
    used=size(b) if b is not None else '无法统计'
    if b is None:
        priority=5
        alert(5,'⚠️ '+title+' · 采集异常')
    elif cap:
        priority=sum(b*100>=cap*t for t in (70,80,90,100))
        pct='不足 0.01%' if 0<b*10000<cap else '%.2f%%'%(100*b/cap)
        if priority:
            icon=['','🔵 关注','🟠 预警','🔴 紧急','⛔ 已超限'][priority]
            alert(priority,icon+' · '+title+' '+pct)
    if host:
        lines.append('已用流量　'+bold(used))
        if cap:
            if b is not None:
                label='超出额度' if b>cap else ('剩余约' if b and size(cap-b)==size(cap) else '剩余流量')
                lines.append(label+'　'+bold(size(abs(cap-b))))
            lines.append('流量额度　'+size(cap))
            if b is not None:
                filled=10 if b>=cap else min(9,(20*b+cap)//(2*cap))
                color=['🟩','🟦','🟧','🟥','🟥'][priority]
                lines.append(color*filled+'⬜'*(10-filled)+' '+pct)
        else: lines.append('流量额度　未设上限')
        if cap and q.get('reset_day'): footer.append('每月 %s 日重置'%safe(q['reset_day']))
        footer.append('仅出站统计' if single else '双向统计')
        lines.extend(notes)
        lines.extend(['\n'+heading('⚡ 带宽限制')+chr(10),'当前限速　'+bold(speed)])
    else:
        lines.append(bold(title+(' · 仅出站' if single else '')))
        lines.append('⚡ '+speed+'　'+used+(' / '+size(cap) if cap else ''))
        lines.extend(notes)
    exp=(c.get('expiry') or {}).get('expire_date')
    if exp:
        lines.append('截止 '+safe(exp))
        if str(now.date())>=str(exp):
            priority=5
            alert(5,'⛔ 已截止 · '+title)
    sections.append((priority,title,lines))
try:
    data=json.loads((root/'vps_traffic.json').read_text())
    monthly=data['monthly']
    devices=wan_devices()
    if not devices: raise RuntimeError('无法识别公网出口')
    items={i:monthly['ifaces'][i] for i in devices}
    stamp=datetime.fromtimestamp(data['lifetime_raw']['updated_at'],tz)
    if (now-stamp).total_seconds()>180: alert(5,'⚠️ 整机采样超过 3 分钟未更新')
    notes=[]
    if not items: raise ValueError()
    if len(items)>1:
        notes.append('公网出口合计 · '+safe(' / '.join(devices)))
    usage('整机',ports.get('00',{}),sum(v['rx_bytes'] for v in items.values()),sum(v['tx_bytes'] for v in items.values()),notes)
except RuntimeError:
    usage('整机',ports.get('00',{}),notes=['无法识别公网出口，请检查路由'])
except (OSError,KeyError,TypeError,ValueError,OverflowError):
    usage('整机',ports.get('00',{}),notes=['缺少完整网卡样本'])
ps=[p for p in ports if p!='00']
if ps:
    try: rows=snapshot(cfg)
    except (OSError,subprocess.SubprocessError,ValueError,KeyError): rows=[]
    counters={o['counter']['name']:o['counter']['bytes'] for o in rows if 'counter' in o}
    refs={e['counter'] for o in rows for e in o.get('rule',{}).get('expr',[]) if isinstance(e.get('counter'),str)}
    if list(duplicates(cfg,rows)): alert(5,'⚠️ 存在重复规则，读数可能偏高')
    for p in ps:
        c=ports[p]
        title=safe(p)+(' · '+safe(c['remark']) if c.get('remark') else '')
        base='port_'+key(p,c)+'_'
        def get(d):
            if base+d not in refs: raise KeyError()
            return counters[base+d]
        try: usage(title,c,None if c.get('billing_mode')=='single' else get('in'),get('out'))
        except KeyError: usage(title,c,notes=['计数器或规则缺失'])
def machine_heading(raw):
    name=clean(raw)
    if re.match(r'^[🇦-🇿]{2}',name): return safe(name)
    aliases={
        '🇨🇳':'中国 中國 香港 中国香港 澳门 澳門 北京 上海 广州 深圳 杭州 台湾 臺灣 CN HK HKG MO TW China',
        '🇺🇸':'美国 美國 美西 美东 洛杉矶 圣何塞 西雅图 纽约 达拉斯 芝加哥 US USA LAX SJC',
        '🇸🇬':'新加坡 狮城 SG SIN Singapore','🇯🇵':'日本 东京 東京 大阪 JP JPN Japan',
        '🇰🇷':'韩国 韓國 首尔 KR Korea','🇬🇧':'英国 伦敦 UK GB London',
        '🇩🇪':'德国 法兰克福 DE Germany','🇫🇷':'法国 巴黎 FR France',
        '🇳🇱':'荷兰 阿姆斯特丹 NL','🇨🇦':'加拿大 温哥华 多伦多 CA Canada',
        '🇦🇺':'澳大利亚 澳洲 悉尼 AU Australia','🇷🇺':'俄罗斯 莫斯科 RU Russia',
        '🇮🇳':'印度 孟买 IN India','🇮🇩':'印度尼西亚 印尼 雅加达 ID',
        '🇲🇾':'马来西亚 马来 吉隆坡 MY','🇹🇭':'泰国 曼谷 TH',
        '🇻🇳':'越南 VN','🇵🇭':'菲律宾 PH','🇹🇷':'土耳其 TR','🇧🇷':'巴西 BR',
        '🇦🇪':'阿联酋 迪拜 AE','🇨🇭':'瑞士 CH','🇫🇮':'芬兰 FI','🇸🇪':'瑞典 SE'}
    prefix=re.sub(r'^[【\[（(\s]+','',name)
    if re.match(r'hong[ -]?kong(?![a-z])',prefix,re.I): return '🇨🇳 '+safe(name)
    choices=[(word,icon) for icon,words in aliases.items() for word in words.split()]
    for word,icon in sorted(choices,key=lambda pair:-len(pair[0])):
        if not prefix.lower().startswith(word.lower()): continue
        if re.match('[a-zA-Z]',word) and re.match('[a-zA-Z]',prefix[len(word):]): continue
        return icon+' '+safe(name)
    return '🖥 '+safe(name)
out=[('### ' if md else '')+machine_heading(sys.argv[2]),('🟢 监控正常' if not alerts else '有 %d 条提醒'%len(alerts))+'　｜　'+now.strftime('%m-%d %H:%M')]
for _,t in sorted(alerts,key=lambda x:-x[0])[:4]: out.append(('> ' if md else '')+t)
if len(alerts)>4: out.append('另有 %d 条提醒'%(len(alerts)-4))
def block(item):
    return ('  \n' if md else '\n').join(item[2])
out.extend([heading('📊 流量统计'),block(sections[0])])
if ps: out.append(heading('🔌 端口明细'))
for i,item in enumerate(sorted(sections[1:],key=lambda x:-x[0])):
    out.append(block(item))
    if md and len('\n\n'.join(out).encode())>15500:
        out[-1]='还有 %d 项，请在服务器查看。'%(len(ps)-i)
        break

out.append('🔄 '+'　·　'.join(footer))
print(('\n\n' if md else '\n').join(out))
'''
def patch(s):
    if hashlib.sha256(s.encode()).hexdigest()!='21e2963c8fe472e16b26a572a54ee87b472d4d8c4a746a24e6bd1a834919510c':
        sys.exit('上游构建源校验失败，未执行安装。')
    lines=s.splitlines(True)
    for i in (1903,1911,2324,2332):
        assert lines[i-1:i+3]==lines[i-5:i-1]
        lines[i-1:i+3]=['']*4
    s=''.join(lines)
    for v in ['vps_rx','vps_tx','m_rx','m_tx']:
        s=s.replace('$(('+v+' * 2))','$'+v)
    s=s.replace('in*2 + out*2','in + out').replace('整机伪端口按计费口径预乘（双向乘2/单向乘1）','双向收发各计一次').replace('上行(入站)','入站(RX)').replace('下行(出站)','出站(TX)')
    s=s.replace('delta_rx=$current_rx\n            delta_tx=$current_tx\n        else','delta_rx=$((current_rx < last_rx ? current_rx : current_rx-last_rx))\n            delta_tx=$((current_tx < last_tx ? current_tx : current_tx-last_tx))\n        else')
    s=s.replace('if [ "$file_exists" = "false" ]; then','if [ "$file_exists" = "false" ] || ! jq -e --arg i "$iface" \' .lifetime_raw.ifaces[$i] != null \' <<< "$data" >/dev/null; then')
    helper="""list_vps_interfaces() {
    python3 - <<'DOG_WAN'
"""+WAN+"""
for i in wan_devices(): print(i)
DOG_WAN
}

vps_public_data() {
    local selected
    selected=$(list_vps_interfaces | jq -Rsc 'split("\\n") | map(select(length>0))') || return 1
    vps_read_data | jq -c --argjson devs "$selected" '.monthly.ifaces = ((.monthly.ifaces // {}) | with_entries(select(.key as $k | $devs | index($k))))'
}

"""
    s=s[:s.index('list_vps_interfaces() {')]+helper+s[s.index('vps_lock() {'):]
    for fn in ['get_vps_monthly_raw','get_vps_interface_names']:
        s=s.replace(fn+'() {\n    local data=$(vps_read_data)',fn+'() {\n    local data=$(vps_public_data)')
    s=s.replace('            --preview-panel)','''            --show-wan)
                list_vps_interfaces
                exit 0 ;;
            --preview-panel)''')
    s=s.replace('            --collect-vps-traffic)','''            --show-wan)
                list_vps_interfaces
                exit 0 ;;
            --collect-vps-traffic)''')
    s=s.replace('local ifaces=($(get_vps_interface_names))\n    if [ ${#ifaces[@]} -eq 0 ]; then\n        return 0','local ifaces=($(get_vps_interface_names))\n    if [ ${#ifaces[@]} -eq 0 ]; then\n        echo "公网出口或样本暂不可用"\n        return 0')
    s=s[:s.index('# 先写临时文件再原子替换：curl')]+"""install_update_script() {
    check_dependencies true
    echo '依赖已检查。更新程序和通知模块请重新运行 traffic-v3 单文件安装包。'
}

"""+s[s.index('create_shortcut_command() {'):]
    s=s.replace('    download_notification_modules >/dev/null 2>&1 || true','').replace('    echo "正在更新通知模块..."','').replace(' "unzip" "cron"', ' "cron"').replace('安装依赖(更新)脚本','检查系统依赖')
    return render(s)

def render(s):
    fmt="""format_text_status_message() {
    python3 - "$CONFIG_DIR" "${1:-$(hostname)}" <<'DOG_PANEL'
"""+COMMON+PANEL+"""\nDOG_PANEL
}

"""
    s=s[:s.index('format_text_status_message() {')]+fmt+s[s.index('format_markdown_status_message() {'):]
    if '            --preview-panel)' not in s:
        s=s.replace('            --collect-vps-traffic)','''            --preview-panel)
                format_text_status_message "$(jq -r '.notifications.webhook.server_name // empty' "$CONFIG_FILE")"
                exit 0 ;;
            --collect-vps-traffic)''')
    hook=r"""
# DingTalk traffic reports only. Keep the original sender and other payloads.
dog_enable_panel() {
    declare -F webhook_build_payload >/dev/null || return 0
    if ! declare -F dog_original_payload >/dev/null; then
        eval "$(declare -f webhook_build_payload | sed '1s/^webhook_build_payload/dog_original_payload/')"
    fi
    webhook_build_payload() {
        if [[ "$1" == dingtalk && "$2" == '### '* && "$2" == *'#### 📊 流量统计'* ]]; then
            jq -nc --arg m "$2" '{msgtype:"markdown",markdown:{title:($m|split("\n")[0]|ltrimstr("### ")),text:$m}}'
        else
            dog_original_payload "$@"
        fi
    }
    webhook_is_success() {
        case "$1" in
          feishu) jq -e '.code==0 or .StatusCode==0' <<< "$2" >/dev/null 2>&1 ;;
          *) jq -e '.errcode==0' <<< "$2" >/dev/null 2>&1 ;;
        esac
    }
}
"""
    if 'dog_enable_panel()' in s:
        s=s[:s.index('# DingTalk traffic reports only.')]+hook.lstrip('\n')+s[s.index('\nmain() {\n    check_root'):]
    else:
        s=s.replace('main() {\n    check_root',hook+'\nmain() {\n    check_root').replace('source "$webhook_script"', 'source "$webhook_script"; dog_enable_panel')
    assert s.count('dog_enable_panel()')==1
    subprocess.run(['bash','-n'],input=s.encode(),check=True)
    return s

def reset_once(cfg,backup):
    import time
    marker=ROOT/'.rebaseline-v32'
    if marker.exists():
        if marker.read_text().startswith('done'): print('本机已清零过，保留之后的新流量');return
        sys.exit('上次清零未完整结束，请核对备份和现场计数，未再次清零。')
    with (ROOT/'.vps.lock').open('a') as lk:
        fcntl.flock(lk,fcntl.LOCK_EX)
        for name in ('vps_traffic.json','traffic_data.json'):
            if (ROOT/name).exists(): shutil.copy2(ROOT/name,backup/name)
        n=cfg['nftables']
        cmds=[]
        ps=set(cfg['ports'])-{'00'}
        if ps:
            objs=snapshot(cfg)
            names={(k,o[k]['name']) for o in objs for k in ('counter','quota') if k in o}
            for p in sorted(ps):
                c=cfg['ports'][p]
                base='port_'+key(p,c)+'_'
                if not re.fullmatch('port_[A-Za-z0-9_]+_',base): sys.exit('计数器名称异常')
                for d in ('in','out','quota'):
                    kind='quota' if d=='quota' else 'counter'
                    if (kind,base+d) in names:
                        cmds.append('reset %s %s %s %s'%(kind,n['family'],n['table_name'],base+d))
                    elif d=='out' or (d=='in' and c.get('billing_mode','double')=='double'):
                        sys.exit('缺少端口计数器，未清零：'+p)
        raw={}
        devices=wan_devices()
        for line in Path('/proc/net/dev').read_text().splitlines()[2:]:
            iface,stats=line.strip().rsplit(':',1)
            if iface not in devices: continue
            fields=stats.split()
            raw[iface]=dict(rx_bytes=int(fields[0]),tx_bytes=int(fields[8]))
        if not raw or set(raw)!=set(devices): sys.exit('公网出口不可用，未清零')
        ts=int(time.time())
        data=dict(lifetime_raw=dict(boot_id=Path('/proc/sys/kernel/random/boot_id').read_text().strip(),updated_at=ts,ifaces=raw),
                  monthly=dict(reset_at=ts,ifaces={i:dict(rx_bytes=0,tx_bytes=0) for i in raw}))
        def write(name,value):
            with tempfile.NamedTemporaryFile(dir=str(ROOT),delete=False,mode='w') as f:
                f.write(value)
                f.flush()
                os.fsync(f.fileno())
            os.replace(f.name,ROOT/name)
        if cfg!=json.loads((ROOT/'config.json').read_text()): sys.exit('配置已变化，未清零')
        write(marker.name,'pending '+str(backup))
        if cmds:
            subprocess.run(['nft','-f','-'],input=('\n'.join(cmds)+'\n').encode(),stdout=subprocess.DEVNULL,check=True)
        write('traffic_data.json','{}')
        write('vps_traffic.json',json.dumps(data))
        write(marker.name,'done '+str(ts)+' '+str(backup))
        print('已从当前网卡读数重新起算，同时重置 %d 个端口监控项及对应已用配额。'%len(ps))

def identify(s):
    if not (re.search(r'(?m)^readonly SCRIPT_NAME="端口流量[狗犬]"$',s)
            and 'readonly CONFIG_DIR="/etc/port-traffic-dog"' in s
            and 'readonly CONFIG_FILE="$CONFIG_DIR/config.json"' in s
            and 'create_shortcut_command() {' in s):
        sys.exit('无法确认是标准端口流量狗安装，未覆盖。')
    version=re.search(r'(?m)^readonly SCRIPT_VERSION="([0-9]+(?:\.[0-9]+){1,3})"',s)
    if not version or tuple(map(int,version[1].split('.')))>(1,4,4):
        sys.exit('版本未知或高于当前上游，未降级。')
    return version[1]

def validate_config(cfg):
    if not isinstance(cfg,dict) or not isinstance(cfg.get('ports'),dict) or not isinstance(cfg.get('nftables'),dict):
        sys.exit('旧配置结构不兼容，未覆盖。')
    for p,c in cfg['ports'].items():
        if not re.fullmatch(r'[0-9]+(?:-[0-9]+)?(?:,[0-9]+(?:-[0-9]+)?)*',p) or not isinstance(c,dict):
            sys.exit('旧端口配置无法识别，未覆盖。')
        if c.get('billing_mode','double') not in ('single','double') or any(not isinstance(c.get(f,{}),dict) for f in ('quota','bandwidth_limit','expiry')):
            sys.exit('旧配置的计费、限速或额度字段不兼容，未覆盖。')
    n=cfg['nftables']
    if n.get('family') not in ('ip','inet','ip6') or not re.fullmatch('[A-Za-z_][A-Za-z0-9_]*',n.get('table_name','')):
        sys.exit('不支持该表名或协议族，未覆盖。')

def install_atomic(path,data,mode):
    with tempfile.NamedTemporaryFile(dir=str(path.parent),delete=False) as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.chmod(f.name,mode)
    os.replace(f.name,path)

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--apply',action='store_true')
    parser.add_argument('--reset-once',action='store_true')
    args=parser.parse_args()
    if os.geteuid(): sys.exit('请用 sudo python3 dog-fix.py')
    os.umask(0o077)
    wrapper=Path('/usr/local/bin/dog')
    path=Path('/usr/local/bin/port-traffic-dog.sh')
    if wrapper.is_symlink():
        path=wrapper.resolve(strict=True)
    elif wrapper.exists():
        m=re.search(r'(?m)^exec bash "(/[^"]+)" "\$@"$',wrapper.read_text())
        if m: path=Path(m[1])
        else: path=wrapper
    elif not path.exists() and Path('/root/port-traffic-dog.sh').is_file():
        path=Path('/root/port-traffic-dog.sh')
    path=path.resolve(strict=True)
    original=path.read_text()
    version=identify(original)
    print('识别到旧版',version,'路径',path)
    fixed=hashlib.sha256(original.encode()).hexdigest()=='bf869ce3a83f47f8a3bed1f7b7c66b6e110899b961c392edddc4f8d74de1f556'
    updated=Path(__file__).with_name('script').read_text()
    if hashlib.sha256(updated.encode()).hexdigest()!='bf869ce3a83f47f8a3bed1f7b7c66b6e110899b961c392edddc4f8d74de1f556':
        sys.exit('构建产物校验失败，停止。')
    print('主程序',path,'已修复' if fixed else '待修复')
    lock=(ROOT/'.restore.lock').open('a') if args.apply else None
    if lock: fcntl.flock(lock,fcntl.LOCK_EX)
    cfg=json.loads((ROOT/'config.json').read_text())
    validate_config(cfg)
    print('识别到公网出口：',', '.join(wan_devices()) or '未识别，请检查 ip route')
    rows=[]
    if set(cfg['ports'])-{'00'}:
        try: rows=snapshot(cfg)
        except subprocess.CalledProcessError:
            tables=json.loads(subprocess.check_output(['nft','-j','list','tables'],timeout=10))['nftables']
            n=cfg['nftables']
            if any(t.get('table',{}).get('name')==n['table_name'] and t['table'].get('family')==n['family'] for t in tables) or args.reset_once: raise
            print('监控表不存在，保留旧备份。请运行 sudo dog 初始化后检查。')
    dup=list(duplicates(cfg,rows))
    batch=''.join("delete rule {family} {table} {chain} handle {handle}\n".format(**r) for r in dup)
    print('待移除的重复计数或配额规则',len(dup))
    if batch:
        print(batch)
        subprocess.run(['nft','-c','-f','-'],input=batch.encode(),check=True)
    if not args.apply:
        print('只读检查结束。以下预览使用当前旧计数，未发消息。')
        subprocess.run([sys.executable,'-',str(ROOT),cfg.get('notifications',{}).get('webhook',{}).get('server_name') or '入口机'],input=(COMMON+PANEL).encode(),check=True)
        return
    if fixed and not batch and (not args.reset_once or (ROOT/'.rebaseline-v32').exists()):
        if args.reset_once: reset_once(cfg,None)
        print('无需重复修改');return
    backup=Path(tempfile.mkdtemp(prefix='dog-backup-',dir=str(ROOT)))
    shutil.copy2(path,backup/'dog.sh')
    for name in ['config.json','traffic_data.json','vps_traffic.json','reset_history.log']:
        if (ROOT/name).is_file(): shutil.copy2(ROOT/name,backup/name)
    if wrapper.is_file(): shutil.copy2(wrapper,backup/'wrapper')
    if '00' not in cfg['ports'] or not (ROOT/'notifications/webhook.sh').exists():
        print('首次升级旧结构请运行 sudo dog 初始化整机采集和通知模块。')
    (backup/'table.json').write_text(json.dumps({'nftables':rows}))
    print('本地备份',backup,flush=True)
    if path.read_text()!=original or json.loads((ROOT/'config.json').read_text())!=cfg: sys.exit('配置或脚本已更改，请重新检查。')
    if batch and list(duplicates(cfg,snapshot(cfg)))!=dup: sys.exit('规则已变化，请重新检查。')
    if not fixed:
        install_atomic(path,updated.encode(),0o755)
    if batch:
        if subprocess.run(['nft','-f','-'],input=batch.encode()).returncode:
            if not fixed: install_atomic(path,(backup/'dog.sh').read_bytes(),(backup/'dog.sh').stat().st_mode & 0o777)
            sys.exit('规则事务失败，已保留原版本。')
        if list(duplicates(cfg,snapshot(cfg))): sys.exit('仍有重复规则，请检查。')
    if not wrapper.exists():
        if not re.fullmatch(r'/[a-zA-Z0-9_./-]+',str(path)): sys.exit('程序已升级，路径不适合自动创建快捷命令。')
        install_atomic(wrapper,('#!/bin/bash\nexec bash "'+str(path)+'" "$@"\n').encode(),0o755)
    if args.reset_once: reset_once(cfg,backup);return
    print('已修复，保留旧累计值。仅预览请运行 sudo dog --preview-panel')
if sys.argv[1]=='--build':
    Path(sys.argv[3]).write_text(patch(Path(sys.argv[2]).read_text()))
else:
    main()
PYFIX
target=/usr/local/bin/port-traffic-dog.sh
# zywe03/realm-xwPF @ 96ab23e86b2f9ce16257e9e98b915fe8f2cb2d5b
# MIT License

# Copyright (c) 2025 zywe

# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:

# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.

# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.
python3 - "$work" <<'DOG_SOURCE'
import base64,gzip,hashlib,sys
from pathlib import Path
def unpack(name,checksum,data):
    raw=gzip.decompress(base64.b64decode(data))
    if hashlib.sha256(raw).hexdigest()!=checksum: raise SystemExit(name+' 校验失败')
    (Path(sys.argv[1])/name).write_bytes(raw)
unpack('up','21e2963c8fe472e16b26a572a54ee87b472d4d8c4a746a24e6bd1a834919510c','''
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
m079Az8Zo2WtTQIA
''')
unpack('webhook.sh','60bf21fc44eb75280b739a7f977462b59c5a32905746d412b13c7454f44cfe50','''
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
wQv4MAAA
''')
unpack('telegram.sh','db9af533669805fc1041f604fab60f3a8d2bac0a09711fe11883b887871a4800','''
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
''')
DOG_SOURCE
bash -n "$work/webhook.sh"
bash -n "$work/telegram.sh"
install_modules() (
    set -e
    local dir=/etc/port-traffic-dog/notifications file tmp backup=
    [[ ! -L /etc/port-traffic-dog && ! -L $dir ]] || exit 1
    mkdir -p "$dir"
    for file in webhook.sh telegram.sh; do
        if [[ -e $dir/$file ]]; then
            cmp -s "$work/$file" "$dir/$file" && continue
            if [[ -z $backup ]]; then
                backup=$(mktemp -d /etc/port-traffic-dog/dog-modules-XXXXXXXX)
                echo "旧通知模块备份 $backup"
            fi
            cp -a "$dir/$file" "$backup/"
        fi
        tmp=$(mktemp "$dir/.dog-XXXXXXXX")
        install -m755 "$work/$file" "$tmp"
        mv -fT "$tmp" "$dir/$file"
    done
    return 0
)
python3 "$work/fix.py" --build "$work/up" "$work/script"
bash -n "$work/script"
echo "bf869ce3a83f47f8a3bed1f7b7c66b6e110899b961c392edddc4f8d74de1f556  $work/script" | sha256sum -c -
if [[ $mode != --self-test && ( -e /usr/local/bin/dog || -e $target || -e /root/port-traffic-dog.sh ) ]]; then
    if [[ $mode == --reset-once ]]; then python3 "$work/fix.py" --apply --reset-once; elif [[ $mode == --check ]]; then python3 "$work/fix.py"; else python3 "$work/fix.py" --apply; fi
    if [[ $mode != --check ]]; then install_modules; fi
    exit 0
fi
if [[ $mode != --apply && $mode != --reset-once ]]; then echo '构建通过，未安装'; exit; fi
if [[ -e /etc/port-traffic-dog/config.json ]]; then echo '存在旧配置但找不到原程序，请先核对安装路径'; exit 1; fi
install_modules
install -D -m755 "$work/script" "$target"
printf '#!/bin/bash\nexec bash "%s" "$@"\n' "$target" > "$work/dog"
install -m755 "$work/dog" /usr/local/bin/dog
bash "$target"
