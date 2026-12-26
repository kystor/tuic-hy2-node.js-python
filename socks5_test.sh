#!/usr/bin/env bash
# SOCKS5 TCP/UDP 检测器（单文件 .sh，无 Python）
# 依赖：curl、jq、perl（Perl 用于实现 SOCKS5 UDP ASSOCIATE 与 UDP DNS 实测）
set -Eeuo pipefail

API_URL="https://proxy.scdn.io/api/get_proxy.php"
COUNT="${1:-20}"
TIMEOUT=6
WORKERS=1 # 顺序检测，避免低 PID 限额 VPS fork 爆满
OUT_DIR="${PWD%/}"
[[ -n "$OUT_DIR" ]] || OUT_DIR="/"
if [[ "$OUT_DIR" == "/" ]]; then
  RESULT_JSON="/socks5_results.json"
  VALID_TXT="/socks5_udp_valid.txt"
else
  RESULT_JSON="${OUT_DIR}/socks5_results.json"
  VALID_TXT="${OUT_DIR}/socks5_udp_valid.txt"
fi

red(){ printf '\033[31m%s\033[0m\n' "$*"; }
green(){ printf '\033[32m%s\033[0m\n' "$*"; }
yellow(){ printf '\033[33m%s\033[0m\n' "$*"; }
info(){ printf '[*] %s\n' "$*"; }

if ! [[ "$COUNT" =~ ^[0-9]+$ ]] || (( COUNT < 1 || COUNT > 20 )); then
  red "数量必须是 1～20。用法：bash socks5_test.sh [数量]"
  exit 1
fi

for cmd in curl jq perl; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    red "缺少依赖：$cmd"
    yellow "Debian/Ubuntu 安装命令：apt-get update && apt-get install -y curl jq perl"
    exit 1
  fi
done

# Perl 辅助段：保持 SOCKS5 UDP ASSOCIATE 的 TCP 控制连接存活，
# 通过 SOCKS5 UDP relay 向公共 DNS 发送查询，并验证 DNS transaction ID。
# SOCKS5 UDP 关联会在其 TCP 控制连接关闭时终止，不能只发完握手就关闭 TCP。
UDP_HELPER=$(cat <<'PERL'
use strict;
use warnings;
use IO::Socket::INET;
use Socket qw(inet_aton inet_ntoa sockaddr_in);
use Time::HiRes qw(time);

my ($host, $port, $timeout) = @ARGV;
$timeout ||= 6;

sub readn {
    my ($fh, $n) = @_;
    my $buf = '';
    while (length($buf) < $n) {
        my $r = sysread($fh, my $part, $n - length($buf));
        die "control connection closed" unless defined($r) && $r > 0;
        $buf .= $part;
    }
    return $buf;
}

my $tcp = IO::Socket::INET->new(
    PeerHost => $host, PeerPort => $port, Proto => 'tcp', Timeout => $timeout
) or die "TCP connect failed";
$tcp->autoflush(1);

# SOCKS5 greeting：仅协商无认证方式（0x00）
my $greet_written = syswrite($tcp, pack('C*', 5, 1, 0));
defined($greet_written) && $greet_written == 3
    or die "greeting write failed: " . ($! || "short write");
my $g = readn($tcp, 2);
my ($gver, $gmethod) = unpack('C2', $g);
$gver == 5 && $gmethod == 0 or die "proxy does not accept no-auth";

# UDP ASSOCIATE，客户端地址/端口未知时按 RFC 1928 使用 0.0.0.0:0
my $req = pack('C*', 5, 3, 0, 1) . pack('C4', 0,0,0,0) . pack('n', 0);
my $req_written = syswrite($tcp, $req);
defined($req_written) && $req_written == length($req)
    or die "UDP ASSOCIATE write failed: " . ($! || "short write");
my ($ver,$rep,$rsv,$atyp) = unpack('C4', readn($tcp,4));
$ver == 5 && $rep == 0 or die "UDP ASSOCIATE rejected (REP=$rep)";

my $relay;
if ($atyp == 1) {
    $relay = inet_ntoa(readn($tcp,4));
} elsif ($atyp == 3) {
    my $len = unpack('C', readn($tcp,1));
    $relay = readn($tcp,$len);
} elsif ($atyp == 4) {
    die "IPv6 relay address is not supported by this test build";
} else {
    die "invalid relay address type";
}
my $relay_port = unpack('n', readn($tcp,2));
$relay = $host if $relay eq '0.0.0.0' || $relay eq '';

my $relay_ip = inet_aton($relay) or die "cannot resolve UDP relay address";
my $udp = IO::Socket::INET->new(LocalAddr=>'0.0.0.0', LocalPort=>0, Proto=>'udp')
    or die "cannot create UDP socket";

# DNS A 查询 example.com，目标 DNS 为 1.1.1.1:53
my $id = int(rand(65536));
my $dns = pack('nnnnnn', $id, 0x0100, 1, 0, 0, 0)
        . pack('C*', 7) . 'example' . pack('C*', 3) . 'com' . pack('C*', 0)
        . pack('nn', 1, 1);
my $udp_frame = pack('C*', 0,0,0,1) . inet_aton('1.1.1.1') . pack('n',53) . $dns;

my $dest = sockaddr_in($relay_port, $relay_ip);
my $sent = send($udp, $udp_frame, 0, $dest);
defined($sent) or die "UDP send failed: $! (relay=$relay:$relay_port)";
$sent == length($udp_frame) or die "UDP short send: $sent/" . length($udp_frame) . " (relay=$relay:$relay_port)";

my $rin = '';
vec($rin, fileno($udp), 1) = 1;
my $n = select(my $rout=$rin, undef, undef, $timeout);
$n > 0 or die "UDP DNS timeout";
my $from = recv($udp, my $answer, 4096, 0);
defined($from) or die "UDP receive failed";
length($answer) >= 10 or die "short SOCKS5 UDP response";

my ($ur,$frag,$ua) = unpack('C3', substr($answer,0,3));
$ur == 0 && $frag == 0 or die "invalid SOCKS5 UDP header";
my $off;
if ($ua == 1) { $off = 10; }
elsif ($ua == 3) { $off = 7 + unpack('C',substr($answer,4,1)); }
elsif ($ua == 4) { $off = 22; }
else { die "invalid UDP response address type"; }

my $payload = substr($answer,$off);
length($payload) >= 12 or die "short DNS response";
my ($rid,$flags) = unpack('nn',substr($payload,0,4));
$rid == $id or die "DNS transaction ID mismatch";
($flags & 0x8000) or die "DNS response flag missing";
($flags & 0x000f) == 0 or die "DNS server returned error";
print "UDP_DNS_OK\n";
close($udp);
close($tcp);
PERL
)

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT
printf '%s\n' "$UDP_HELPER" > "$tmpdir/udp_test.pl"

info "正在从代理池获取最多 $COUNT 个 SOCKS5 节点..."
api_json=$(curl -fsS --connect-timeout 10 --max-time 20 \
  "${API_URL}?protocol=socks5&count=${COUNT}" ) || {
  red "API 请求失败"; exit 1;
}
api_code=$(printf '%s' "$api_json" | jq -r '.code // empty')
if [[ "$api_code" != "200" ]]; then
  red "API 返回异常：$(printf '%s' "$api_json" | jq -c '.')"
  exit 1
fi

mapfile -t proxies < <(printf '%s' "$api_json" | jq -r '.data.proxies[]?')
if (( ${#proxies[@]} == 0 )); then red "API 没有返回代理"; exit 1; fi
info "获取到 ${#proxies[@]} 个代理，开始检测（顺序检测，不启动并发子任务）"
printf 'proxy\ttcp\ttls\tudp_associate_dns\tudp_error\ttcp_exit_ip\tdelay_ms\tstatus\n' > "$RESULT_JSON.tsv"
: > "$VALID_TXT"

check_one() {
  local proxy="$1" host port start end delay tcp=FAIL tls=NA udp=FAIL udp_error="-" exit_ip="-"
  # 先在当前 shell 固定临时文件名；不要在 $(...) 内重新展开 BASHPID，
  # 因为命令替换会启动子 shell，BASHPID 会变成另一个 PID。
  local ip_file="$tmpdir/ip.$BASHPID"
  local udp_out="$tmpdir/udp.out.$BASHPID"
  local udp_err="$tmpdir/udp.err.$BASHPID"
  if [[ "$proxy" != *:* ]]; then
    printf '%s\tFAIL\tNA\tFAIL\tINVALID proxy format\t-\t0\tINVALID\n' "$proxy" >> "$RESULT_JSON.tsv"
    return
  fi
  host="${proxy%:*}"; port="${proxy##*:}"
  [[ "$port" =~ ^[0-9]+$ ]] || {
    printf '%s\tFAIL\tNA\tFAIL\tInvalid proxy port\t-\t0\tINVALID\n' "$proxy" >> "$RESULT_JSON.tsv"; return;
  }
  start=$(date +%s%3N)

  # 先严格验证 TLS；成功代表 TCP/HTTPS 可用且证书可信。
  if curl -fsS --socks5-hostname "${host}:${port}" \
      --connect-timeout "$TIMEOUT" --max-time "$((TIMEOUT+2))" \
      https://api.ipify.org -o "$ip_file" 2>/dev/null; then
    tcp=OK
    tls=VERIFIED
    exit_ip=$(tr -d '\r\n' < "$ip_file")
  else
    # 仅作连通性回退：跳过证书验证，不代表 HTTPS 安全可信。
    if curl -kfsS --socks5-hostname "${host}:${port}" \
        --connect-timeout "$TIMEOUT" --max-time "$((TIMEOUT+2))" \
        https://api.ipify.org -o "$ip_file" 2>/dev/null; then
      tcp=OK
      tls=UNVERIFIED
      exit_ip=$(tr -d '\r\n' < "$ip_file")
    fi
  fi

  # 真实 UDP DNS 测试，并保存失败原因供排查。
  if timeout "$((TIMEOUT+3))" perl "$tmpdir/udp_test.pl" "$host" "$port" "$TIMEOUT" \
      >"$udp_out" 2>"$udp_err"; then
    udp=OK
  else
    udp_error=$(tr '\n' ' ' < "$udp_err" | cut -c1-120)
    [[ -n "$udp_error" ]] || udp_error="UDP test failed (timeout or no diagnostic)"
  fi

  end=$(date +%s%3N); delay=$((end-start))
  local status=NO
  if [[ "$tcp" == OK && "$udp" == OK ]]; then
    if [[ "$tls" == VERIFIED ]]; then status=TCP_UDP_OK
    else status=TCP_UDP_OK_TLS_UNVERIFIED; fi
    printf '%s\n' "$proxy" >> "$VALID_TXT"
  elif [[ "$tcp" == OK ]]; then
    if [[ "$tls" == VERIFIED ]]; then status=TCP_OK_UDP_FAIL
    else status=TCP_OK_TLS_UNVERIFIED_UDP_FAIL; fi
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$proxy" "$tcp" "$tls" "$udp" "$udp_error" "$exit_ip" "$delay" "$status" >> "$RESULT_JSON.tsv"
  printf '%-22s TCP:%-4s TLS:%-10s UDP/DNS:%-4s 出口:%-16s %sms %s\n' "$proxy" "$tcp" "$tls" "$udp" "$exit_ip" "$delay" "$status"
  if [[ "$udp" != OK ]]; then printf '  UDP失败原因：%s\n' "$udp_error"; fi
}

# 顺序检测：低配/NAT/LXC VPS 常有较低 PID 限额，避免 xargs + 多层子进程耗尽进程数
for proxy in "${proxies[@]}"; do
  check_one "$proxy"
done

# 生成标准 JSON，保留字段便于后续 HY2 脚本读取
jq -Rn '
  [inputs | split("\t") |
   select(length == 8 and .[0] != "proxy") |
   {proxy:.[0], tcp:.[1], tls:.[2], udp_associate_dns:.[3],
    udp_error:.[4], tcp_exit_ip:.[5], delay_ms:(.[6]|tonumber), status:.[7]}]
' < "$RESULT_JSON.tsv" > "$RESULT_JSON"

tcp_count=$(jq '[.[] | select(.tcp=="OK")] | length' "$RESULT_JSON")
udp_count=$(jq '[.[] | select(.udp_associate_dns=="OK")] | length' "$RESULT_JSON")
valid_count=$(jq '[.[] | select(.udp_associate_dns=="OK" and .tcp=="OK")] | length' "$RESULT_JSON")
tls_unverified_count=$(jq '[.[] | select(.tls=="UNVERIFIED")] | length' "$RESULT_JSON")

printf '\n========== 检测完成 ==========\n'
printf '代理总数：%s\nTCP 可用：%s\nTLS 证书不可信：%s\nUDP DNS 可用：%s\nTCP+UDP 初筛通过：%s\n' \
  "${#proxies[@]}" "$tcp_count" "$tls_unverified_count" "$udp_count" "$valid_count"
printf '详细 JSON：%s\n' "$RESULT_JSON"
printf '可用代理列表：%s\n' "$VALID_TXT"
printf '\n注意：通过 UDP DNS 测试仅表示该代理能转发这次 IPv4 DNS UDP 请求，不等于已证明所有 UDP 应用流量或 HY2 全流量均兼容。\n'
