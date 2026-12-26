#!/usr/bin/env bash
# SOCKS5 TCP/UDP 检测器（单文件 .sh，无 Python）
# 依赖：curl、jq、perl（Perl 用于实现 SOCKS5 UDP ASSOCIATE 与 UDP DNS 实测）
set -Eeuo pipefail

API_URL="https://proxy.scdn.io/api/get_proxy.php"
COUNT="${1:-20}"
TIMEOUT=6
WORKERS=8
OUT_DIR="${PWD}"
RESULT_JSON="${OUT_DIR}/socks5_results.json"
VALID_TXT="${OUT_DIR}/socks5_udp_valid.txt"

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
syswrite($tcp, pack('C*', 5, 1, 0)) == 3 or die "greeting write failed";
my $g = readn($tcp, 2);
my ($gver, $gmethod) = unpack('C2', $g);\n$gver == 5 && $gmethod == 0 or die "proxy does not accept no-auth";

# UDP ASSOCIATE，客户端地址/端口未知时按 RFC 1928 使用 0.0.0.0:0
my $req = pack('C*', 5, 3, 0, 1) . pack('C4', 0,0,0,0) . pack('n', 0);
syswrite($tcp, $req) == length($req) or die "UDP ASSOCIATE write failed";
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
send($udp, $udp_frame, 0, $dest) == length($udp_frame) or die "UDP send failed";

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
info "获取到 ${#proxies[@]} 个代理，开始检测（最多并发 $WORKERS 个）"
printf 'proxy\ttcp\tudp_associate_dns\ttcp_exit_ip\tdelay_ms\tstatus\n' > "$RESULT_JSON.tsv"
: > "$VALID_TXT"

check_one() {
  local proxy="$1" host port start end delay tcp=FAIL udp=FAIL exit_ip="-"
  if [[ "$proxy" != *:* ]]; then
    printf '%s\tFAIL\tFAIL\t-\t0\tINVALID\n' "$proxy" >> "$RESULT_JSON.tsv"
    return
  fi
  host="${proxy%:*}"; port="${proxy##*:}"
  [[ "$port" =~ ^[0-9]+$ ]] || {
    printf '%s\tFAIL\tFAIL\t-\t0\tINVALID\n' "$proxy" >> "$RESULT_JSON.tsv"; return;
  }
  start=$(date +%s%3N)

  # curl 的 SOCKS5 CONNECT 测试只验证 TCP 代理能力
  if curl -fsS --socks5-hostname "${host}:${port}" \
      --connect-timeout "$TIMEOUT" --max-time "$((TIMEOUT+2))" \
      https://api.ipify.org -o "$tmpdir/ip.$BASHPID" 2>/dev/null; then
    tcp=OK
    exit_ip=$(tr -d '\r\n' < "$tmpdir/ip.$BASHPID")
  fi

  # 真实 UDP DNS 测试；Perl 只作为本脚本内嵌的二进制协议处理器，不需要 Python
  if timeout "$((TIMEOUT+3))" perl "$tmpdir/udp_test.pl" "$host" "$port" "$TIMEOUT" \
      >/dev/null 2>&1; then
    udp=OK
  fi

  end=$(date +%s%3N); delay=$((end-start))
  local status=NO
  if [[ "$tcp" == OK && "$udp" == OK ]]; then
    status=TCP_UDP_OK
    printf '%s\n' "$proxy" >> "$VALID_TXT"
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$proxy" "$tcp" "$udp" "$exit_ip" "$delay" "$status" >> "$RESULT_JSON.tsv"
  printf '%-22s TCP:%-4s UDP/DNS:%-4s TCP出口:%-16s %sms %s\n' "$proxy" "$tcp" "$udp" "$exit_ip" "$delay" "$status"
}

export -f check_one
export TIMEOUT tmpdir RESULT_JSON VALID_TXT
# 用 xargs 控制并发；每个代理单独执行 Bash 子进程
printf '%s\n' "${proxies[@]}" | xargs -r -P "$WORKERS" -I '{}' bash -c 'check_one "$@"' _ '{}'

# 生成标准 JSON，保留字段便于后续 HY2 脚本读取
jq -Rn '
  [inputs | split("\t") |
   select(length == 6) |
   {proxy:.[0], tcp:.[1], udp_associate_dns:.[2],
    tcp_exit_ip:.[3], delay_ms:(.[4]|tonumber), status:.[5]}]
' < "$RESULT_JSON.tsv" > "$RESULT_JSON"

tcp_count=$(jq '[.[] | select(.tcp=="OK")] | length' "$RESULT_JSON")
udp_count=$(jq '[.[] | select(.udp_associate_dns=="OK")] | length' "$RESULT_JSON")
valid_count=$(jq '[.[] | select(.status=="TCP_UDP_OK")] | length' "$RESULT_JSON")

printf '\n========== 检测完成 ==========\n'
printf '代理总数：%s\nTCP 可用：%s\nUDP DNS 可用：%s\nTCP+UDP 初筛通过：%s\n' \
  "${#proxies[@]}" "$tcp_count" "$udp_count" "$valid_count"
printf '详细 JSON：%s\n' "$RESULT_JSON"
printf '可用代理列表：%s\n' "$VALID_TXT"
printf '\n注意：通过 UDP DNS 测试仅表示该代理能转发这次 IPv4 DNS UDP 请求，不等于已证明所有 UDP 应用流量或 HY2 全流量均兼容。\n'
