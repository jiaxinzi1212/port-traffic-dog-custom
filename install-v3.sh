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
    fixed=hashlib.sha256(original.encode()).hexdigest()=='fdaf154cd446b69f53988dce3c5e17fa39b3d342ff90a7a17fba3545a82e8d6c'
    updated=Path(__file__).with_name('script').read_text()
    if hashlib.sha256(updated.encode()).hexdigest()!='fdaf154cd446b69f53988dce3c5e17fa39b3d342ff90a7a17fba3545a82e8d6c':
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
curl -fsSL --retry 3 https://raw.githubusercontent.com/zywe03/realm-xwPF/96ab23e86b2f9ce16257e9e98b915fe8f2cb2d5b/port-traffic-dog.sh -o "$work/up"
python3 "$work/fix.py" --build "$work/up" "$work/script"
bash -n "$work/script"
echo "fdaf154cd446b69f53988dce3c5e17fa39b3d342ff90a7a17fba3545a82e8d6c  $work/script" | sha256sum -c -
if [[ $mode != --self-test && ( -e /usr/local/bin/dog || -e $target || -e /root/port-traffic-dog.sh ) ]]; then
    if [[ $mode == --reset-once ]]; then python3 "$work/fix.py" --apply --reset-once; elif [[ $mode == --check ]]; then python3 "$work/fix.py"; else python3 "$work/fix.py" --apply; fi
    exit
fi
if [[ $mode != --apply && $mode != --reset-once ]]; then echo '构建通过，未安装'; exit; fi
if [[ -e /etc/port-traffic-dog/config.json ]]; then echo '存在旧配置但找不到原程序，请先核对安装路径'; exit 1; fi
install -D -m755 "$work/script" "$target"
printf '#!/bin/bash\nexec bash "%s" "$@"\n' "$target" > "$work/dog"
install -m755 "$work/dog" /usr/local/bin/dog
bash "$target"
