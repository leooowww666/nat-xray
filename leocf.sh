#!/usr/bin/env bash
# LeoCF manager
# Debian / Ubuntu + systemd; run as root.
set -Eeuo pipefail

APP_NAME="vless-xhttp"
INSTALL_DIR="/usr/local/lib/${APP_NAME}"
BASE_DIR="/etc/${APP_NAME}"
INSTANCES_DIR="${BASE_DIR}/instances"
SERVICE_TEMPLATE="/etc/systemd/system/${APP_NAME}@.service"
SERVICE_USER="${APP_NAME}"
RED='\033[31m'; GREEN='\033[32m'; YELLOW='\033[33m'; BLUE='\033[36m'; NC='\033[0m'
info(){ echo -e "${BLUE}[信息]${NC} $*"; }
ok(){ echo -e "${GREEN}[完成]${NC} $*"; }
warn(){ echo -e "${YELLOW}[注意]${NC} $*"; }
err(){ echo -e "${RED}[错误]${NC} $*" >&2; }
die(){ err "$*"; exit 1; }
menu_top(){
  if [[ -t 1 && ${TERM:-} != dumb ]]; then printf '\033[2J\033[H'; fi
}
pause(){ read -r -p "按回车键继续..." _; }
check_root(){
  [[ ${EUID} -eq 0 ]] || die "请使用 root 用户运行：bash $0"
  [[ -d /run/systemd/system ]] || die "当前脚本仅支持使用 systemd 的 Debian/Ubuntu 系统。"
}
install_dependencies(){
  local missing=()
  for c in curl unzip python3 openssl ss; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
  ((${#missing[@]} == 0)) && return
  info "正在安装依赖：${missing[*]}"
  command -v apt-get >/dev/null 2>&1 || die "请先手动安装 curl unzip python3 openssl iproute2 ca-certificates。"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y curl unzip python3 openssl iproute2 ca-certificates
}
get_xray_asset(){
  python3 - <<'PY'
import json, platform, sys, urllib.request
arch = platform.machine().lower()
names = {
    "x86_64": "Xray-linux-64.zip", "amd64": "Xray-linux-64.zip",
    "aarch64": "Xray-linux-arm64-v8a.zip", "arm64": "Xray-linux-arm64-v8a.zip",
    "armv7l": "Xray-linux-arm32-v7a.zip",
}
asset_name = names.get(arch)
if not asset_name:
    sys.exit("不支持的 CPU 架构: " + arch)
req = urllib.request.Request("https://api.github.com/repos/XTLS/Xray-core/releases/latest",
                             headers={"User-Agent": "vless-xhttp-installer"})
with urllib.request.urlopen(req, timeout=30) as r:
    release = json.load(r)
for asset in release.get("assets", []):
    if asset.get("name") == asset_name:
        print(release.get("tag_name", "latest"))
        print(asset["browser_download_url"])
        break
else:
    sys.exit("最新版本中没有找到对应架构的 Xray 安装包: " + asset_name)
PY
}
install_xray(){
  install_dependencies
  mkdir -p "$INSTALL_DIR" "$INSTANCES_DIR"
  local meta version url tmp
  if [[ -x "${INSTALL_DIR}/xray" ]]; then return; fi
  meta="$(get_xray_asset)" || die "获取 Xray 下载地址失败，请检查网络或 GitHub 访问。"
  version="$(printf '%s\n' "$meta" | sed -n '1p')"
  url="$(printf '%s\n' "$meta" | sed -n '2p')"
  [[ -n "$url" ]] || die "没有取得 Xray 下载地址。"
  tmp="$(mktemp -d)"
  info "正在下载 Xray ${version} ..."
  curl -fL --retry 3 --connect-timeout 15 "$url" -o "$tmp/xray.zip"
  unzip -oq "$tmp/xray.zip" xray -d "$tmp"
  [[ -s "$tmp/xray" ]] || die "安装包中没有找到 xray 主程序。"
  install -m 0755 "$tmp/xray" "${INSTALL_DIR}/xray"
  rm -rf "$tmp"
  ok "Xray ${version} 已安装。"
}
ensure_service_user(){
  if ! id "$SERVICE_USER" >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
    id -u "$SERVICE_USER" > "$BASE_DIR/created-user"
  fi
}
install_service_template(){
  cat > "$SERVICE_TEMPLATE" <<EOF
[Unit]
Description=VLESS XHTTP instance %i
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
NoNewPrivileges=true
CapabilityBoundingSet=
AmbientCapabilities=
LimitNOFILE=1048576
ExecStart=${INSTALL_DIR}/xray run -config ${INSTANCES_DIR}/%i/config.json
Restart=on-failure
RestartSec=3
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadOnlyPaths=${INSTANCES_DIR}/%i

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}
valid_port(){ [[ "$1" =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }
valid_domain(){ [[ "$1" =~ ^[A-Za-z0-9.-]+$ && "$1" != .* && "$1" != *. && "$1" == *.* ]]; }
urlencode(){
  python3 - "$1" <<'PY'
import sys
from urllib.parse import quote
print(quote(sys.argv[1], safe=""))
PY
}
next_line_name(){
  local max=0 d n
  for d in "$INSTANCES_DIR"/line[0-9]* /root/SSL[0-9]*; do
    [[ -d "$d" && ${d##*/} =~ ^(line|SSL)([0-9]{2,})$ ]] || continue
    n=${BASH_REMATCH[2]}
    if ((10#$n > max)); then max=$((10#$n)); fi
  done
  printf 'line%02d' "$((max+1))"
}
feature_of(){
  [[ -f "$1/feature" ]] && cat "$1/feature" || echo ""
}
list_feature_lines(){
  local feature="$1" d f
  shopt -s nullglob
  for d in "$INSTANCES_DIR"/line[0-9]*; do
    [[ -d "$d" && ! -L "$d" && ${d##*/} =~ ^line[0-9]{2,}$ ]] || continue
    f="$(feature_of "$d")"
    [[ "$f" == "$feature" ]] && printf '%s\n' "${d##*/}"
  done
  shopt -u nullglob
}
select_target_line(){
  local feature="$1" lines=() item choice
  mapfile -t lines < <(list_feature_lines "$feature")
  if ((${#lines[@]})); then
    echo
    warn "检测到已有同类线路："
    local i=1
    for item in "${lines[@]}"; do
      local p
      p="$(python3 - "$INSTANCES_DIR/$item/config.json" <<'PY'
import json,sys
try:
 d=json.load(open(sys.argv[1])); print(d["inbounds"][0]["port"])
except Exception: print("?")
PY
)"
      printf '  %d. 线路 %s   端口：%s\n' "$i" "${item#line}" "$p"
      ((i+=1))
    done
    echo "========================================="
    echo
    echo "1. 新增线路（默认）"
    echo "2. 覆盖已有线路"
    echo
    echo "0. 返回"
    read -r -p "请选择: " choice
    case "${choice:-1}" in
      2)
        read -r -p "请输入要覆盖的序号 [1-${#lines[@]}]: " choice
        [[ "$choice" =~ ^[0-9]+$ ]] && ((10#$choice>=1 && 10#$choice<=${#lines[@]})) || return 1
        TARGET_LINE="${lines[$((10#$choice-1))]}"
        TARGET_MODE="overwrite"
        ;;
      1) TARGET_LINE="$(next_line_name)"; TARGET_MODE="new" ;;
      *) return 1 ;;
    esac
  else
    TARGET_LINE="$(next_line_name)"
    TARGET_MODE="new"
    info "尚无此功能的线路，将创建线路 ${TARGET_LINE#line}。"
  fi
}
# Only the direct connection's country code is used. Never send a node URL.
geo_prefix=''
load_geo(){
  [[ -z $geo_prefix ]] || return 0
  local cc
  cc=$(curl -q -fsS --max-time 5 --noproxy '*' https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null |
       sed -n 's/^loc=\([A-Z][A-Z]\)\r*$/\1/p') || cc=''
  geo_prefix=$(python3 - "$cc" <<'PY'
import sys
cc=sys.argv[1]
regions="""北美 CA加拿大 US美国 MX墨西哥 GL格陵兰 PM圣皮埃尔和密克隆 BM百慕大 BZ伯利兹 CR哥斯达黎加 SV萨尔瓦多 GT危地马拉 HN洪都拉斯 NI尼加拉瓜 PA巴拿马 AI安圭拉 AG安提瓜和巴布达 AW阿鲁巴 BS巴哈马 BB巴巴多斯 BQ荷属加勒比区 VG英属维尔京群岛 KY开曼群岛 CU古巴 CW库拉索 DM多米尼克 DO多米尼加 GD格林纳达 GP瓜德罗普 HT海地 JM牙买加 MQ马提尼克 MS蒙特塞拉特 PR波多黎各 BL圣巴泰勒米 KN圣基茨和尼维斯 LC圣卢西亚 MF法属圣马丁 VC圣文森特和格林纳丁斯 SX荷属圣马丁 TT特立尼达和多巴哥 TC特克斯和凯科斯群岛 VI美属维尔京群岛
南美 AR阿根廷 BO玻利维亚 BR巴西 CL智利 CO哥伦比亚 EC厄瓜多尔 FK福克兰群岛 GF法属圭亚那 GY圭亚那 PY巴拉圭 PE秘鲁 SR苏里南 UY乌拉圭 VE委内瑞拉
欧洲 AL阿尔巴尼亚 AD安道尔 AT奥地利 AX奥兰群岛 BY白俄罗斯 BE比利时 BA波黑 BG保加利亚 HR克罗地亚 CZ捷克 DK丹麦 EE爱沙尼亚 FO法罗群岛 FI芬兰 FR法国 DE德国 GI直布罗陀 GR希腊 GG根西岛 VA梵蒂冈 HU匈牙利 IS冰岛 IE爱尔兰 IM马恩岛 IT意大利 JE泽西岛 LV拉脱维亚 LI列支敦士登 LT立陶宛 LU卢森堡 MT马耳他 MD摩尔多瓦 MC摩纳哥 ME黑山 NL荷兰 MK北马其顿 NO挪威 PL波兰 PT葡萄牙 RO罗马尼亚 RU俄罗斯 SM圣马力诺 RS塞尔维亚 SK斯洛伐克 SI斯洛文尼亚 ES西班牙 SJ斯瓦尔巴和扬马延 SE瑞典 CH瑞士 UA乌克兰 GB英国 XK科索沃
亚洲 AF阿富汗 AM亚美尼亚 AZ阿塞拜疆 BH巴林 BD孟加拉国 BT不丹 BN文莱 KH柬埔寨 CN中国 HK中国香港 MO中国澳门 TW中国台湾 CY塞浦路斯 GE格鲁吉亚 IN印度 ID印度尼西亚 IR伊朗 IQ伊拉克 IL以色列 JP日本 JO约旦 KZ哈萨克斯坦 KP朝鲜 KR韩国 KW科威特 KG吉尔吉斯斯坦 LA老挝 LB黎巴嫩 MY马来西亚 MV马尔代夫 MN蒙古 MM缅甸 NP尼泊尔 OM阿曼 PK巴基斯坦 PS巴勒斯坦 PH菲律宾 QA卡塔尔 SA沙特阿拉伯 SG新加坡 LK斯里兰卡 SY叙利亚 TJ塔吉克斯坦 TH泰国 TL东帝汶 TR土耳其 TM土库曼斯坦 AE阿联酋 UZ乌兹别克斯坦 VN越南 YE也门
非洲 DZ阿尔及利亚 AO安哥拉 BJ贝宁 BW博茨瓦纳 BF布基纳法索 BI布隆迪 CV佛得角 CM喀麦隆 CF中非 TD乍得 KM科摩罗 CG刚果（布） CD刚果（金） CI科特迪瓦 DJ吉布提 EG埃及 GQ赤道几内亚 ER厄立特里 SZ斯威士兰 ET埃塞俄比亚 GA加蓬 GM冈比亚 GH加纳 GN几内亚 GW几内亚比绍 KE肯尼亚 LS莱索托 LR利比里亚 LY利比亚 MG马达加斯加 MW马拉维 ML马里 MR毛里塔尼亚 MU毛里求斯 YT马约特 MA摩洛哥 MZ莫桑比克 NA纳米比亚 NE尼日尔 NG尼日利亚 RE留尼汪 RW卢旺达 SH圣赫勒拿 ST圣多美和普林西比 SN塞内加尔 SC塞舌尔 SL塞拉利昂 SO索马里 ZA南非 SS南苏丹 SD苏丹 TZ坦桑尼亚 TG多哥 TN突尼斯 UG乌干达 EH西撒哈拉 ZM赞比亚 ZW津巴布韦 IO英属印度洋领地
大洋洲 AS美属萨摩亚 AU澳大利亚 CX圣诞岛 CC科科斯群岛 CK库克群岛 FJ斐济 PF法属波利尼西亚 GU关岛 KI基里巴斯 MH马绍尔群岛 FM密克罗尼西亚 NR瑙鲁 NC新喀里多尼亚 NZ新西兰 NU纽埃 NF诺福克岛 MP北马里亚纳群岛 PW帕劳 PG巴布亚新几内亚 PN皮特凯恩群岛 WS萨摩亚 SB所罗门群岛 TK托克劳 TO汤加 TV图瓦卢 UM美国本土外小岛屿 VU瓦努阿图 WF瓦利斯和富图纳
南极洲 AQ南极洲 BV布韦岛 TF法属南部领地 GS南乔治亚和南桑威奇群岛 HM赫德岛和麦克唐纳群岛"""
for row in regions.splitlines():
    continent,*places=row.split()
    for place in places:
        if place[:2]==cc:
            flag=''.join(chr(0x1f1e6+ord(c)-65) for c in cc)
            print(flag+continent+'·'+place[2:])
            sys.exit()
print('未知地区')
PY
) || geo_prefix='未知地区'
}
node_name(){
  local prefix=$geo_prefix suffix='' existing=''
  if [[ $prefix == 未知地区 && -s "$INSTANCES_DIR/$1/client.txt" ]]; then
    existing=$(python3 - "$INSTANCES_DIR/$1/client.txt" <<'PY'
import sys,re,urllib.parse
name=urllib.parse.unquote(open(sys.argv[1],encoding='utf8').read().strip().partition('#')[2])
if re.fullmatch(r'[🇦-🇿]{2}[^|\r\n]+·[^|\r\n]+\|[0-9]+( TLS)?',name) and name.isprintable():
    print(name.split('|')[0])
PY
) || existing=''
    prefix=${existing:-$prefix}
  fi
  if [[ $2 == 2 ]]; then suffix=' TLS'; fi
  printf '%s|%s%s' "$prefix" "${1#line}" "$suffix"
}
make_client_link(){
  local uuid="$1" connect_host="$2" tls_domain="$3" path="$4" mode="$5"
  local e_path e_host e_sni e_extra e_name
  e_path="$(urlencode "$path")"; e_host="$(urlencode "$tls_domain")"
  e_sni="$(urlencode "$tls_domain")"
  e_extra='%7B%22xPaddingBytes%22%3A%22100-1000%22%7D'
  e_name="$(urlencode "$6")"
  printf 'vless://%s@%s:443?encryption=none&security=tls&sni=%s&fp=chrome&alpn=h2&type=xhttp&host=%s&path=%s&mode=%s&extra=%s#%s\n' \
    "$uuid" "$connect_host" "$e_sni" "$e_host" "$e_path" "$mode" "$e_extra" "$e_name"
}
prepare_certificate_files(){
  local number="$1" cert_dir="$2"
  local file
  [[ ! -L "$cert_dir" ]] || die "证书目录不能是符号链接"
  mkdir -p -m 0700 "$cert_dir"
  chmod 0700 "$cert_dir"
  for file in "$cert_dir/$number.pem" "$cert_dir/$number.key"; do
    [[ ! -L "$file" ]] || die "证书文件不能是符号链接"
    if [[ ! -e "$file" ]]; then (umask 077; set -C; : > "$file"); fi
    [[ -f "$file" ]] || die "证书路径不是普通文件"
    chmod 0600 "$file"
  done
  info "证书编辑目录（保留已有内容）：${cert_dir}"
  info "请手动填写以下文件，已有正确内容可直接复用："
  echo "  证书：${cert_dir}/${number}.pem"
  echo "  私钥：${cert_dir}/${number}.key"
}
validate_certificate_pair(){
  local cert="$1" key="$2" cert_pub key_pub details
  details="$(printf '%s' "$cert" | openssl x509 -noout -subject -issuer -dates 2>&1)" || {
    err "证书 PEM 无法解析：$details"; return 1;
  }
  printf '%s' "$cert" | openssl x509 -checkend 0 -noout >/dev/null 2>&1 || {
    err "证书已过期或无法确认有效期。"; return 1;
  }
  printf '%s' "$key" | openssl pkey -noout -check >/dev/null 2>&1 || {
    err "私钥 PEM 无法解析，或私钥格式不受支持。"; return 1;
  }
  cert_pub="$(printf '%s' "$cert" | openssl x509 -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | base64 -w0)" || return 1
  key_pub="$(printf '%s' "$key" | openssl pkey -pubout -outform DER 2>/dev/null | base64 -w0)" || return 1
  [[ -n "$cert_pub" && "$cert_pub" == "$key_pub" ]] || {
    err "证书与私钥不匹配。"; return 1;
  }
  echo "$details"
}
collect_confirmed_certificate(){
  local number="$1" cert_file="$2" key_file="$3" cert key details
  while true; do
    read -r -p "请问是否已经完成${number}证书、秘钥的修改？回车=已完成" _
    if [[ ! -s "$cert_file" || ! -s "$key_file" ]]; then
      warn "证书或私钥文件为空，请先修改对应文件。"
      continue
    fi
    cert="$(cat "$cert_file")"
    key="$(cat "$key_file")"
    if ! details="$(validate_certificate_pair "$cert" "$key")"; then
      warn "证书或私钥校验未通过。请修改文件后按回车重新校验。"
      continue
    fi
    echo
    echo "========== 证书信息 =========="
    printf '%s\n' "$details"
    echo "私钥：已读取（不显示内容）"
    echo "证书与私钥匹配：是"
    echo "=============================="
    CERT_CONTENT="$cert"
    KEY_CONTENT="$key"
    return 0
  done
}
choose_port(){
  python3 - "$INSTANCES_DIR" "$1" "$2" <<'PY'
import json, pathlib, random, re, socket, subprocess, sys
base, line, requested = sys.argv[1:]
used, own = set(), set()
for warp in pathlib.Path(base).parent.glob("warp/warp[0-9]*/config.json"):
    used.update(int(i["port"]) for i in json.loads(warp.read_text())["inbounds"])
for d in pathlib.Path(base).glob("line*"):
    if not re.fullmatch(r"line[0-9]{2,}", d.name) or not d.is_dir(): continue
    cfg = d / "config.json"
    if not cfg.exists(): continue
    try:
        ports = {int(x["port"]) for x in json.loads(cfg.read_text())["inbounds"]}
    except (ValueError, KeyError, TypeError, OSError):
        sys.exit(f"无法读取 {cfg} 的端口，请检查后重试")
    (own if d.name == line else used).update(ports)
listeners = subprocess.check_output(["ss", "-H", "-lnt"], text=True)
busy = {int(row.split()[3].rsplit(":", 1)[1]) for row in listeners.splitlines() if row.strip()}
if requested:
    candidates = [int(requested)]
else:
    candidates = list(range(10000, 20001))
    random.SystemRandom().shuffle(candidates)
for port in candidates:
    if port in used: continue
    if requested and port in own:
        print(port)
        break
    if port in own or port in busy: continue
    with socket.socket() as sock:
        try: sock.bind(("0.0.0.0", port))
        except OSError: continue
    print(port)
    break
else:
    sys.exit("端口已被占用或已分配给其他线路，或随机范围内没有空闲端口")
PY
}
check_listener(){
  python3 - "$1" "$2" "$3" <<'PY'
import pathlib, socket, ssl, sys, time
port, domain, cert = sys.argv[1:]
if cert:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    pem = pathlib.Path(cert).read_text().split("-----END CERTIFICATE-----")[0]
    expected = ssl.PEM_cert_to_DER_cert(pem.strip()+"\n-----END CERTIFICATE-----")
for attempt in range(10):
    try:
        with socket.create_connection(("127.0.0.1", int(port)), timeout=1) as sock:
            if cert:
                with ctx.wrap_socket(sock, server_hostname=domain) as tls:
                    if tls.getpeercert(binary_form=True) != expected:
                        sys.exit("本机监听端口返回的证书与本线路不一致")
        break
    except OSError as exc:
        if attempt == 9: sys.exit(f"本机端口 {port} 检查失败：{exc}")
        time.sleep(.3)
PY
}
write_config(){
  local dir="$1" feature="$2" port="$3" uuid="$4" path="$5"
  local cert_file="$6" key_file="$7"
  python3 - "$dir/config.json" "$feature" "$port" "$uuid" "$path" "$cert_file" "$key_file" <<'PY'
import json,sys
out,feature,port,uuid,path,cert,key=sys.argv[1:]
inbound={
 "tag":"vless-xhttp-in","listen":"0.0.0.0","port":int(port),"protocol":"vless",
 "settings":{"clients":[{"id":uuid}],"decryption":"none"},
 "streamSettings":{"network":"xhttp","security":"tls" if feature=="2" else "none",
                   "xhttpSettings":{"path":path,"mode":"auto"}}
}
if feature=="2":
 inbound["streamSettings"]["tlsSettings"]={"certificates":[{"certificateFile":cert,"keyFile":key}]}
config={"log":{"loglevel":"warning"},"inbounds":[inbound],
        "outbounds":[{"protocol":"freedom","tag":"direct"}]}
with open(out,"w",encoding="utf-8") as f:
 json.dump(config,f,ensure_ascii=False,indent=2); f.write("\n")
PY
}

confirm(){
  local answer
  while true; do
    printf '%s\n确定，输入1\n取消，输入2\n\n返回，输入0\n' "$1"
    read -r -p "请输入：" answer || return 2
    case "$answer" in 1) return 0;; 2) return 1;; 0) return 2;; *) warn "请输入 1、2 或 0";; esac
  done
}
audit(){
  (umask 077; mkdir -p "$BASE_DIR"; printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$BASE_DIR/actions.log"
   if (( $(stat -c %s "$BASE_DIR/actions.log") > 1048576 )); then
     tail -c 1000000 "$BASE_DIR/actions.log" > "$BASE_DIR/actions.tmp" && mv "$BASE_DIR/actions.tmp" "$BASE_DIR/actions.log"
   fi) || warn "写入操作记录失败"
}
installed(){
  [[ $1 =~ ^line[0-9]{2,}$ && ! -L "$INSTANCES_DIR/$1" && -s "$INSTANCES_DIR/$1/config.json" ]]
}
lines(){
  local d
  for d in "$INSTANCES_DIR"/line[0-9]*; do
    if installed "${d##*/}"; then echo "${d##*/}"; fi
  done | sort -V
}
resolve(){
  [[ $1 =~ ^[0-9]{1,9}$ ]] && ((10#$1 > 0)) || return 1
  printf -v selected 'line%02d' "$((10#$1))"
  installed "$selected"
}
unit(){ printf '%s@%s.service' "$APP_NAME" "$1"; }
active(){ systemctl is-active --quiet "$(unit "$1")"; }
protocol(){
  case "$(feature_of "$INSTANCES_DIR/$1")" in
    1) echo 'VLESS + XHTTP';; 2) echo 'VLESS + XHTTP + TLS';; *) echo '类型未知';;
  esac
}
warp_label(){
  local d="$INSTANCES_DIR/$1" id color=$YELLOW label="${2:-无 WARP}"
  if [[ -s "$d/warp_id" ]]; then
    id=$(cat "$d/warp_id")
    if [[ $id =~ ^[0-9]+$ ]]; then
      label="WARP $id"
      local st="$BASE_DIR/warp/warp$id/state.json"
      if [[ -f $st ]] && grep -Eq '"on"[[:space:]]*:[[:space:]]*false' "$st"; then
        color=$RED; label+="（暂停）"
      elif systemctl is-active --quiet "vless-warp@warp$id.service"; then color=$GREEN
      else color=$RED; label+="（异常）"; fi
    else label="WARP 配置异常"; color=$RED; fi
  elif grep -Eiq '"(protocol|outboundTag)"[[:space:]]*:[[:space:]]*"(wireguard|warp-out)"' "$d/config.json"; then
    label="WARP 待核实"
  fi
  printf '%b%s%b' "$color" "$label" "$NC"
}
summary(){
  local n=0 up=0 l ver state warp running=0 unbound=0 paused=0 bad=0 core_up=0
  while read -r l; do
    ((++n))
    if active "$l"; then ((++up)); fi
  done < <(lines)
  core_up=$up
  if [[ -d "$BASE_DIR/warp" ]]; then
    if warp=$(warp_menu --summary); then
      read -r running unbound paused bad <<< "$warp"
    else bad=-1; fi
    if systemctl is-active --quiet 'vless-warp@warp*.service'; then core_up=1; fi
  fi
  if [[ -x "$INSTALL_DIR/xray" ]]; then
    ver=$("$INSTALL_DIR/xray" version 2>/dev/null | awk 'NR==1{print $2}') || ver=''
    state="${RED}停止"
    if ((core_up)); then state="${GREEN}运行中"; fi
    printf '【核心】Xray：%b%s%b（%b%b）\n' "$BLUE" "${ver:-版本未知}" "$NC" "$state" "$NC"
  else printf '【核心】Xray：%b未安装%b\n' "$YELLOW" "$NC"; fi
  if ((n)); then
    printf '【线路】%b%d%b条运行中' "$GREEN" "$up" "$NC"
    if ((up<n)); then printf '，%b%d%b条停止' "$RED" "$((n-up))" "$NC"; fi
    echo
  else echo "【线路】当前服务器未安装线路"; fi
  printf '【出口】'
  if ((bad<0)); then err "WARP 状态读取失败"; return; fi
  if ((running)); then printf '%b%d%b个正常' "$GREEN" "$running" "$NC"
  else printf '%b未启用WARP%b' "$YELLOW" "$NC"; fi
  if ((paused)); then printf '，%b%d%b个暂停' "$RED" "$paused" "$NC"; fi
  if ((unbound)); then printf '，%b%d%b个未绑定' "$YELLOW" "$unbound" "$NC"; fi
  if ((bad)); then printf '，%b%d%b个异常' "$RED" "$bad" "$NC"; fi
  echo
}
read_settings(){
  python3 - "$1" <<'PY'
import json,pathlib,sys,urllib.parse as u
d=pathlib.Path(sys.argv[1])
i=json.loads((d/'config.json').read_text())['inbounds'][0]
link=u.urlsplit((d/'client.txt').read_text().strip())
q=u.parse_qs(link.query)
fields=[str(i['port']),q['sni'][0],link.hostname,i['streamSettings']['xhttpSettings']['path'],
        i['settings']['clients'][0]['id'],str(['auto','stream-up','packet-up','stream-one'].index(q['mode'][0])),
        i['streamSettings']['xhttpSettings'].get('mode','auto')]
if not all(v and v.isprintable() for v in fields): sys.exit('参数不完整')
print(*fields,sep='\n')
PY
}

run_feature()(
  local feature="$1" title="$2"
  check_root
  command -v flock >/dev/null && command -v runuser >/dev/null || die "需要 util-linux"
  exec 9>/run/vless-xhttp.lock
  flock -n 9 || die "已有线路正在配置"
  install_dependencies
  if [[ ! -d "$INSTANCES_DIR" ]]; then mkdir -p -m 0755 "$INSTANCES_DIR"; fi
  menu_top
  echo "========== ${title} =========="
  if [[ -n "${3:-}" ]]; then TARGET_LINE=$3; TARGET_MODE=overwrite
  elif ! select_target_line "$feature"; then info "已取消。"; pause; return; fi
  local line="$TARGET_LINE" target_mode="$TARGET_MODE" dir="${INSTANCES_DIR}/${TARGET_LINE}"
  local port domain connect_host path mode_choice mode uuid link service
  local ssl_number="${TARGET_LINE#line}" ssl_dir="/root/SSL${TARGET_LINE#line}"
  local ssl_cert_file="" ssl_key_file=""
  if [[ "$feature" == "2" ]]; then
    ssl_cert_file="${ssl_dir}/${ssl_number}.pem"
    ssl_key_file="${ssl_dir}/${ssl_number}.key"

  fi
  local old=() settings default_mode=1 reuse=0
  if [[ "$target_mode" == overwrite ]]; then
    installed "$line" || die "线路已不存在"
    confirm "确认重置线路${line#line}？将备份当前配置。" || return 0
    settings="$(read_settings "$dir")" || die "无法读取原参数，已取消重置"
    mapfile -t old <<< "$settings"
    default_mode=${old[5]}
    uuid=${old[4]}
    info "回车保留原值"
    read -r -p "请设置线路端口【${old[0]}】 " port
    port=${port:-${old[0]}}
  else
    read -r -p "请设置线路端口【默认随机10000–20000】 " port
  fi
  if [[ -n "$port" ]] && ! valid_port "$port"; then err "端口必须为 1–65535"; pause; return; fi
  port="$(choose_port "$line" "$port")" || { pause; return; }
  info "线路 $line 将监听 TCP $port，请核对该域名的回源端口。"
  read -r -p "请输入托管到Cloudflare的域名${old[1]:+【${old[1]}】} " domain
  domain=${domain:-${old[1]:-}}; domain=${domain,,}
  valid_domain "$domain" || { err "域名格式不正确。"; pause; return; }
  if [[ "$target_mode" == overwrite ]]; then
    read -r -p "请设置Cloudflare优选域名【${old[2]}】 " connect_host
    connect_host=${connect_host:-${old[2]}}
    read -r -p "请设置路径【${old[3]}】 " path
    path=${path:-${old[3]}}
    if confirm "是否重新生成 UUID？"; then uuid=''; elif [[ $? == 2 ]]; then return 0; fi
  else
    read -r -p "请设置Cloudflare优选域名（默认复用托管域名） " connect_host
    read -r -p "请设置路径（默认UID） " path
    uuid=''
  fi
  connect_host=${connect_host:-$domain}; connect_host=${connect_host,,}
  valid_domain "$connect_host" || { err "优选域名格式不正确。"; pause; return; }
  menu_top
  echo "客户端输出模式："
  echo "  0. 自动（auto）"
  echo "  1. 流式上传（stream-up）"
  echo "  2. 分包上传（packet-up）"
  echo "  3. 合并（stream-one）"
  read -r -p "请选择 [$default_mode]: " mode_choice; mode_choice="${mode_choice:-$default_mode}"
  case "$mode_choice" in
    0) mode="auto" ;; 1) mode="stream-up" ;; 2) mode="packet-up" ;; 3) mode="stream-one" ;;
    *) err "无效的模式选项。"; pause; return ;;
  esac
  local cert="" key="" cert_file="" key_file=""
  if [[ "$feature" == "2" ]]; then
    if [[ $target_mode == overwrite ]]; then
      if confirm "是否重新配置证书和私钥？"; then reuse=0
      elif [[ $? == 2 ]]; then return 0
      else reuse=1; fi
    fi
    if ((reuse)); then
      reuse=1; cert=$(cat "$dir/cert.pem"); key=$(cat "$dir/key.pem")
      validate_certificate_pair "$cert" "$key" >/dev/null || die "旧证书不可用，请重新配置"
    else
    prepare_certificate_files "$ssl_number" "$ssl_dir"
    collect_confirmed_certificate "$ssl_number" "$ssl_cert_file" "$ssl_key_file"
    if ! openssl x509 -in "$ssl_cert_file" -noout -checkhost "$domain" 2>/dev/null | grep -q 'does match'; then
      warn "未确认源站证书覆盖 $domain。Full 非严格模式下仅提示。"
    fi
    cert="$CERT_CONTENT"; key="$KEY_CONTENT"
    fi
  fi
  [[ -n "$uuid" ]] || uuid="$(python3 -c 'import uuid; print(uuid.uuid4())')"
  path="${path:-$uuid}"; [[ "$path" == /* ]] || path="/$path"
  install_xray
  ensure_service_user
  install_service_template
  service="${APP_NAME}@${line}.service"
  local stage backup="" was_active=0 was_enabled=0
  stage="$(mktemp -d "$INSTANCES_DIR/.stage-$line.XXXXXX")"
  if [[ "$feature" == 2 ]]; then
    cert_file="$dir/cert.pem"; key_file="$dir/key.pem"
    if ((reuse)); then
      cp "$dir/cert.pem" "$dir/key.pem" "$stage/"
    else
      printf '%s\n' "$cert" > "$stage/cert.pem"
      printf '%s\n' "$key" > "$stage/key.pem"
    fi
  fi
  write_config "$stage" "$feature" "$port" "$uuid" "$path" "$cert_file" "$key_file"
  if [[ $target_mode == overwrite ]]; then
    python3 - "$dir/config.json" "$stage/config.json" <<'PY'
import json,sys
old,new=[json.load(open(f)) for f in sys.argv[1:]]
a,b=old['inbounds'][0],new['inbounds'][0]
a['port']=b['port']
a['settings']['clients'][0]['id']=b['settings']['clients'][0]['id']
a['streamSettings']['xhttpSettings']['path']=b['streamSettings']['xhttpSettings']['path']
with open(sys.argv[2],'w') as f: json.dump(old,f,indent=2)
PY
    if [[ -f "$dir/warp_id" ]]; then cp "$dir/warp_id" "$stage/"; fi
  fi
  load_geo
  local name
  name=$(node_name "$line" "$feature")
  link="$(make_client_link "$uuid" "$connect_host" "$domain" "$path" "$mode" "$name")"
  printf '%s\n' "$feature" > "$stage/feature"
  printf '%s\n' "$line" > "$stage/name"
  printf '%s\n' "$link" > "$stage/client.txt"
  chown root:"$SERVICE_USER" "$stage" "$stage"/*
  chmod 0640 "$stage"/*
  chmod 0750 "$stage"
  if [[ "$target_mode" == overwrite ]]; then
    systemctl is-active --quiet "$service" && was_active=1
    systemctl is-enabled --quiet "$service" && was_enabled=1
    backup="$(mktemp -d "$INSTANCES_DIR/.backup-$line.XXXXXX")"
    systemctl stop "$service"
    if ! mv -T "$dir" "$backup/$line"; then
      if ((was_active)); then systemctl start "$service"; fi
      die "无法备份 $line，已中止"
    fi
  fi
  if mv -T "$stage" "$dir" &&
     runuser -u "$SERVICE_USER" -- "$INSTALL_DIR/xray" run -test -config "$dir/config.json" &&
     { [[ $target_mode == overwrite && $was_active == 0 ]] || { systemctl start "$service" &&
     check_listener "$port" "$domain" "$cert_file" &&
     systemctl is-active --quiet "$service"; }; } &&
     { [[ $target_mode == overwrite || -f "$BASE_DIR/autostart.off" ]] || systemctl enable "$service" >/dev/null; }; then
    audit "$line $target_mode 成功"
    [[ -z "$backup" ]] || info "旧线路备份：$backup/$line"
  else
    audit "$line $target_mode 失败"
    err "线路启动或本机检查失败，请在 9 → 1 查看运行日志"
    systemctl stop "$service" || true
    if ((!was_enabled)); then systemctl disable "$service" >/dev/null || true; fi
    if [[ -d "$dir" && ! -d "$stage" ]]; then mv -T "$dir" "$stage"; fi
    if [[ -n "$backup" ]]; then
      mv -T "$backup/$line" "$dir"
      if ((was_active)); then systemctl start "$service"; fi
      warn "已还原 $line 原配置。"
    fi
    rm -rf -- "$stage"
    pause; return
  fi
  if [[ $target_mode == overwrite && $was_active == 0 ]]; then
    ok "已重置，保留停止状态，未执行监听检查。"
  else
  ok "本机监听检查通过。仅验证本机，未验证 CDN 回源。"
  if [[ "$feature" == 2 ]]; then ok "TLS 握手通过，实际证书与本线路一致。"; fi
  echo
  ok "线路 ${line} 已启动。"
  fi
  echo "---------------- 服务端 ----------------"
  echo "线路：${line}"
  echo "监听：0.0.0.0:${port}"
  echo "TLS：$([[ "$feature" == "2" ]] && echo "开启（CF Origin Certificate）" || echo "关闭")"
  echo "XHTTP Path：${path}"
  echo "服务端 mode：auto（固定）"
  echo "UUID：${uuid}"
  echo "---------------- 客户端 ----------------"
  echo "连接地址：${connect_host}:443"
  echo "SNI/Host：${domain}"
  echo "TLS：开启"
  echo "ALPN：h2"
  echo "指纹：chrome"
  echo "客户端 mode：${mode}"
  echo
  echo "节点名称：$name"
  echo "客户端 VLESS 链接："
  echo "$link"
  echo
  ok "线路配置目录：${dir}"
  ok "客户端链接：${dir}/client.txt"
  warn "脚本只配置 VPS，不会自动配置 Cloudflare。请确保 CF 回源到本机 TCP ${port}。"
  warn "若客户端走 Cloudflare 443、源站使用 ${port}，需要配置 Origin Rule 或等效回源端口方案。"
  warn "请在 VPS 防火墙和云厂商安全组放行 TCP ${port}。"
  if [[ "$feature" == "2" ]]; then
    warn "本线路需要 HTTPS 回源。证书到期后需手动替换证书/私钥并重启该线路。"
  fi
  pause
)

export_line(){
  local file="$INSTANCES_DIR/$1/client.txt"
  if [[ ! -s $file ]]; then warn "线路${1#line} 缺少客户端链接"; return; fi
  local url name
  url=$(cat "$file")
  load_geo
  name=$(node_name "$1" "$(feature_of "$INSTANCES_DIR/$1")")
  printf '%s#%s\n' "${url%%#*}" "$(urlencode "$name")"
}
show_line(){
  local state="${RED}停止${NC}"
  if active "$1"; then state="${GREEN}正常${NC}"; fi
  printf '线路%s（%b）' "${1#line}" "$state"
}
operate()(
  local op=$1 l svc result=0
  shift
  exec 9>/run/vless-xhttp.lock
  flock -n 9 || die "已有线路正在操作"
  for l in "$@"; do
    installed "$l" || { warn "$l 已不存在"; continue; }
    svc=$(unit "$l")
    if [[ $op == delete ]]; then
      confirm "确认删除线路${l#line} 的服务、运行配置、密钥及链接？保留 /root/SSL${l#line}/ 和历史备份。" || return 0
      if [[ -s "$INSTANCES_DIR/$l/warp_id" ]]; then warp_menu "$l" || return 1; fi
      if systemctl disable --now "$svc" && ! active "$l" && rm -r -- "$INSTANCES_DIR/$l"; then
        audit "$l 删除成功"; ok "$l 已删除"
      else audit "$l 删除失败"; err "$l 删除未完成"; fi
    elif systemctl "$op" "$svc" && { if [[ $op == stop ]]; then ! active "$l"; else active "$l"; fi; }; then
      audit "$l $op 成功"; ok "$l $op 成功"
    else audit "$l $op 失败"; err "$l $op 失败，请查看日志"; result=1; fi
  done
  return "$result"
)
dispatch(){
  local status
  set +e
  (set -e; "$@")
  status=$?
  set -e
  if ((status)); then err "操作未完成（退出码 $status）"; pause
  elif [[ $1 == operate && -t 1 ]]; then pause; fi
}
detail(){
  local l=$1 d="$INSTANCES_DIR/$1" answer fields data f warp
  while installed "$l"; do
    menu_top
    printf '========== %s ==========\n' "$(show_line "$l")"
    protocol "$l"
    f=$(feature_of "$d")
    if data=$(read_settings "$d" 2>/dev/null); then
      mapfile -t fields <<< "$data"
      printf '线路端口：%s\n托管域名：%s\n传输模式：%s\n' "${fields[0]}" "${fields[1]}" "${fields[6]}"
    else warn "线路参数读取失败"; fi
    printf 'WARP：%s\n' "$(warp_label "$l" 未对接)"
    if [[ $f == 2 ]]; then
      if openssl x509 -in "$d/cert.pem" -noout -checkend 0 >/dev/null 2>&1; then
        printf '证书到期时间：'; openssl x509 -in "$d/cert.pem" -noout -enddate | cut -d= -f2-
      else warn "证书过期或无法读取"; fi
    fi
    printf '线路链接：\n\n'
    export_line "$l"
    cat <<'MENU'

========== 线路管理 ==========

1. 停止当前线路
2. 启动当前线路
3. 重启当前线路
4. 重置当前线路
5. 删除当前线路

0. 返回上一层
MENU
    read -r -p "请输入选项：" answer
    case $answer in
      0) return 0;;
      1) dispatch operate stop "$l";;
      2) dispatch operate start "$l";;
      3) dispatch operate restart "$l";;
      4) if [[ $f == [12] ]]; then dispatch run_feature "$f" "重置 $l" "$l"; else warn "未知类型，不能重置"; fi;;
      5) dispatch operate delete "$l";;
      *) warn "无效操作"; pause;;
    esac
  done
}
manage(){
  local all l choice selected op label
  while true; do
    menu_top
    echo "========== 线路列表 =========="
    echo
    mapfile -t all < <(lines)
    if ((!${#all[@]})); then info "尚未安装线路"; pause; return 0; fi
    for l in "${all[@]}"; do
      local state="${RED}停止${NC}" typ
      if active "$l"; then state="${GREEN}正常${NC}"; fi
      typ=$(protocol "$l")
      printf '%s. 【%b】【%s】线路%s：%s\n' "${l#line}" "$state" "$(warp_label "$l")" "${l#line}" "${typ/XHTTP + TLS/XHTTP+ TLS}"
    done
    cat <<'MENU'

00：导出所有线路
000：重启所有线路
0000：停止所有线路

0：返回上一层
请输入选项：
MENU
    read -r choice
    case "$choice" in
      0) return 0;;
      00) menu_top; for l in "${all[@]}"; do export_line "$l"; done; pause;;
      000|0000)
        op=restart; label=重启
        if [[ $choice == 0000 ]]; then op=stop; label=停止; fi
        if confirm "确认${label}全部 ${#all[@]} 条线路？"; then dispatch operate "$op" "${all[@]}"; fi;;
      *) if resolve "$choice"; then detail "$selected"; else warn "线路编号无效"; pause; fi;;
    esac
  done
}
logs(){
  local choice n selected args scope=()
  if [[ -f /etc/systemd/journald@leocf.conf ]]; then scope=(--namespace=+leocf); fi
  while true; do
    menu_top
    cat <<'MENU'
========== 运行日志 ==========
1. 所有线路最近日志
2. 指定线路最近日志
3. 指定线路实时日志（Ctrl+C 返回）
4. 所有线路错误及警告
5. 脚本操作记录

0. 返回上一层
MENU
    read -r -p "请选择 [0-5] " choice
    if [[ $choice == [1-5] ]]; then menu_top; fi
    args=(-u "$APP_NAME@line*.service" -u "vless-warp@warp*.service" -n 100)
    case $choice in
      0) return 0;;
      1) ;;
      2|3)
        read -r -p "请输入线路编号 " n
        if ! resolve "$n"; then warn "线路编号无效"; pause; continue; fi
        args=(-u "$(unit "$selected")" -n 100)
        if [[ -s "$INSTANCES_DIR/$selected/warp_id" ]]; then
          args+=(-u "vless-warp@warp$(cat "$INSTANCES_DIR/$selected/warp_id").service")
        fi
        if [[ $choice == 3 ]]; then args+=(-f); fi;;
      4) args=(-u "$APP_NAME@line*.service" -u "vless-warp@warp*.service" -n 500);;
      5) if [[ -f "$BASE_DIR/actions.log" ]]; then tail -100 "$BASE_DIR/actions.log"; else info "暂无记录"; fi; pause; continue;;
      *) warn "无效选项"; pause; continue;;
    esac
    trap ':' INT
    if [[ $choice == 4 ]]; then
      { journalctl "${scope[@]}" --no-pager -o short-iso -p warning "${args[@]}" 2>&1
        journalctl "${scope[@]}" --no-pager -o short-iso "${args[@]}" 2>&1 | grep -Ei 'warning|error|failed|fatal|panic' || :
      } | sort -u | tail -100
    else
      journalctl "${scope[@]}" --no-pager -o short-iso "${args[@]}" 2>&1
    fi |
      sed -u -E 's@vless://[^[:space:]]+@[链接已隐藏]@Ig;s/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/[UUID]/Ig' || :
    trap - INT
    if [[ $choice != 3 ]]; then pause; fi
  done
}

warp_menu(){
  python3 -c "$(cat <<'WARP_PY'
import base64, configparser, fcntl, ipaddress, json, os, re, secrets, shutil, socket
import subprocess as sp, sys, tempfile, time
from pathlib import Path
os.umask(0o077)
base, core = map(Path, sys.argv[1:3])
lines, root = base/'instances', base/'warp'
template = Path('/etc/systemd/system/vless-warp@.service')
user = 'vless-xhttp'
modes = {'1':'IPv4','2':'IPv6','3':'IPv4 + IPv6'}
def interactive():
    return sys.stdout.isatty() and os.environ.get('TERM')!='dumb'
def menu_top():
    if interactive(): print('\033[2J\033[H',end='',flush=True)
def wait_result():
    if interactive() and sys.stdin.isatty(): input('按回车键继续...')
def run(*args, **kw):
    return sp.run(args, check=True, **kw)
def ctl(*args):
    run('systemctl', *args)
def unit(p):
    return ('vless-warp' if p.parent == root else user)+'@'+p.name+'.service'
def active(p):
    return sp.call(['systemctl','is-active','--quiet',unit(p)]) == 0
def enabled(p):
    return sp.call(['systemctl','is-enabled','--quiet',unit(p)],stdout=sp.DEVNULL,stderr=sp.DEVNULL)==0
def number(p):
    return p.name[4:]
def items(folder):
    prefix='warp' if folder==root else 'line'
    return sorted((p for p in folder.glob(prefix+'*') if re.fullmatch(prefix+r'[0-9]{2,}',p.name)
                   and not p.is_symlink() and (p/'config.json').is_file()),key=lambda p:int(number(p)))
def read(p):
    return json.loads((p/'config.json').read_text())
def binding(p):
    f=p/'warp_id'
    return f.read_text().strip() if f.is_file() else ''
def owner(w):
    found=[p for p in items(lines) if binding(p)==number(w)]
    if len(found)>1: raise ValueError('绑定冲突，请检查线路')
    return next(iter(found),None)
def state(w):
    return json.loads((w/'state.json').read_text())
def put(path,data,shared=False):
    fd,tmp=tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd,'wb') as f:
            f.write(data)
        if shared:
            shutil.chown(tmp,'root',user)
            os.chmod(tmp,0o640)
        os.replace(tmp,path)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
def save(path,obj):
    put(path,json.dumps(obj,indent=2).encode(),path.name=='config.json')
def audit(msg):
    log=base/'actions.log'
    with log.open('a') as f:
        print(time.strftime('%F %T'),msg,file=f)
    if log.stat().st_size>1048576:
        with log.open('rb') as f:
            f.seek(-1000000,2)
            f.readline()
            put(log,f.read())
def check(p):
    r=sp.run(['runuser','-u',user,'--',str(core),'run','-test','-config',str(p/'config.json')],
             cwd='/',stdout=sp.DEVNULL,stderr=sp.DEVNULL)
    if r.returncode: raise ValueError(p.name+' 配置未通过 Xray 检查')
def install():
    root.mkdir(exist_ok=True,mode=0o750)
    shutil.chown(root,'root',user)
    root.chmod(0o750)
    text=f"""[Unit]
Description=Independent WARP %i
After=network-online.target
Wants=network-online.target
[Service]
User={user}
Group={user}
ExecStart={core} run -config {root}/%i/config.json
Restart=on-failure
RestartSec=3
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
NoNewPrivileges=true
[Install]
WantedBy=multi-user.target
"""
    if template.exists() and template.read_text()!=text:
        raise ValueError('已有不同的 WARP 服务模板，未覆盖')
    if not template.exists():
        put(template,text.encode())
        template.chmod(0o644)
    ctl('daemon-reload')
def freeport():
    used={int(i['port']) for p in items(lines)+items(root) for i in read(p)['inbounds']}
    for port in range(30000,40001):
        if port in used: continue
        with socket.socket() as s:
            try: s.bind(('127.0.0.1',port))
            except OSError: continue
        return port
    raise ValueError('30000–40000 端口已用完')
def ensure_wgcf():
    import hashlib, platform, urllib.request, urllib.error
    dest=core.parent/'wgcf'
    tool=shutil.which('wgcf') or (str(dest) if dest.is_file() else None)
    def check_tool(exe):
        r=sp.run([str(exe),'--help'],capture_output=True,text=True,timeout=12)
        if r.returncode or not all(x in r.stdout+r.stderr for x in ('register','generate')):
            raise ValueError('wgcf 不可用，请检查版本或导入配置')
    if tool:
        check_tool(tool)
        return str(Path(tool).resolve())
    arch={'x86_64':'amd64','amd64':'amd64','aarch64':'arm64','arm64':'arm64','armv7l':'armv7'}.get(platform.machine().lower())
    if not arch: raise ValueError('当前架构没有适配的 wgcf，请选择 2 导入配置')
    print('未检测到 wgcf，正在从 ViRb3/wgcf 的 GitHub Releases 安装 Linux '+arch+' 版本…',flush=True)
    def fetch(url):
        try:
            req=urllib.request.Request(url,headers={'User-Agent':'vless-xhttp-installer'})
            with urllib.request.urlopen(req,timeout=45) as response:
                return response.read()
        except urllib.error.HTTPError as e:
            raise ValueError('wgcf 下载失败，GitHub HTTP %s，已停止。可选择 2 导入配置'%e.code) from None
        except OSError:
            raise ValueError('无法下载 wgcf，请检查 VPS 的 GitHub 连接或选择 2 导入配置') from None
    release=json.loads(fetch('https://api.github.com/repos/ViRb3/wgcf/releases/latest'))
    assets=release['assets']
    asset=next((a for a in assets if a['name'].endswith('_linux_'+arch)),None)
    if not asset: raise ValueError('发行版不含 Linux '+arch+' 安装包')
    digest=asset.get('digest') or ''
    if not re.fullmatch(r'sha256:[a-fA-F0-9]{64}',digest):
        sums=next((a for a in assets if a['name'].lower().endswith('checksums.txt')),None)
        if not sums: raise ValueError('缺少 SHA256 校验信息，已停止安装')
        rows=fetch(sums['browser_download_url']).decode().splitlines()
        digest=next(('sha256:'+r.split()[0] for r in rows if len(r.split())==2 and r.split()[1].lstrip('*')==asset['name']),'')
    binary=fetch(asset['browser_download_url'])
    if 'sha256:'+hashlib.sha256(binary).hexdigest()!=digest.lower():
        raise ValueError('wgcf SHA256 校验失败，未安装')
    with tempfile.TemporaryDirectory(dir=core.parent) as tmp:
        exe=Path(tmp)/'wgcf'
        exe.write_bytes(binary)
        exe.chmod(0o755)
        check_tool(exe)
        os.replace(exe,dest)
    print('wgcf '+release['tag_name']+' 已安装到 '+str(dest))
    return str(dest)
pending=base/'pending-wgcf'
def identity():
    menu_top()
    global pending_used
    pending_used=False
    cached=pending/'wgcf-profile.conf'
    exists=cached.is_file() or (pending/'wgcf-account.toml').is_file()
    print('1. '+('复用上次未完成的 wgcf 身份（默认）' if exists else '使用 wgcf 注册独立身份（默认，缺失时自动安装）')+'\n2. 导入自己的 WARP WireGuard 配置\n\n0. 返回')
    choice=input('请选择：').strip() or '1'
    if choice=='0': return
    if choice=='1':
        if pending.is_symlink(): raise ValueError('待用身份目录不可为链接')
        pending.mkdir(mode=0o700,exist_ok=True)
        pending.chmod(0o700)
        if not cached.is_file():
            tool=ensure_wgcf()
            if not (pending/'wgcf-account.toml').is_file():
                run(tool,'register',cwd=pending)
            run(tool,'generate',cwd=pending)
        raw=cached.read_text()
        pending_used=True
        print('验证失败时将保留待用身份，再选 1 即可复用。')
    elif choice=='2':
        path=Path(input('配置文件的绝对路径：').strip())
        if not path.is_absolute() or not path.is_file(): raise ValueError('文件无效')
        raw=path.read_text()
    else: raise ValueError('选项无效')
    cfg=configparser.ConfigParser(strict=False,interpolation=None)
    cfg.read_string(raw)
    i,peer=cfg['Interface'],cfg['Peer']
    key=i['PrivateKey']
    for k in (key,peer['PublicKey']):
        if len(base64.b64decode(k,validate=True))!=32: raise ValueError('密钥长度不正确')
    for p in items(root):
        if read(p)['outbounds'][0]['settings']['secretKey']==key:
            raise ValueError('此身份已使用')
    addresses=[str(ipaddress.ip_interface(x.strip())) for v in re.findall(r'(?im)^\s*Address\s*=\s*([^#;\n]+)',raw) for x in v.split(',')]
    wg={'secretKey':key,'address':addresses,'noKernelTun':True,'mtu':1280,
        'peers':[{'publicKey':peer['PublicKey'],'endpoint':peer['Endpoint'],'allowedIPs':['0.0.0.0/0','::/0']}]}
    res=i.get('Reserved') or peer.get('Reserved')
    if res:
        arr=[int(x) for x in res.strip('[]').split(',')]
        if len(arr)!=3 or not all(0<=n<=255 for n in arr): raise ValueError('Reserved 无效')
        wg['reserved']=arr
    return wg
def peer_address(peer):
    # Transport family depends on the VPS route, independently of tunnel egress.
    endpoint=peer.get('endpoint')
    if not endpoint: return
    host,port=endpoint.rsplit(':',1)
    host=host.strip('[]')
    routes=socket.getaddrinfo(host,int(port),type=socket.SOCK_DGRAM)
    for family,kind,proto,_,addr in sorted(routes,key=lambda r:r[0]!=socket.AF_INET):
        try:
            with socket.socket(family,kind,proto) as sock:
                sock.connect(addr)  # UDP route lookup only
        except OSError: continue
        ip=addr[0]
        peer['endpoint']=(ip if family==socket.AF_INET else '['+ip+']')+':'+port
        return
    raise ValueError('VPS 没有到 WireGuard 对端的可用路由')
def apply_mode(c,m):
    wg=c['outbounds'][0]['settings']
    versions={ipaddress.ip_interface(a).version for a in wg['address']}
    if not {'1':{4},'2':{6},'3':{4,6}}[m]<=versions: raise ValueError('身份缺少指定地址族')
    peer_address(wg['peers'][0])
    wg['domainStrategy']={'1':'ForceIPv4','2':'ForceIPv6','3':'ForceIP'}[m]
    wg['peers'][0]['allowedIPs']={'1':['0.0.0.0/0'],'2':['::/0'],'3':['0.0.0.0/0','::/0']}[m]
    c['routing']={'domainStrategy':'AsIs','rules':[]}
    if m!='3':
        c['routing']['rules'].append({'type':'field','ip':['::/0' if m=='1' else '0.0.0.0/0'],'outboundTag':'block'})
    # Keep IP literals on WireGuard. Resolve domains before passing to the same tunnel.
    if any(o.get('tag') not in ('warp','block','warp-domain') for o in c['outbounds']):
        raise ValueError('发现自定义出站，未改动')
    c['outbounds']=[o for o in c['outbounds'] if o.get('tag')!='warp-domain']
    c['outbounds'].append({'tag':'warp-domain','protocol':'freedom',
        'settings':{'domainStrategy':wg['domainStrategy']},
        'streamSettings':{'sockopt':{'dialerProxy':'warp'}}})
    c['routing']['rules'].append({'type':'field','domain':['regexp:.+'],'outboundTag':'warp-domain'})
    return c
def new_config(wg,m,port):
    account={'user':'local','pass':secrets.token_hex(24)}
    return apply_mode({'log':{'loglevel':'warning'},
        'inbounds':[{'listen':'127.0.0.1','port':port,'protocol':'socks',
            'settings':{'auth':'password','accounts':[account],'udp':True,'ip':'127.0.0.1'}}],
        'outbounds':[{'protocol':'wireguard','tag':'warp','settings':wg},{'protocol':'blackhole','tag':'block'}]},m)
def proxy(w):
    i=read(w)['inbounds'][0]
    return dict(address='127.0.0.1',port=i['port'],users=i['settings']['accounts'])
problems={}
def probe(w,m):
    server=proxy(w)
    login=server['users'][0]
    result={}
    problems.clear()
    families={'1':[4],'2':[6],'3':[4,6]}[m]
    for v in families+[0]:
        if v==0 and not result: break
        addr='1.1.1.1' if v==4 else '[2606:4700:4700::1111]'
        if v==0: addr='www.cloudflare.com'
        r=sp.run(['curl','-q','-sS','--connect-timeout','6','--max-time','12','--noproxy','','--socks5' if v else '--socks5-hostname','127.0.0.1:'+str(server['port']),
            '-K','-','-w',r'\nhttp_status=%{http_code}\n','https://'+addr+'/cdn-cgi/trace'],
            input='proxy-user = "'+login['user']+':'+login['pass']+'"\n',text=True,capture_output=True)
        fields=dict(x.split('=',1) for x in r.stdout.splitlines() if '=' in x)
        code=fields.get('http_status','')
        if r.returncode:
            reason={7:'本地 SOCKS 连接失败',28:'连接或响应超时',35:'TLS 握手失败',60:'TLS 证书验证失败',97:'SOCKS 协商失败'}.get(r.returncode,'请求失败')
            msg=r.stderr.strip().replace(login['pass'],'[隐藏]')[:180]
            problems[v]=f'curl {r.returncode} {reason} {msg}'
        elif code and code!='200': problems[v]='检测站 HTTP '+code
        elif fields.get('warp') not in ('on','plus'):
            problems[v]='检测站未确认 WARP，warp='+('off' if fields.get('warp')=='off' else '缺失或未知')
        else:
            try: ip=ipaddress.ip_address(fields['ip'])
            except (KeyError,ValueError):
                problems[v]='检测站没有返回有效 IP'
                continue
            if not v and ip.version in families: continue
            if ip.version==v: result[v]=str(ip)
            else: problems[v]=f'实际返回 IPv{ip.version}'
    return result
def verify(w,m):
    port=proxy(w)['port']
    for _ in range(24):
        if active(w):
            try:
                with socket.create_connection(('127.0.0.1',port),timeout=.25): break
            except OSError: pass
        time.sleep(.25)
    else: raise ValueError(f'{w.name} 服务未就绪或本机端口 {port} 未监听')
    print(f'{w.name} 服务已启动，本机端口 {port} 已监听，正在验证出口…',flush=True)
    ips=probe(w,m)
    if active(w) and not problems and len(ips)==(2 if m=='3' else 1): return ips
    for v,msg in problems.items():
        label=f'IPv{v}' if v else '域名 HTTPS'
        print(f'{label}：{msg}')
        audit(f'{w.name} {label} '+msg.split('curl:')[0][:75])
    raise ValueError('WARP 出口验证未通过，未启用新配置')
def color(text,code):
    return f'\033[{code}m{text}\033[0m'
def display(ips,code=32):
    return '，'.join(f'IPv{k}：{color(v,code)}' for k,v in ips.items()) or '未测得'
def native_ips():
    ips={}
    for v,addr in [(4,'1.1.1.1'),(6,'[2606:4700:4700::1111]')]:
        r=sp.run(['curl','-q','-fsS','--max-time','3','--noproxy','*','https://'+addr+'/cdn-cgi/trace'],
                 text=True,capture_output=True)
        fields=dict(x.split('=',1) for x in r.stdout.splitlines() if '=' in x)
        if r.returncode or fields.get('warp')!='off': continue
        try: ip=ipaddress.ip_address(fields.get('ip',''))
        except ValueError: continue
        if ip.version==v: ips[v]=str(ip)
    return ips

def route(p,w,on,detach=False):
    c=read(p)
    if len(c['outbounds'])!=1 or c.get('routing',{}).get('rules'):
        raise ValueError('检测到自定义路由，未覆盖')
    old=c['outbounds'][0]
    if old.get('tag') not in ('direct','warp-'+number(w)): raise ValueError('未知出站，未覆盖')
    if old.get('tag')=='direct' and old!={'protocol':'freedom','tag':'direct'}:
        raise ValueError('检测到自定义直连，未覆盖')
    c['outbounds']=[{'tag':'warp-'+number(w),'protocol':'socks','settings':{'servers':[proxy(w)]}}
                    if on else {'protocol':'freedom','tag':'direct'}]
    save(p/'config.json',c)
    check(p)
    if detach: (p/'warp_id').unlink(missing_ok=True)
    else: put(p/'warp_id',(number(w)+'\n').encode())
    if active(p):
        ctl('restart',unit(p))
        time.sleep(.5)
        if not active(p): raise ValueError(p.name+' 重载失败')
def change(w,op,target=None,mode=None,cfg=None):
    create=op=='新增'
    old=None if create else owner(w)
    st={'mode':mode,'on':True} if create else state(w)
    mode=mode or st['mode']
    on=op in ('新增','启动') or (op in ('修改模式','修改对接') and st['on'] and old is not None)
    if target and binding(target): raise ValueError('目标已绑定，请先解除对接')
    if op in ('启动','停止') and not old: raise ValueError('请先对接线路')
    if op=='启动' and st['on'] and active(w): raise ValueError('已启用，请使用 3. 重启')
    if op=='停止' and not st['on']: raise ValueError('已经停止')
    if op=='修改对接' and not target: return
    if op=='解除对接' and not old: raise ValueError('尚未绑定线路')
    before={p:(active(p),enabled(p)) for p in [w,old,target] if p and p.exists()}
    saved={p/f:(p/f).read_bytes() if (p/f).exists() else None for p in before
           for f in (['state.json','config.json'] if p==w else ['warp_id','config.json'])}
    if create:
        w.mkdir(mode=0o750)
        shutil.chown(w,'root',user)
        w.chmod(0o750)
    ips={}
    touched=set()
    try:
        if create or op=='修改模式':
            save(w/'config.json',cfg if create else apply_mode(read(w),mode))
            check(w)
        if on:
            touched.add(w)
            ctl('disable' if boot_off.exists() else 'enable',unit(w))
            ctl('restart' if op=='修改模式' else 'start',unit(w))
            ips=verify(w,mode)
            print('指定地址族与域名 HTTPS 出口验证通过')
        if target:
            touched.add(target)
            route(target,w,on)
        if old and op!='修改模式':
            touched.add(old)
            route(old,w,op=='启动',op in ('修改对接','解除对接','删除'))
        if not on:
            touched.add(w)
            ctl('disable','--now',unit(w))
        if op=='删除':
            tomb=w.with_name('.deleted-'+w.name+'-'+secrets.token_hex(5))
            w.rename(tomb)
        else: save(w/'state.json',{'mode':mode,'on':on})
    except BaseException:
        if w in touched:
            print('查看服务日志：9 → 1，服务 '+unit(w))
        for f,data in saved.items():
            if f.parent!=w and f.parent not in touched: continue
            if data is None: f.unlink(missing_ok=True)
            else: put(f,data,f.name=='config.json')
        for p,(running,auto) in before.items():
            if p not in touched: continue
            if p==w: ctl('enable' if auto else 'disable',unit(p))
            ctl('restart' if running else 'stop',unit(p))
        if create:
            if active(w) or enabled(w): ctl('disable','--now',unit(w))
            shutil.rmtree(w)
        audit(w.name+' '+op+' 失败，已回滚')
        raise
    if op=='删除': shutil.rmtree(tomb)
    audit(w.name+' '+op+' 完成')
    print('WARP '+number(w),op+'完成')
    if ips: print('出站IP：'+display(ips))
def restart(w):
    st=state(w)
    if not st['on'] or not owner(w): raise ValueError('请先对接并启动 WARP')
    m=st['mode']
    before=probe(w,m) if active(w) else {}
    print('重启前：'+display(before),flush=True)
    original=(w/'config.json').read_bytes()
    config=apply_mode(read(w),m)
    updated=config!=read(w)
    attempted=False
    try:
        if updated: save(w/'config.json',config)
        check(w)
        attempted=True
        ctl('restart',unit(w))
        audit(w.name+' 重启，等待出口验证')
        after=verify(w,m)
        print('指定地址族与域名 HTTPS 出口验证通过')
    except BaseException:
        if updated:
            put(w/'config.json',original,True)
            if attempted: ctl('restart',unit(w))
            print('已还原原有 WARP 配置。')
        audit(w.name+' 重启或出口验证失败')
        print('未切换到原生直连。')
        raise
    print('重启后：'+display(after))
    for k,v in after.items():
        print('IPv%d：'%k + ('重启前未测得，无法比较' if k not in before else '已变化' if before[k]!=v else '未变化'))
    audit(w.name+' 重启验证通过')
def pickline():
    menu_top()
    ls=items(lines)
    print('当前已安装'+color(len(ls),36)+'条线路\n')
    for p in ls:
        typ='VLESS + XHTTP'+('+ TLS' if (p/'feature').read_text().strip()=='2' else '')
        label=color('正常',32) if active(p) else color('停止',31)
        wid=binding(p)
        tag=color('无 WARP',33)
        if wid:
            w=root/('warp'+wid)
            if not wid.isdigit() or not (w/'state.json').is_file(): tag=color('WARP 配置异常',31)
            elif not state(w)['on']: tag=color('WARP '+wid+'（暂停）',31)
            elif active(w): tag=color('WARP '+wid,32)
            else: tag=color('WARP '+wid+'（异常）',31)
        print(f'{number(p)}. 【{label}】【{tag}】线路{number(p)}：{typ}')
    if not ls: wait_result(); return
    n=input('\n0. 返回上一层\n请输入需要对接的线路编号：').strip()
    if n=='0': return
    for p in ls:
        if n in (number(p),str(int(number(p)))):
            if binding(p): raise ValueError('该线路已绑定 WARP，请先解除对接')
            return p
    raise ValueError('线路编号无效')
def pickmode():
    menu_top()
    m=input('1. 仅IPv4出站（默认）\n2. 仅IPv6出站\n3. IPv4 + IPv6出站\n\n0. 返回\n请输入选项：').strip() or '1'
    if m=='0': return
    if m not in modes: raise ValueError('无效模式')
    return m
def status(w,live):
    p=owner(w)
    st=state(w)
    ips={}
    if not p: label='未对接'
    elif not st['on']: label='停止'
    elif not active(w): label='异常'
    elif not active(p): label='线路停止'
    elif live:
        ips=probe(w,st['mode'])
        label='正常' if not problems and len(ips)==(2 if st['mode']=='3' else 1) else '出口异常'
    else: label='运行中，未检测'
    return p,st,label,ips
def counts():
    totals=[0,0,0,0]
    for w in items(root):
        try:
            _,_,label,_=status(w,False)
            index={'运行中，未检测':0,'未对接':1,'停止':2,'线路停止':2}.get(label,3)
        except (OSError,ValueError,KeyError): index=3
        totals[index]+=1
    print(*totals)
def details(w):
    while w.exists():
        menu_top()
        p,st,label,ips=status(w,True)
        mark=color(label,32 if label=='正常' else 33 if label=='未对接' else 31)
        print('========== WARP %s（%s）=========='%(number(w),mark))
        print('状态：'+mark+'\n模式：'+color(modes[st['mode']],36)+'\n对接线路：'+(color(number(p),32) if p else color('无',33)))
        print('本机端口：'+str(proxy(w)['port']))
        if p and not st['on']:
            print('出站IP：服务器原生直连（WARP 已停止）')
            native=native_ips()
            for v,ip in native.items(): print('出站IP：'+display({v:ip},34))
            if not native: print('原生IP：未测得')
        elif ips:
            for v,ip in ips.items(): print('出站IP：'+display({v:ip}))
        else: print('出站IP：未测得')
        if label=='出口异常':
            for v,msg in problems.items(): print((f'IPv{v}' if v else '域名 HTTPS')+'：'+msg)
        print('====================================')
        print('1. 停止\n2. 启动\n3. 重启\n4. 修改模式\n5. 修改对接线路\n6. 解除对接\n7. 删除WARP\n\n0. 返回')
        a=input('请输入选项：').strip()
        if a=='0': return
        if a=='3': restart(w)
        elif a=='4':
            m=pickmode()
            if not m: continue
            change(w,'修改模式',mode=m)
        elif a=='5':
            t=pickline()
            if not t or not confirm('确认切换对接线路？原线路恢复直连'): continue
            change(w,'修改对接',target=t)
        elif a in ('1','2','6','7'):
            op={'1':'停止','2':'启动','6':'解除对接','7':'删除'}[a]
            msg='确认'+op+'？绑定线路将恢复直连。'
            if a=='7': msg+='将删除本机身份，无法撤销。'
            if a!='2' and not confirm(msg): continue
            change(w,op)
        else: print('选项无效')
        wait_result()
errors=(ValueError,OSError,KeyError,IndexError,TypeError,sp.SubprocessError,configparser.Error)
def error_text(exc):
    return str(exc) if type(exc)==ValueError else type(exc).__name__+'，请检查配置、服务及依赖'
def inventory(ws):
    print('当前已创建'+color(len(ws),36)+'条WARP\n')
    for w in ws:
        try:
            p,st,label,_=status(w,False)
            target=color('线路'+number(p),32 if label=='运行中，未检测' else 31) if p else color('未对接',33)
            mode=color({'1':'V4','2':'V6','3':'V4+V6'}[st['mode']],36)
            text=target+'，'+mode
        except errors:
            text=color('配置异常',31)
        print(f'{int(number(w))}. WARP {number(w)}：{text}')
def batch(ws,a):
    menu_top()
    op={'3':'停止','4':'启动','5':'重启','6':'解除对接','7':'删除'}[a]
    targets=[]
    skipped=failed=done=0
    for w in ws:
        try:
            p=owner(w)
            on=state(w)['on']
            reason=''
            if not p and a!='7': reason='未对接'
            elif a in ('3','5') and not on: reason='已暂停'
            elif a=='4' and on and active(w): reason='已启动'
            if reason:
                print('跳过 WARP '+number(w)+'（'+reason+'）')
                skipped+=1
            else: targets.append(w)
        except errors as exc:
            failed+=1
            print('WARP '+number(w)+' 读取失败：'+error_text(exc))
    if targets:
        print('即将'+op+' '+str(len(targets))+' 条 WARP：'+'、'.join(map(number,targets)))
        if a in ('3','6','7'): print('相关线路将恢复服务器原生直连。')
        if a=='7':
            print('将永久删除以上 WARP 的本机身份和配置，包括未对接实例。')
        confirmed=confirm('确认批量'+op+'？')
        if not confirmed:
            print('已取消')
            return
        for w in targets:
            try:
                print('正在'+op+' WARP '+number(w))
                if a=='5': restart(w)
                else: change(w,op)
                done+=1
            except errors as exc:
                failed+=1
                print(color('WARP '+number(w)+' 操作失败：'+error_text(exc),31))
    result=f'批量{op}完成：成功{done}条，跳过{skipped}条，失败{failed}条'
    print(result)
    if targets: audit(result)
def menu():
    while True:
        menu_top()
        ws=items(root)
        print("""========== WARP 分流 ==========

1. 新增一条WARP（默认）
2. 单独设置线路

3. 停止所有WARP
4. 启动所有WARP
5. 重启所有WARP
6. 解除所有WARP的绑定
7. 删除所有WARP

0.返回主菜单
===============================
""")
        inventory(ws)
        a=input('\n===============================\n请输入：').strip() or '1'
        if a=='0': return
        try:
            if a=='1':
                p=pickline()
                if not p: continue
                m=pickmode()
                if not m: continue
                port=freeport()
                wg=identity()
                if not wg: continue
                install()
                w=root/('warp%02d'%(int(number(ws[-1]))+1 if ws else 1))
                change(w,'新增',p,m,new_config(wg,m,port))
                if pending_used:
                    pending.rename(w/'wgcf')
            elif a=='2':
                while True:
                    menu_top()
                    ws=items(root)
                    if not ws:
                        print('尚未创建WARP'); wait_result()
                        break
                    print('========== 单独设置线路 ==========\n')
                    inventory(ws)
                    n=input('\n0.返回上一层\n请输入WARP编号：').strip()
                    if n=='0': break
                    for w in ws:
                        if n in (number(w),str(int(number(w)))): details(w); break
                    else: print('编号无效'); wait_result()
                continue
            elif a in ('3','4','5','6','7'): batch(ws,a)
            else: print('选项无效')
        except errors as exc:
            print('操作失败：'+error_text(exc))
        wait_result()
# Core lifecycle: affect this manager's instances only.
previous=core.with_name('xray.previous')
resume_file=Path('/run/vless-xhttp-resume.json')
def core_version(path):
    r=run(str(path),'version',capture_output=True,text=True,timeout=10)
    match=re.search(r'^Xray\s+v?([0-9]+(?:\.[0-9]+){2})\b',r.stdout)
    if not match: raise ValueError('无法识别 Xray 版本')
    return match[1]
def github(url):
    import urllib.request,urllib.error
    if not url.startswith(('https://api.github.com/repos/XTLS/Xray-core/releases/',
                           'https://github.com/XTLS/Xray-core/releases/download/')):
        raise ValueError('发行包来源不符')
    try:
        req=urllib.request.Request(url,headers={'User-Agent':'vless-xhttp-manager'})
        with urllib.request.urlopen(req,timeout=8 if 'api.github.com' in url else 90) as r:
            return r.read()
    except urllib.error.HTTPError as e: raise ValueError('GitHub HTTP '+str(e.code)) from None
    except OSError: raise ValueError('无法连接 GitHub') from None
def release(ver=''):
    if ver and not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+',ver): raise ValueError('版本号格式应为 26.11.9 或 v26.11.9')
    data=json.loads(github('https://api.github.com/repos/XTLS/Xray-core/releases/'+('tags/v'+ver if ver else 'latest')))
    tag=data['tag_name']
    if not re.fullmatch(r'v[0-9]+\.[0-9]+\.[0-9]+',tag) or (ver and tag!='v'+ver) or data.get('draft') or (not ver and data.get('prerelease')):
        raise ValueError('官方版本标签不匹配')
    return data
def download(data,dest):
    import hashlib,io,platform,zipfile
    arch={'x86_64':'64','amd64':'64','aarch64':'arm64-v8a','arm64':'arm64-v8a','armv7l':'arm32-v7a'}.get(platform.machine().lower())
    if not arch: raise ValueError('不支持的 CPU 架构')
    name='Xray-linux-'+arch+'.zip'
    assets={a['name']:a for a in data['assets']}
    if name not in assets: raise ValueError('该版本没有 '+name)
    digest=assets[name].get('digest') or ''
    if not re.fullmatch('sha256:[0-9a-fA-F]{64}',digest):
        if name+'.dgst' not in assets: raise ValueError('官方发行包缺少 SHA256')
        hashes=github(assets[name+'.dgst']['browser_download_url']).decode()
        found=re.findall(r'(?i)\b[0-9a-f]{64}\b',hashes)
        if len(found)!=1: raise ValueError('无法确定官方 SHA256')
        digest='sha256:'+found[0]
    archive=github(assets[name]['browser_download_url'])
    if 'sha256:'+hashlib.sha256(archive).hexdigest()!=digest.lower():
        raise ValueError('SHA256 不匹配，已取消更新')
    try:
        with zipfile.ZipFile(io.BytesIO(archive)) as z:
            with z.open('xray') as src,dest.open('wb') as out: shutil.copyfileobj(src,out)
    except (KeyError,zipfile.BadZipFile): raise ValueError('Xray 压缩包无效') from None
    dest.chmod(0o755)
    if core_version(dest)!=data['tag_name'][1:]: raise ValueError('程序版本与发行标签不一致')
def managed():
    return items(root)+items(lines)
def running(ps):
    return [p for p in ps if active(p)]
def preflight(exe,ps):
    for p in ps:
        r=sp.run(['runuser','-u',user,'--',str(exe),'run','-test','-config',str(p/'config.json')],
                 cwd='/',capture_output=True,timeout=20)
        if r.returncode: raise ValueError(p.name+' 与目标版本不兼容，未切换核心')
def health(ps):
    if not ps: return
    time.sleep(1)
    for p in ps:
        pid=run('systemctl','show',unit(p),'-p','MainPID','--value',capture_output=True,text=True).stdout.strip()
        if not pid.isdigit() or pid=='0' or not active(p) or not Path('/proc',pid,'exe').samefile(core):
            raise ValueError(p.name+' 未运行预期核心')
        port=read(p)['inbounds'][0]['port']
        try:
            with socket.create_connection(('127.0.0.1',port),timeout=2): pass
        except OSError: raise ValueError(p.name+' 端口未就绪') from None
def services(action,ps):
    ordered=list(reversed(ps)) if action=='stop' else ps
    for p in ordered: ctl(action,unit(p))
    if action=='stop':
        if running(ps): raise ValueError('仍有实例在运行')
    else: health(ps)
def stamp(p):
    stat=p.stat()
    return [stat.st_dev,stat.st_ino]
def control(a):
    ps=managed()
    live=running(ps)
    saved=json.loads(resume_file.read_text()) if resume_file.exists() else {}
    op={'1':'停止','2':'启动','3':'重启'}[a]
    targets=live
    if a=='2':
        targets=[p for p in ps if p not in live and saved.get(unit(p))==stamp(p)
                 and (p.parent!=root or (state(p)['on'] and owner(p)))]
    if not targets:
        print('没有待恢复的实例。可在 3 号菜单单独启动线路。' if a=='2' else '没有运行中的实例。')
        return
    print('涉及实例：'+'、'.join(p.name for p in targets))
    if not confirm('确认'+op+'以上实例？'): return
    if a=='1':
        saved.update({unit(p):stamp(p) for p in live})
        save(resume_file,saved)
        try: services('stop',live)
        except BaseException:
            services('start',live)
            raise
    else:
        preflight(core,targets)
        services('start' if a=='2' else 'restart',targets)
        if a=='2': resume_file.unlink(missing_ok=True)
    audit('Xray '+op+' '+str(len(targets))+' 个实例')
    print(op+'完成')
def switch(data):
    import hashlib
    old=core_version(core)
    if data is None:
        if not previous.is_file(): raise ValueError('还没有可回退的核心')
        signature=core.with_name('xray.previous.sha256')
        if not signature.is_file() or signature.read_text().strip()!=hashlib.sha256(previous.read_bytes()).hexdigest():
            raise ValueError('备份校验失败，取消回退')
        new=core_version(previous)
    else: new=data['tag_name'][1:]
    if new==old: print('当前已是该版本'); return
    ps=managed()
    live=running(ps)
    print(f'Xray {old} → {new}，检查 {len(ps)} 份配置，重启 {len(live)} 个运行中的实例。')
    if not confirm('切换期间连接会短暂中断，确认继续？'): return
    with tempfile.TemporaryDirectory(dir=core.parent) as temp:
        folder=Path(temp)
        candidate=folder/'candidate'
        if data is None:
            os.link(previous,candidate)
        else:
            print('正在下载并校验 Xray '+new+' …',flush=True)
            download(data,candidate)
        folder.chmod(0o711)
        preflight(candidate,ps)
        if running(ps)!=live: raise ValueError('服务状态已变化，已取消切换')
        backup=folder/'original'
        os.link(core,backup)
        checksum=hashlib.sha256(core.read_bytes()).hexdigest()
        try:
            os.replace(candidate,core)
            services('restart',live)
            if core_version(core)!=new: raise ValueError('切换后版本不符')
        except BaseException:
            os.replace(backup,core)
            print('切换失败，已还原旧核心，正在恢复原运行实例。')
            try: services('restart',live)
            except Exception as exc:
                audit('Xray 回滚后实例恢复失败')
                raise ValueError('旧核心已还原，部分实例恢复失败，请查看运行日志') from exc
            audit('Xray 切换失败，已回滚至 '+old)
            raise
        os.replace(backup,previous)
        put(core.with_name('xray.previous.sha256'),checksum.encode())
    audit('Xray '+old+' → '+new)
    print('切换完成。当前版本：'+new+'，可回退版本：'+old)
def core_menu():
    menu_top()
    if not core.is_file(): print('Xray 未安装，请先搭建线路。'); return
    print('正在查询 Xray 官方正式版…',flush=True)
    try:
        latest=release()
        text=latest['tag_name'][1:]
    except errors as exc:
        latest=None
        text='查询失败（'+error_text(exc)+'）'
    while True:
        menu_top()
        ps=managed()
        n=len(running(ps))
        print('========== Xray 核心管理 ==========\n')
        print('当前版本：'+color(core_version(core),36))
        print('最新版本：'+color(text,36 if latest else 33))
        print('运行状态：'+(color('运行中',32) if n else color('已停止',31))+f'（{n}/{len(ps)} 个实例）')
        print('\n1. 停止 Xray\n2. 启动 Xray\n3. 重启 Xray\n\n4. 更新至最新正式版\n5. 更换指定版本\n6. 回退上一版本\n\n0. 返回主菜单')
        a=input('请输入：').strip()
        if a=='0': return
        try:
            if a in ('1','2','3'): control(a)
            elif a=='4':
                if latest: switch(latest)
                else: print(text)
            elif a=='5':
                menu_top()
                ver=input('请输入官方版本号，例如 26.11.9（0 返回）：').strip()
                if ver.startswith('v'): ver=ver[1:]
                if not ver or ver=='0': continue
                switch(release(ver))
            elif a=='6': switch(None)
            else: print('选项无效')
        except errors as exc: print('操作失败：'+error_text(exc))
        wait_result()

def confirm(msg):
    while True:
        a=input(msg+'\n确定，输入1\n取消，输入2\n\n返回，输入0\n请输入：').strip()
        if a in ('0','1','2'): return a=='1'
        print('请输入 1、2 或 0')
# LeoCF installation and settings
import shlex,stat
etc=Path('/etc/systemd')
units=etc/'system'
entry=Path('/usr/local/bin/leocf')
boot_off=base/'autostart.off'
nsconf=etc/'journald@leocf.conf'
marker='# Managed by LeoCF'
drops=[units/(n+'@.service.d')/'80-leocf-log.conf' for n in (user,'vless-warp')]
def owned(path):
    return not path.is_symlink() and path.is_file() and marker in path.read_text(errors='replace').splitlines()[:2]
def update_text(path,text,mode):
    if path.is_symlink() or (path.exists() and not owned(path)):
        raise ValueError('同名文件不属于 LeoCF，已保留：'+str(path))
    if path.exists() and path.read_text()==text: return False
    if path.parent.is_symlink(): raise ValueError('拒绝链接目录：'+str(path.parent))
    if not path.parent.exists():
        path.parent.mkdir(mode=0o755,parents=True)
        path.parent.chmod(0o755)
    put(path,text.encode())
    path.chmod(mode)
    return True
def log_limit():
    f=base/'log-mb'
    return int(f.read_text()) if f.is_file() else 100
def configure_logs(mb):
    if not 16<=mb<=10240: raise ValueError('日志预算范围为 16–10240 MB')
    if '--namespace' not in run('journalctl','--help',capture_output=True,text=True).stdout:
        raise ValueError('此系统不支持独立日志空间，保留系统日志设置')
    for f in [nsconf]+drops:
        if f.is_symlink() or (f.exists() and not owned(f)): raise ValueError('日志设置冲突：'+str(f))
    # Keep 1 MiB for the action history; journald rotates whole files.
    size=mb-1
    changed=update_text(nsconf,f'{marker}\n[Journal]\nSystemMaxUse={size}M\nRuntimeMaxUse={size}M\nSystemMaxFileSize={max(2,size//8)}M\nRuntimeMaxFileSize={max(2,size//8)}M\n',0o644)
    reload_units=False
    for f in drops:
        if update_text(f,marker+'\n[Service]\nLogNamespace=leocf\n',0o644): reload_units=True
    if reload_units:
        ctl('daemon-reload')
        print('独立日志已配置，运行中的旧实例下次重启后接入。')
    if changed: ctl('try-restart','systemd-journald@leocf.service')
    if not (base/'log-mb').exists() or log_limit()!=mb: put(base/'log-mb',str(mb).encode())
command_file=base/'command-name'
def command_name():
    name=command_file.read_text().strip() if command_file.is_file() else 'leocf'
    if not re.fullmatch('[A-Za-z][A-Za-z0-9_-]{0,63}',name): raise ValueError('快捷命令配置无效')
    return name
def launcher(path):
    if path.name!='leocf.sh' or not path.is_file(): raise ValueError('请使用 leocf.sh 文件名')
    if not (path.stat().st_uid==0 and not path.stat().st_mode & 0o022):
        raise ValueError('脚本须由 root 持有，且其他用户没有写权限')
    return '#!/bin/bash\n'+marker+'\nexec /bin/bash '+shlex.quote(str(path))+' "$@"\n'
def check_entry(name,text):
    dest=entry.parent/name
    if dest.is_symlink(): raise ValueError('已有同名链接，未覆盖')
    if dest.exists():
        if not owned(dest) or dest.read_text()!=text: raise ValueError('已有同名文件，未覆盖')
    elif shutil.which(name) or sp.call(['/bin/bash','--noprofile','--norc','-c','type -t -- "$1"','_',name],
            stdout=sp.DEVNULL,stderr=sp.DEVNULL)==0:
        raise ValueError('命令已被占用，请换一个名称')
    return dest
def command_settings(path):
    menu_top()
    old=command_name()
    text=launcher(path)
    print('========== 唤起脚本命令 ==========\n\n当前命令：'+old+'\n直接回车使用默认命令 leocf，输入 0 返回。\n')
    while True:
        name=input('请输入您的命令：').strip() or 'leocf'
        if name=='0': return
        if not re.fullmatch('[A-Za-z][A-Za-z0-9_-]{0,63}',name):
            print('请以英文字母开头，只使用英文字母、数字、下划线或短横线，最长 64 个字符。')
            continue
        try: dest=check_entry(name,text)
        except ValueError as exc:
            print(exc)
            continue
        break
    if not confirm('确认设置唤起命令？'+old+' → '+name): return
    prior=entry.parent/old
    created=update_text(dest,text,0o755)
    try:
        if not os.access(dest,os.X_OK): dest.chmod(0o755)
        put(command_file,(name+'\n').encode())
    except BaseException:
        if created: dest.unlink(missing_ok=True)
        raise
    if prior!=dest and owned(prior) and prior.read_text()==text:
        prior.unlink()
    audit('设置唤起命令 '+old+' → '+name)
    print('已设置。以后输入 '+name+' 即可启动脚本。')
    wait_result()
def setup(path):
    if not base.exists():
        base.mkdir(mode=0o755)
        base.chmod(0o755)
    try:
        name=command_name()
        text=launcher(path)
        dest=check_entry(name,text)
        if update_text(dest,text,0o755):
            print('已设置快捷命令 '+name+' → '+str(path))
            wait_result()
    except (OSError,ValueError) as e:
        print('快捷命令未设置：',e)
        wait_result()
    if not owned(nsconf) or not all(owned(f) for f in drops): configure_logs(log_limit())
def boot_settings():
    menu_top()
    ps=managed()
    print('========== 开机自启 ==========')
    print('新增实例默认：'+('关闭' if boot_off.exists() else '开启'))
    print('已设置自启：%d/%d 个实例'% (sum(enabled(p) for p in ps),len(ps)))
    a=input('\n1. 开启开机自启\n2. 关闭开机自启\n\n0. 返回上一层\n请输入：').strip()
    if a not in ('1','2'): return
    if not confirm('应用到全部线路及已对接的启用中 WARP？不改变当前运行状态。'): return
    changes=[]
    try:
        for p in ps:
            want=a=='1' and (p.parent!=root or (state(p)['on'] and owner(p) is not None))
            if enabled(p)!=want:
                changes.append((p,not want))
                ctl('enable' if want else 'disable',unit(p))
                if enabled(p)!=want: raise ValueError(p.name+' 自启状态未生效')
        if a=='1': boot_off.unlink(missing_ok=True)
        else: put(boot_off,b'off\n')
    except BaseException:
        for p,was in reversed(changes): ctl('enable' if was else 'disable',unit(p))
        raise
    audit('开机自启'+('开启' if a=='1' else '关闭'))
    print('开机自启设置已保存'); wait_result()
def log_settings():
    menu_top()
    print('日志预算：%dM（含 1M 操作记录）。独立日志按文件轮转，实际占用可浮动。'%log_limit())
    val=input('输入新的上限（MB，16–10240），回车默认 100，0 返回：').strip() or '100'
    if val=='0': return
    if not val.isdecimal() or not 16<=int(val)<=10240: raise ValueError('请输入 16–10240 的整数')
    if not confirm('将日志预算改为 '+val+'M？缩小后旧日志可能被轮转清理。'): return
    configure_logs(int(val))
    audit('日志预算 '+val+'M')
    print('已保存，旧实例重启后接入独立日志。'); wait_result()
def remove_file(path):
    if path.is_symlink() or path.is_file(): path.unlink()
def empty_dir(p):
    if p.is_dir() and not p.is_symlink() and not any(p.iterdir()): p.rmdir()
def uninstall(path):
    menu_top()
    if path.name!='leocf.sh' or not path.is_file() or '# LeoCF manager' not in path.read_text().splitlines()[:4]:
        raise ValueError('无法确认脚本路径，未卸载')
    for d in (base,core.parent,lines,root,base/'pending-wgcf'):
        if d.is_symlink() or d.resolve()!=d: raise ValueError('拒绝非标准安装路径：'+str(d))
    templates={units/(user+'@.service'):lines,template:root}
    for f,d in templates.items():
        expected='ExecStart='+str(core)+' run -config '+str(d)+'/%i/config.json'
        if f.is_symlink() or (f.exists() and expected not in f.read_text().splitlines()):
            raise ValueError('存在其他服务模板，未卸载：'+str(f))
    print('========== 卸载 LeoCF ==========')
    print('将停止所有托管线路和 WARP，删除其配置、运行证书、WARP 身份、备份、核心、专属日志及缓存。')
    shortcut=entry.parent/command_name()
    print('删除快捷命令 '+shortcut.name+' 及当前脚本：'+str(path))
    print('保留手动填写的 /root/SSL*/ 证书、系统公共日志及共享依赖。操作不可撤销。')
    if not confirm('确定卸载？'): return False
    for f,d in templates.items():
        if not f.exists(): continue
        prefix='line' if d==lines else 'warp'
        names={unit(p) for p in items(d)}
        for p in d.glob(prefix+'*'):
            if re.fullmatch(prefix+r'[0-9]{2,}',p.name): names.add(unit(p))
        for action in ('list-units','list-unit-files'):
            listing=run('systemctl',action,'--all','--no-legend','--plain',f.name.replace('@','@'+prefix+'*'),capture_output=True,text=True)
            for name in listing.stdout.split():
                if re.fullmatch(re.escape(f.name.split('@')[0])+'@'+prefix+r'[0-9]{2,}\.service',name): names.add(name)
        for name in sorted(names): ctl('disable','--now',name)
    if owned(nsconf):
        ctl('stop','systemd-journald@leocf.socket','systemd-journald@leocf.service')
        machine=Path('/etc/machine-id').read_text().strip()
        if re.fullmatch('[0-9a-f]{32}',machine):
            for folder in ('/var/log/journal','/run/log/journal'):
                j=Path(folder)/(machine+'.leocf')
                if j.is_dir() and j.resolve()==j:
                    for f in j.iterdir():
                        if f.name.endswith(('.journal','.journal~')): remove_file(f)
                    empty_dir(j)
        nsconf.unlink()
    for f in drops:
        if owned(f):
            f.unlink()
            empty_dir(f.parent)
    for f in templates: remove_file(f)
    ctl('daemon-reload')
    known={'feature','name','client.txt','config.json','state.json','key.pem','cert.pem','warp_id','wgcf-account.toml','wgcf-profile.conf'}
    def clean(folder):
        if not folder.is_dir() or folder.is_symlink(): return
        for f in folder.iterdir():
            if f.name in known: remove_file(f)
            elif f.name=='wgcf' or re.fullmatch(r'line[0-9]{2,}',f.name): clean(f)
        empty_dir(folder)
    for parent,pattern in [(lines,r'line\d{2,}|\.(?:stage|backup)-line\d+\.[a-zA-Z0-9]+'),(root,r'warp\d{2,}|\.deleted-warp\d+-[0-9a-f]+')]:
        if parent.is_dir():
            for p in parent.iterdir():
                if re.fullmatch(pattern,p.name): clean(p)
                elif re.fullmatch(r'line\d+\.backup\.\d+\.tar\.gz',p.name): remove_file(p)
            empty_dir(parent)
    clean(base/'pending-wgcf')
    for name in ('xray','xray.previous','xray.previous.sha256','wgcf'): remove_file(core.parent/name)
    empty_dir(core.parent)
    if (base/'created-user').is_file():
        import pwd
        try: account=pwd.getpwnam(user)
        except KeyError: pass
        else:
            if str(account.pw_uid)==(base/'created-user').read_text().strip() and account.pw_shell.endswith('/nologin'):
                run('userdel',user)
    for name in ('actions.log','actions.tmp','command-name','log-mb','autostart.off','created-user'): remove_file(base/name)
    empty_dir(base)
    remove_file(resume_file)
    if owned(shortcut) and shlex.quote(str(path))+' "$@"' in shortcut.read_text(): shortcut.unlink()
    for p in (core.parent,base):
        if p.exists(): print('已保留未识别文件：'+str(p))
    path.unlink()
    print('LeoCF 已卸载。')
    return True

if __name__=='__main__':
    if sys.argv[3:]==['--summary']:
        counts()
    elif len(sys.argv)>3 and re.fullmatch(r'line[0-9]{2,}',sys.argv[3]):
        p=lines/sys.argv[3]
        if binding(p):
            w=root/('warp'+binding(p))
            if w not in items(root) or owner(w)!=p: sys.exit('无法验证绑定关系')
            change(w,'解除对接')
    else:
        lock=open('/run/vless-xhttp.lock','a')
        try: fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError: sys.exit('已有线路正在操作')
        try:
            if sys.argv[3:]==['--core']: core_menu()
            elif sys.argv[3:]==['--boot']: boot_settings()
            elif sys.argv[3:]==['--size']: log_settings()
            elif sys.argv[3:4]==['--command']: command_settings(Path(sys.argv[4]))
            elif sys.argv[3:4]==['--setup']: setup(Path(sys.argv[4]))
            elif sys.argv[3:4]==['--uninstall']:
                if uninstall(Path(sys.argv[4])):
                    Path('/run/vless-xhttp.lock').unlink(missing_ok=True)
                    sys.exit(0)
                sys.exit(2)
            else: menu()
        except errors as exc: sys.exit('操作失败：'+error_text(exc))
        except (EOFError,KeyboardInterrupt): sys.exit(2)

WARP_PY
)" "$BASE_DIR" "$INSTALL_DIR/xray" "$@"
}
uninstall_menu(){
  if warp_menu --uninstall "$SCRIPT_FILE"; then exit 0
  elif [[ $? != 2 ]]; then warn "卸载未完成，请查看上方提示。"; pause; fi
}
settings_menu(){
  local option size
  while true; do
    menu_top
    size=100
    if [[ -s "$BASE_DIR/log-mb" ]]; then size=$(cat "$BASE_DIR/log-mb"); fi
    printf '========== 脚本设置 ==========\n\n1. 脚本日志\n2. 日志大小（%sM）\n3. 开机自启\n4. 卸载脚本\n5. 唤起脚本命令\n\n0. 返回主菜单\n' "$size"
    read -r -p "请输入：" option
    case $option in
      1) logs;;
      2) warp_menu --size || pause;;
      3) warp_menu --boot || pause;;
      4) uninstall_menu;;
      5) warp_menu --command "$SCRIPT_FILE" || pause;;
      0) return 0;;
      *) warn "无效选项"; pause;;
    esac
  done
}
main_menu(){
  check_root
  SCRIPT_FILE=$(readlink -f -- "${BASH_SOURCE[0]}")
  if ! command -v python3 >/dev/null; then install_dependencies; fi
  warp_menu --setup "$SCRIPT_FILE" || { warn "初始化未完成，请核对上述提示。"; pause; }
  while true; do
    menu_top
    echo "==========================================="
    printf '         \033[1mNAT小鸡搭梯子专用脚本\033[0m\n'
    echo "                               by：ChatGPT"
    echo "==========================================="
    echo
    echo "1. 搭建 VLESS + XHTTP + CDN"
    printf '2. 搭建 VLESS + XHTTP + \033[38;5;208mTLS\033[0m + CDN\n'
    cat <<'MENU'

3. 线路管理
4. WARP分流
5. 【核心】Xray设置

9. 脚本设置
0. 退出脚本
00.卸载脚本
==============当前服务器情况===============
MENU
    summary
    echo "==========================================="
    read -r -p "请选择功能 [0-9]: " choice
    case "$choice" in
      1) dispatch run_feature 1 "VLESS + XHTTP + CDN";;
      2) dispatch run_feature 2 "VLESS + XHTTP + TLS + CDN";;
      3) manage;;
      4) warp_menu || pause;;
      5) if [[ ! -x "$INSTALL_DIR/xray" ]]; then warn "Xray 未安装，请先搭建线路。"; pause; else warp_menu --core || pause; fi;;
      9) settings_menu;;
      00) uninstall_menu;;
      0) exit 0;;
      *) warn "无效选项"; pause;;
    esac
  done
}
main_menu
