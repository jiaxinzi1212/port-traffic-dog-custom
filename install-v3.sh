#!/usr/bin/env bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
mode=${1:---apply}
case "$mode" in --check|--apply|--self-test) ;; *) exit 2;; esac
if [[ $mode != --self-test && $EUID != 0 ]]; then echo '请使用 sudo bash'; exit 1; fi
if ! command -v python3 >/dev/null; then
    [[ $mode == --apply ]] || exit 1
    apt-get update && apt-get install -y python3 || exit 1
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/fix.py" <<'PYFIX'
#!/usr/bin/env python3
"""端口流量狗 1.4.4 离线修复。默认只检查，--apply 才修改。"""
import os,sys,re,json,hashlib,subprocess,tempfile,shutil,fcntl,argparse
from pathlib import Path
ROOT=Path('/etc/port-traffic-dog')
KNOWN={'21e2963c8fe472e16b26a572a54ee87b472d4d8c4a746a24e6bd1a834919510c',
       'e8390374934690d9b18cad35884505376580c2dda2b0cbc7cf1b18047243d99a'}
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
def detail(c,b):
    q=c.get('quota') or {}
    limit=str(q.get('monthly_limit','unlimited'))
    m=re.fullmatch(r'(\d+)([MGT])B?',limit.upper())
    if q.get('enabled',True) and m and int(m[1]):
        cap=int(m[1])*1024**('MGT'.index(m[2])+2)
        if b is not None:
            pct=100*b/cap
            k=min(10,b*10//cap)
            print(('⚠ 已超限 ' if b>=cap else '')+'▰'*k+'▱'*(10-k)+' %.1f%%'%pct)
        print('额度 '+size(cap)+(' · 每月 %s 日重置'%q['reset_day'] if q.get('reset_day') else ''))
    rate=c.get('bandwidth_limit') or {}
    if rate.get('enabled') and rate.get('rate') not in (None,'unlimited'): print('限速 '+clean(rate['rate']))
    exp=(c.get('expiry') or {}).get('expire_date')
    if exp: print(('⚠ 已截止 ' if str(now.date())>=exp else '截止 ')+clean(exp))
def show(c,rx,tx):
    single=c.get('billing_mode')=='single'
    b=tx if single else rx+tx
    print(('仅出站  ' if single else '双向  ')+size(b))
    if rx is not None: print('↓ 收 '+size(rx)+'   ↑ 发 '+size(tx))
    detail(c,b)
print('📡 流量狗｜'+clean(sys.argv[2]))
print(now.strftime('%m-%d %H:%M · 北京时间'))
print('\n▌整机 · 自重置以来')
try:
    data=json.loads((root/'vps_traffic.json').read_text())
    monthly=data['monthly']
    items=monthly['ifaces']
    stamp=datetime.fromtimestamp(data['lifetime_raw']['updated_at'],tz)
    print('采样 '+stamp.strftime('%m-%d %H:%M')+(' ⚠ 数据可能过期' if (now-stamp).total_seconds()>180 else ''))
    if monthly.get('reset_at'): print('起算 '+datetime.fromtimestamp(monthly['reset_at'],tz).strftime('%Y-%m-%d %H:%M'))
    if not items: raise ValueError()
    for i,v in items.items():
        print(i+'  ↓ '+size(v['rx_bytes'])+'  ↑ '+size(v['tx_bytes']))
    if len(items)>1: print('多网卡相加，可能含内网或重复路径')
    show(ports.get('00',{}),sum(v['rx_bytes'] for v in items.values()),sum(v['tx_bytes'] for v in items.values()))
except (OSError,KeyError,TypeError,ValueError): print('⚠ 缺少完整网卡样本')
ps=[p for p in ports if p!='00']
print('\n▌端口 · %d 项 · 各自重置后累计'%len(ps))
if ps:
    try: rows=snapshot(cfg)
    except (OSError,subprocess.SubprocessError,ValueError,KeyError): rows=[]
    counters={o['counter']['name']:o['counter']['bytes'] for o in rows if 'counter' in o}
    refs={e['counter'] for o in rows for e in o.get('rule',{}).get('expr',[]) if isinstance(e.get('counter'),str)}
    if list(duplicates(cfg,rows)): print('⚠ 存在重复规则，读数可能偏高')
    for p in ps:
        c=ports[p]
        print('\n● '+p+(' · '+clean(c['remark']) if c.get('remark') else ''))
        base='port_'+key(p,c)+'_'
        try:
            def get(d):
                if base+d not in refs: raise KeyError()
                return counters[base+d]
            show(c,None if c.get('billing_mode')=='single' else get('in'),get('out'))
        except KeyError:
            print('⚠ 计数器或规则缺失，无法统计')
            detail(c,None)
    print('\n端口与整机分开统计，请勿相加。')
'''
def patch(s):
    if hashlib.sha256(s.encode()).hexdigest() not in KNOWN: raise SystemExit('主脚本与指定版本不同，停止修改。')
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
    fmt="""format_text_status_message() {
    python3 - "$CONFIG_DIR" "${1:-$(hostname)}" <<'DOG_PANEL'
"""+COMMON+PANEL+"""\nDOG_PANEL
}

"""
    s=s[:s.index('format_text_status_message() {')]+fmt+s[s.index('format_markdown_status_message() {'):]
    s=s.replace('            --collect-vps-traffic)','''            --preview-panel)
                format_text_status_message "$(jq -r '.notifications.webhook.server_name // empty' "$CONFIG_FILE")"
                exit 0 ;;
            --collect-vps-traffic)''')
    subprocess.run(['bash','-n'],input=s.encode(),check=True)
    return s

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--apply',action='store_true')
    args=parser.parse_args()
    if os.geteuid(): sys.exit('请用 sudo python3 dog-fix.py')
    os.umask(0o077)
    wrapper=Path('/usr/local/bin/dog')
    path=Path('/usr/local/bin/port-traffic-dog.sh')
    if wrapper.exists():
        m=re.search(r'(?m)^exec bash "(/[^"]+)" "\$@"$',wrapper.read_text())
        if not m: sys.exit('无法确认 dog 路径，停止。')
        path=Path(m[1])
    path=path.resolve(strict=True)
    original=path.read_text()
    fixed=hashlib.sha256(original.encode()).hexdigest()=='0f01c70467a80b31a87e8e774bf5464b518e3194cbe20be6a10fc3166f936dbb'
    updated=original if fixed else patch(original)
    print('主程序',path,'已修复' if fixed else '待修复')
    lock=(ROOT/'.restore.lock').open('a') if args.apply else None
    if lock: fcntl.flock(lock,fcntl.LOCK_EX)
    cfg=json.loads((ROOT/'config.json').read_text())
    n=cfg['nftables']
    if n['family'] not in ('ip','inet','ip6') or not re.fullmatch('[A-Za-z_][A-Za-z0-9_]*',n['table_name']): sys.exit('不支持该表名或协议族')
    rows=snapshot(cfg) if set(cfg['ports'])-{'00'} else []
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
    if fixed and not batch: print('无需重复修改');return
    backup=Path(tempfile.mkdtemp(prefix='dog-backup-',dir=str(ROOT)))
    shutil.copy2(path,backup/'dog.sh')
    (backup/'table.json').write_text(json.dumps({'nftables':rows}))
    print('本地备份',backup,flush=True)
    if path.read_text()!=original or json.loads((ROOT/'config.json').read_text())!=cfg: sys.exit('配置或脚本已更改，请重新检查。')
    if batch and list(duplicates(cfg,snapshot(cfg)))!=dup: sys.exit('规则已变化，请重新检查。')
    if not fixed:
        with tempfile.NamedTemporaryFile(dir=str(path.parent),delete=False) as f:
            f.write(updated.encode())
        os.chmod(f.name,0o755)
        os.replace(f.name,path)
    if batch:
        if subprocess.run(['nft','-f','-'],input=batch.encode()).returncode:
            sys.exit('脚本已更新，但规则事务失败。请重新检查，暂勿采信统计。')
        if list(duplicates(cfg,snapshot(cfg))): sys.exit('仍有重复规则，请检查。')
    print('已修复，保留旧累计值。仅预览请运行 sudo dog --preview-panel')
if sys.argv[1]=='--build':
    Path(sys.argv[3]).write_text(patch(Path(sys.argv[2]).read_text()))
else:
    main()
PYFIX
target=/usr/local/bin/port-traffic-dog.sh
if [[ $mode != --self-test && ( -e /usr/local/bin/dog || -e $target ) ]]; then
    if [[ $mode == --check ]]; then python3 "$work/fix.py"; else python3 "$work/fix.py" --apply; fi
    exit
fi
curl -fsSL --retry 3 https://raw.githubusercontent.com/zywe03/realm-xwPF/96ab23e86b2f9ce16257e9e98b915fe8f2cb2d5b/port-traffic-dog.sh -o "$work/up"
python3 "$work/fix.py" --build "$work/up" "$work/script"
bash -n "$work/script"
echo "0f01c70467a80b31a87e8e774bf5464b518e3194cbe20be6a10fc3166f936dbb  $work/script" | sha256sum -c -
if [[ $mode != --apply ]]; then echo '构建通过，未安装'; exit; fi
if [[ -e /etc/port-traffic-dog/config.json ]]; then echo '存在旧配置但找不到原程序，请先核对安装路径'; exit 1; fi
install -D -m755 "$work/script" "$target"
printf '#!/bin/bash\nexec bash "%s" "$@"\n' "$target" > "$work/dog"
install -m755 "$work/dog" /usr/local/bin/dog
bash "$target"
