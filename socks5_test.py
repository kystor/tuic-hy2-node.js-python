#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
SOCKS5 TCP/UDP 检测工具
功能：
1. 从代理池 API 获取 SOCKS5 代理
2. 检测 TCP 连接
3. 检测 SOCKS5 UDP ASSOCIATE
4. 通过 SOCKS5 UDP 中继发送 DNS 请求
5. 查询 TCP 出口 IP
6. 保存检测结果到 JSON
"""
import socket
import struct
import json
import time
import random
import threading
import concurrent.futures
import urllib.request
import urllib.parse
API_URL = "https://proxy.scdn.io/api/get_proxy.php"
COUNT = 20
TIMEOUT = 6
WORKERS = 10
# 用于查询出口 IP 的 HTTPS 服务
IP_CHECK_URL = "https://api.ipify.org"
def get_proxies():
    """从代理池 API 获取 SOCKS5 代理"""
    url = API_URL + "?protocol=socks5&count=" + str(COUNT)
    print("[*] 正在获取 SOCKS5 代理...")
    try:
        req = urllib.request.Request(
            url,
            headers={"User-Agent": "Mozilla/5.0"}
        )
        with urllib.request.urlopen(req, timeout=15) as response:
            data = json.loads(response.read().decode("utf-8"))
        if data.get("code") != 200:
            print("[!] API 返回异常:", data)
            return []
        proxies = data.get("data", {}).get("proxies", [])
        print("[+] 获取到 {} 个代理".format(len(proxies)))
        return proxies
    except Exception as e:
        print("[!] API 获取失败:", e)
        return []
def parse_proxy(proxy):
    """解析 IP:PORT"""
    host, port = proxy.rsplit(":", 1)
    return host, int(port)
def socks5_connect(sock, host, port):
    """执行 SOCKS5 握手及 CONNECT 请求"""
    # 不需要认证
    sock.sendall(b"\x05\x01\x00")
    response = sock.recv(2)
    if response != b"\x05\x00":
        raise Exception("SOCKS5 不接受无认证方式")
    # 发送 CONNECT 请求，域名格式
    domain = host.encode()
    request = (
        b"\x05\x01\x00\x03"
        + bytes([len(domain)])
        + domain
        + struct.pack("!H", port)
    )
    sock.sendall(request)
    response = sock.recv(4)
    if len(response) != 4 or response[1] != 0:
        raise Exception("CONNECT 失败")
    atyp = response[3]
    if atyp == 1:
        sock.recv(4)
    elif atyp == 3:
        length = sock.recv(1)[0]
        sock.recv(length)
    elif atyp == 4:
        sock.recv(16)
    sock.recv(2)
    return True
def test_tcp(proxy):
    """检测 SOCKS5 TCP 转发能力"""
    try:
        host, port = parse_proxy(proxy)
        sock = socket.create_connection(
            (host, port),
            timeout=TIMEOUT
        )
        socks5_connect(
            sock,
            "api.ipify.org",
            443
        )
        # 这里只验证 TCP 隧道建立，不进行 HTTPS 请求
        sock.close()
        return True
    except Exception:
        return False
def test_udp(proxy):
    """检测 SOCKS5 UDP ASSOCIATE 和 UDP DNS 转发"""
    tcp = None
    udp = None
    try:
        host, port = parse_proxy(proxy)
        tcp = socket.create_connection(
            (host, port),
            timeout=TIMEOUT
        )
        tcp.settimeout(TIMEOUT)
        # SOCKS5 无认证握手
        tcp.sendall(b"\x05\x01\x00")
        if tcp.recv(2) != b"\x05\x00":
            return False
        # UDP ASSOCIATE
        request = b"\x05\x03\x00\x01\x00\x00\x00\x00\x00\x00"
        tcp.sendall(request)
        response = tcp.recv(4)
        if len(response) != 4 or response[1] != 0:
            return False
        atyp = response[3]
        if atyp == 1:
            relay_host = socket.inet_ntoa(tcp.recv(4))
        elif atyp == 4:
            relay_host = socket.inet_ntop(
                socket.AF_INET6,
                tcp.recv(16)
            )
        elif atyp == 3:
            length = tcp.recv(1)[0]
            relay_host = tcp.recv(length).decode()
        else:
            return False
        relay_port = struct.unpack("!H", tcp.recv(2))[0]
        # 部分代理返回 0.0.0.0，需要使用 SOCKS5 服务器地址
        if relay_host in ("0.0.0.0", "::"):
            relay_host = host
        family = socket.AF_INET6 if ":" in relay_host else socket.AF_INET
        udp = socket.socket(family, socket.SOCK_DGRAM)
        udp.settimeout(TIMEOUT)
        # 构造 DNS 查询包
        transaction_id = random.randint(0, 65535)
        dns_header = struct.pack(
            "!HHHHHH",
            transaction_id,
            0x0100,
            1,
            0,
            0,
            0
        )
        domain = b"\x07example\x03com\x00"
        dns_question = (
            domain
            + struct.pack("!HH", 1, 1)
        )
        dns_packet = dns_header + dns_question
        # SOCKS5 UDP 封装
        udp_packet = (
            b"\x00\x00"
            + b"\x00"
            + b"\x01"
            + socket.inet_aton("8.8.8.8")
            + struct.pack("!H", 53)
            + dns_packet
        )
        udp.sendto(
            udp_packet,
            (relay_host, relay_port)
        )
        response, _ = udp.recvfrom(4096)
        # 验证 UDP 响应包
        if len(response) < 10:
            return False
        if response[0:3] != b"\x00\x00\x00":
            return False
        # 跳过 SOCKS5 UDP 地址头
        atyp = response[3]
        if atyp == 1:
            offset = 10
        elif atyp == 4:
            offset = 22
        elif atyp == 3:
            offset = 7 + response[4]
        else:
            return False
        dns_response = response[offset:]
        if len(dns_response) < 12:
            return False
        received_id = struct.unpack("!H", dns_response[:2])[0]
        flags = struct.unpack("!H", dns_response[2:4])[0]
        if received_id != transaction_id:
            return False
        if not (flags & 0x8000):
            return False
        return True
    except Exception:
        return False
    finally:
        if udp:
            udp.close()
        if tcp:
            tcp.close()
def get_exit_ip(proxy):
    """通过 SOCKS5 查询 TCP 出口 IP"""
    sock = None
    try:
        host, port = parse_proxy(proxy)
        sock = socket.create_connection(
            (host, port),
            timeout=TIMEOUT
        )
        sock.settimeout(TIMEOUT)
        socks5_connect(
            sock,
            "api.ipify.org",
            80
        )
        request = (
            "GET / HTTP/1.1\r\n"
            "Host: api.ipify.org\r\n"
            "Connection: close\r\n"
            "\r\n"
        )
        sock.sendall(request.encode())
        response = b""
        while len(response) < 4096:
            chunk = sock.recv(4096)
            if not chunk:
                break
            response += chunk
        body = response.split(b"\r\n\r\n", 1)[-1]
        return body.decode().strip()
    except Exception:
        return "获取失败"
    finally:
        if sock:
            sock.close()
def check_proxy(proxy):
    """检测单个代理"""
    result = {
        "proxy": proxy,
        "tcp": False,
        "udp_associate_dns": False,
        "tcp_exit_ip": None,
        "status": "不可用"
    }
    start = time.time()
    result["tcp"] = test_tcp(proxy)
    if result["tcp"]:
        result["tcp_exit_ip"] = get_exit_ip(proxy)
        result["udp_associate_dns"] = test_udp(proxy)
    if result["tcp"] and result["udp_associate_dns"]:
        result["status"] = "符合初步筛选条件"
    result["delay"] = round(
        (time.time() - start) * 1000,
        2
    )
    return result
def main():
    print("\n========== SOCKS5 检测工具 ==========\n")
    proxies = get_proxies()
    if not proxies:
        print("[!] 没有获取到代理")
        return
    results = []
    print("\n[*] 开始并发检测...\n")
    with concurrent.futures.ThreadPoolExecutor(
        max_workers=WORKERS
    ) as executor:
        futures = {
            executor.submit(check_proxy, proxy): proxy
            for proxy in proxies
        }
        for future in concurrent.futures.as_completed(futures):
            try:
                result = future.result()
                results.append(result)
                print(
                    "{:<22} TCP:{:<4} UDP:{:<4} "
                    "出口:{:<18} 延迟:{}ms".format(
                        result["proxy"],
                        "正常" if result["tcp"] else "失败",
                        "正常" if result["udp_associate_dns"] else "失败",
                        result["tcp_exit_ip"] or "-",
                        result["delay"]
                    )
                )
            except Exception as e:
                print("[!] 检测异常:", e)
    # 保存结果
    with open(
        "socks5_results.json",
        "w",
        encoding="utf-8"
    ) as f:
        json.dump(
            results,
            f,
            ensure_ascii=False,
            indent=4
        )
    valid = [
        x for x in results
        if x["tcp"] and x["udp_associate_dns"]
    ]
    print("\n========== 检测完成 ==========")
    print("代理总数：{}".format(len(results)))
    print("TCP 可用：{}".format(
        sum(1 for x in results if x["tcp"])
    ))
    print("UDP DNS 可用：{}".format(
        sum(1 for x in results if x["udp_associate_dns"])
    ))
    print("符合初步筛选条件：{}".format(len(valid)))
    print("\n结果保存：socks5_results.json")
if __name__ == "__main__":
    main()