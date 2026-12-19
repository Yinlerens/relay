<#
.SYNOPSIS
  Relay 专属《白银之城》国服/国际服 破幕记录一键抓取与自动同步工具
  - 仅针对官方抽卡域名（*gacha.happyelement.com.cn / *gacha.silverpalacegame.com 等）建立单域名 PAC 临时本机代理
  - 自动保留现有系统代理（如 Clash 127.0.0.1:7897），其他所有网络流量完全不受影响
  - 仅在内存中截获短效 GACHA_ACCESS_TOKEN，自动翻页拉取全量记录
  - 结束/报错/Ctrl+C 时强制删除一次性临时 CA/叶证书并还原系统代理设置
  - 抓完自动写入本地 JSON 备份，并同步推送至本机电脑节点（18661）与 Relay 云端主服
#>
param(
    [int]$TimeoutSec = 180,
    [int]$TargetPools = 4,
    [string]$LocalNodeUrl = "http://127.0.0.1:18661",
    [string]$LocalNodeToken = "",
    [string]$SshHost = "",
    [string]$RelayUrl = "",
    [string]$RelayToken = "",
    [string]$LogDir = "",
    [switch]$SkipLocalSync,
    [switch]$SkipCloudSync,
    [switch]$VerboseCapture,
    [switch]$CleanupOnly,
    [switch]$CheckOnly
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
try {
    [Console]::OutputEncoding = $Utf8NoBom
    $OutputEncoding = $Utf8NoBom
} catch {}

try {
    Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue
} catch {}

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13
} catch {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
}

$ProxyCs = @"
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using Microsoft.Win32;

public sealed class RelaySilverCaptureItem {
    public string PoolId;
    public string RoleId;
    public string Origin;
    public string ListPath;
    public string Token;
}

public sealed class RelaySilverGachaProxy : IDisposable {
    [DllImport("wininet.dll", SetLastError = true)]
    private static extern bool InternetSetOption(IntPtr hInternet, int dwOption, IntPtr lpBuffer, int dwBufferLength);

    private delegate bool ConsoleCtrlDelegate(int ctrlType);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetConsoleCtrlHandler(ConsoleCtrlDelegate handler, bool add);

    private static int _cleanupDone = 0;
    private static string _origAutoConfig = null;
    private static string _pacBackupPath = null;
    private static bool _cleanupOnlySafeMode = false;
    private static string[] _cleanupThumbprints = new string[0];
    private static RelaySilverGachaProxy _activeInstance = null;
    private static ConsoleCtrlDelegate _ctrlHandler = null;
    private static bool _handlerRegistered = false;
    public static int LastCleanupRemainingCerts { get; private set; }

    private static readonly Regex ReLoopbackPac = new Regex(@"^http://127\.0\.0\.1:\d+/proxy\.pac$", RegexOptions.Compiled | RegexOptions.IgnoreCase);
    private static readonly Regex ReValidHostPort = new Regex(@"^[a-zA-Z0-9.\[\]:-]+$", RegexOptions.Compiled);

    public static void RefreshWinInet() {
        InternetSetOption(IntPtr.Zero, 39, IntPtr.Zero, 0);
        InternetSetOption(IntPtr.Zero, 37, IntPtr.Zero, 0);
    }

    public static void RegisterEmergencyCleanup(
        string origAutoConfig,
        string[] thumbprints,
        RelaySilverGachaProxy proxyInstance,
        string pacBackupPath = null,
        bool cleanupOnlySafeMode = false) {
        _origAutoConfig = origAutoConfig;
        _pacBackupPath = pacBackupPath;
        _cleanupOnlySafeMode = cleanupOnlySafeMode;
        _cleanupThumbprints = thumbprints ?? new string[0];
        _activeInstance = proxyInstance;
        Interlocked.Exchange(ref _cleanupDone, 0);

        if (!_handlerRegistered) {
            _handlerRegistered = true;
            _ctrlHandler = new ConsoleCtrlDelegate((ctrlType) => {
                RunCleanupOnce();
                return false;
            });
            try { SetConsoleCtrlHandler(_ctrlHandler, true); } catch {}
            AppDomain.CurrentDomain.ProcessExit += (s, e) => RunCleanupOnce();
        }
    }

    public static void SetActiveProxy(RelaySilverGachaProxy proxyInstance) {
        _activeInstance = proxyInstance;
    }

    public static void SetCleanupThumbprints(string[] thumbprints) {
        _cleanupThumbprints = thumbprints ?? new string[0];
    }

    private static bool IsTempCertMatch(X509Certificate2 c) {
        if (c == null) return false;
        if (_cleanupThumbprints != null) {
            foreach (var tp in _cleanupThumbprints) {
                if (!string.IsNullOrEmpty(tp) && string.Equals(c.Thumbprint, tp, StringComparison.OrdinalIgnoreCase)) {
                    return true;
                }
            }
        }
        return (c.Subject != null && c.Subject.IndexOf("Relay Silver Palace Temp", StringComparison.OrdinalIgnoreCase) >= 0) ||
               (c.Issuer != null && c.Issuer.IndexOf("Relay Silver Palace Temp", StringComparison.OrdinalIgnoreCase) >= 0);
    }

    public static int CleanupAllStaleCerts() {
        // Delete private keys in "My" FIRST (no modal prompt), then trusted cert in "Root" SECOND
        foreach (string storeName in new[] { "My", "Root" }) {
            try {
                using (var st = new X509Store(storeName, StoreLocation.CurrentUser)) {
                    st.Open(OpenFlags.ReadWrite);
                    var toRemove = new List<X509Certificate2>();
                    foreach (var c in st.Certificates) {
                        if (IsTempCertMatch(c)) {
                            toRemove.Add(c);
                        }
                    }
                    foreach (var c in toRemove) {
                        try { st.Remove(c); } catch {}
                    }
                    st.Close();
                }
            } catch {}
        }

        int remaining = 0;
        foreach (string storeName in new[] { "My", "Root" }) {
            try {
                using (var st = new X509Store(storeName, StoreLocation.CurrentUser)) {
                    st.Open(OpenFlags.ReadOnly);
                    foreach (var c in st.Certificates) {
                        if (IsTempCertMatch(c)) {
                            remaining++;
                        }
                    }
                    st.Close();
                }
            } catch {}
        }
        LastCleanupRemainingCerts = remaining;
        return remaining;
    }

    public static bool RunCleanupOnce() {
        if (Interlocked.Exchange(ref _cleanupDone, 1) != 0) return false;
        try {
            if (_activeInstance != null) {
                try { _activeInstance.Dispose(); } catch {}
                _activeInstance = null;
            }
        } catch {}

        try {
            bool touchedPac = false;
            using (var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Internet Settings", true)) {
                if (key != null) {
                    string currentAutoConfig = key.GetValue("AutoConfigURL") as string;
                    bool isOwnPac = !string.IsNullOrEmpty(currentAutoConfig) && ReLoopbackPac.IsMatch(currentAutoConfig.Trim());
                    bool shouldRestore = _cleanupOnlySafeMode
                        ? isOwnPac
                        : (isOwnPac || string.IsNullOrEmpty(currentAutoConfig));

                    if (shouldRestore) {
                        if (string.IsNullOrEmpty(_origAutoConfig)) {
                            try { key.DeleteValue("AutoConfigURL", false); } catch {}
                        } else {
                            key.SetValue("AutoConfigURL", _origAutoConfig, RegistryValueKind.String);
                        }
                        touchedPac = true;
                    }
                }
            }
            if (touchedPac) {
                RefreshWinInet();
            }
            if (!string.IsNullOrEmpty(_pacBackupPath) && File.Exists(_pacBackupPath)) {
                try { File.Delete(_pacBackupPath); } catch {}
            }
        } catch {}

        CleanupAllStaleCerts();
        return true;
    }

    private readonly TcpListener _listener;
    private readonly X509Certificate2 _leafCert;
    private readonly byte[] _pacBytes;
    private volatile bool _running = true;
    private Thread _acceptThread;

    public int Port { get; private set; }
    public ConcurrentQueue<RelaySilverCaptureItem> Captured = new ConcurrentQueue<RelaySilverCaptureItem>();
    public ConcurrentQueue<string> DebugLogs = new ConcurrentQueue<string>();

    private readonly object _metaLock = new object();
    private string _lastPoolId = "";
    private string _lastRoleId = "";
    private string _lastListPath = "/server/index.php/gacha/get_list";

    private static readonly Regex RePool = new Regex(@"(?:^|[?&])pool_id=(\d+)", RegexOptions.Compiled | RegexOptions.IgnoreCase);
    private static readonly Regex ReRole = new Regex(@"(?:^|[?&])role_id=([^&\s\r\n]+)", RegexOptions.Compiled | RegexOptions.IgnoreCase);
    private static readonly Regex ReUser = new Regex(@"(?:^|[?&])user_id=([^&\s\r\n]+)", RegexOptions.Compiled | RegexOptions.IgnoreCase);
    private static readonly Regex ReTok = new Regex(@"window\.GACHA_ACCESS_TOKEN\s*=\s*[""']([^""']+)[""']", RegexOptions.Compiled);
    private static readonly Regex ReList = new Regex(@"window\.GACHA_LIST_URL\s*=\s*[""']([^""']+)[""']", RegexOptions.Compiled);
    private static readonly Regex ReAuth = new Regex(@"^Authorization:\s*Bearer\s+([^\r\n]+)", RegexOptions.Compiled | RegexOptions.IgnoreCase | RegexOptions.Multiline);
    private static readonly Regex ReReferer = new Regex(@"^Referer:\s*([^\r\n]+)", RegexOptions.Compiled | RegexOptions.IgnoreCase | RegexOptions.Multiline);
    private static readonly Regex ReContentLen = new Regex(@"^Content-Length:\s*(\d+)", RegexOptions.Compiled | RegexOptions.IgnoreCase | RegexOptions.Multiline);

    public static string BuildFallbackPacDirective(string fallbackProxy) {
        if (string.IsNullOrWhiteSpace(fallbackProxy)) return "DIRECT";
        string cleaned = fallbackProxy
            .Replace("\r", "")
            .Replace("\n", "")
            .Replace("\u2028", "")
            .Replace("\u2029", "")
            .Replace("\\", "")
            .Replace("\"", "")
            .Replace("'", "")
            .Trim();
        if (string.IsNullOrEmpty(cleaned)) return "DIRECT";

        // Handle Windows per-protocol ProxyServer format: "http=127.0.0.1:7890;https=127.0.0.1:7890;socks=127.0.0.1:7891"
        if (cleaned.IndexOf('=') >= 0) {
            string httpVal = null;
            string httpsVal = null;
            string socksVal = null;
            foreach (string rawPart in cleaned.Split(';')) {
                string part = rawPart.Trim();
                int eq = part.IndexOf('=');
                if (eq <= 0) continue;
                string proto = part.Substring(0, eq).Trim().ToLowerInvariant();
                string target = part.Substring(eq + 1).Trim();
                if (target.StartsWith("http://", StringComparison.OrdinalIgnoreCase)) target = target.Substring(7);
                else if (target.StartsWith("https://", StringComparison.OrdinalIgnoreCase)) target = target.Substring(8);
                else if (target.StartsWith("socks5://", StringComparison.OrdinalIgnoreCase)) target = target.Substring(9);
                else if (target.StartsWith("socks://", StringComparison.OrdinalIgnoreCase)) target = target.Substring(8);
                target = target.TrimEnd('/');
                if (!ReValidHostPort.IsMatch(target)) continue;
                if (proto == "https") httpsVal = target;
                else if (proto == "http") httpVal = target;
                else if (proto == "socks" || proto == "socks5") socksVal = target;
            }
            string chosenHttp = !string.IsNullOrEmpty(httpsVal) ? httpsVal : httpVal;
            if (!string.IsNullOrEmpty(chosenHttp)) {
                return "PROXY " + chosenHttp + "; DIRECT";
            }
            if (!string.IsNullOrEmpty(socksVal)) {
                return "SOCKS5 " + socksVal + "; SOCKS " + socksVal + "; DIRECT";
            }
            return "DIRECT";
        }

        string single = cleaned;
        if (single.StartsWith("http://", StringComparison.OrdinalIgnoreCase)) single = single.Substring(7);
        else if (single.StartsWith("https://", StringComparison.OrdinalIgnoreCase)) single = single.Substring(8);
        single = single.TrimEnd('/');
        if (!ReValidHostPort.IsMatch(single)) return "DIRECT";
        return "PROXY " + single + "; DIRECT";
    }

    public RelaySilverGachaProxy(X509Certificate2 leafCert, string fallbackProxy) {
        _leafCert = leafCert;
        _listener = new TcpListener(IPAddress.Loopback, 0);
        _listener.Start();
        Port = ((IPEndPoint)_listener.LocalEndpoint).Port;

        string fallbackReturn = BuildFallbackPacDirective(fallbackProxy);

        string pac =
            "function FindProxyForURL(url, host) {\n" +
            "  var h = (host || '').toLowerCase();\n" +
            "  if (shExpMatch(h, '*gacha.happyelement.com.cn') || shExpMatch(h, '*gacha.happyelement.com') || shExpMatch(h, '*gacha.silverpalacegame.com') || shExpMatch(h, '*gacha.elementagames.com') || shExpMatch(h, '*gacha.leyuansu.com')) {\n" +
            "    return 'PROXY 127.0.0.1:" + Port + "';\n" +
            "  }\n" +
            "  if (isPlainHostName(h) || h === 'localhost' || shExpMatch(h, '127.*') || shExpMatch(h, '192.168.*') || shExpMatch(h, '10.*')) {\n" +
            "    return 'DIRECT';\n" +
            "  }\n" +
            "  return '" + fallbackReturn + "';\n" +
            "}\n";
        _pacBytes = Encoding.UTF8.GetBytes(pac);
    }

    public void Start() {
        _acceptThread = new Thread(AcceptLoop) { IsBackground = true };
        _acceptThread.Start();
    }

    public void Dispose() {
        _running = false;
        try { _listener.Stop(); } catch {}
    }

    public static bool IsTargetGachaHost(string host) {
        if (string.IsNullOrEmpty(host)) return false;
        string h = host.Trim().ToLowerInvariant();
        return h.EndsWith("gacha.happyelement.com.cn") ||
               h.EndsWith("gacha.happyelement.com") ||
               h.EndsWith("gacha.silverpalacegame.com") ||
               h.EndsWith("gacha.elementagames.com") ||
               h.EndsWith("gacha.leyuansu.com");
    }

    private void AcceptLoop() {
        while (_running) {
            try {
                TcpClient client = _listener.AcceptTcpClient();
                Thread t = new Thread(() => HandleClient(client)) { IsBackground = true };
                t.Start();
            } catch {
                if (!_running) break;
            }
        }
    }

    private static int FindHeaderEnd(byte[] data, int len) {
        for (int i = 0; i <= len - 4; i++) {
            if (data[i] == 13 && data[i + 1] == 10 && data[i + 2] == 13 && data[i + 3] == 10)
                return i;
        }
        return -1;
    }

    private static byte[] ReadHeadersBlock(Stream s, out byte[] leftover) {
        leftover = new byte[0];
        using (var ms = new MemoryStream()) {
            byte[] buf = new byte[4096];
            while (ms.Length < 65536) {
                int n = s.Read(buf, 0, buf.Length);
                if (n <= 0) return ms.Length > 0 ? ms.ToArray() : null;
                ms.Write(buf, 0, n);
                byte[] cur = ms.ToArray();
                int idx = FindHeaderEnd(cur, cur.Length);
                if (idx >= 0) {
                    int hdrLen = idx + 4;
                    byte[] hdr = new byte[hdrLen];
                    Buffer.BlockCopy(cur, 0, hdr, 0, hdrLen);
                    int rem = cur.Length - hdrLen;
                    if (rem > 0) {
                        leftover = new byte[rem];
                        Buffer.BlockCopy(cur, hdrLen, leftover, 0, rem);
                    }
                    return hdr;
                }
            }
            return ms.ToArray();
        }
    }

    private static byte[] Dechunk(byte[] input) {
        try {
            using (var output = new MemoryStream()) {
                int pos = 0;
                int len = input.Length;
                while (pos < len) {
                    int crlf = -1;
                    for (int i = pos; i <= len - 2; i++) {
                        if (input[i] == 13 && input[i + 1] == 10) { crlf = i; break; }
                    }
                    if (crlf < 0) return input;
                    string sizeLine = Encoding.ASCII.GetString(input, pos, crlf - pos).Trim();
                    int semi = sizeLine.IndexOf(';');
                    if (semi >= 0) sizeLine = sizeLine.Substring(0, semi).Trim();
                    int chunkSize;
                    if (!int.TryParse(sizeLine, System.Globalization.NumberStyles.HexNumber, System.Globalization.CultureInfo.InvariantCulture, out chunkSize)) {
                        return input;
                    }
                    pos = crlf + 2;
                    if (chunkSize == 0) break;
                    if (pos + chunkSize > len) {
                        output.Write(input, pos, len - pos);
                        break;
                    }
                    output.Write(input, pos, chunkSize);
                    pos += chunkSize + 2; // skip trailing CRLF
                }
                return output.ToArray();
            }
        } catch {
            return input;
        }
    }

    private static void RelayRaw(Stream a, Stream b) {
        Thread t1 = new Thread(() => {
            try { a.CopyTo(b); } catch {}
        }) { IsBackground = true };
        t1.Start();
        try { b.CopyTo(a); } catch {}
        try { t1.Join(2000); } catch {}
    }

    private void ExtractAndUpdateMeta(string text, ref string localPoolId, ref string localRoleId) {
        if (string.IsNullOrEmpty(text)) return;
        var mp = RePool.Match(text);
        var mr = ReRole.Match(text);
        var mu = ReUser.Match(text);
        if (mp.Success) localPoolId = mp.Groups[1].Value;
        if (mr.Success) {
            localRoleId = Uri.UnescapeDataString(mr.Groups[1].Value);
        } else if (mu.Success && string.IsNullOrEmpty(localRoleId)) {
            localRoleId = Uri.UnescapeDataString(mu.Groups[1].Value);
        }
        if (!mp.Success && !mr.Success && !mu.Success) return;
        lock (_metaLock) {
            if (mp.Success) _lastPoolId = mp.Groups[1].Value;
            if (mr.Success) {
                _lastRoleId = Uri.UnescapeDataString(mr.Groups[1].Value);
            } else if (mu.Success && string.IsNullOrEmpty(_lastRoleId)) {
                _lastRoleId = Uri.UnescapeDataString(mu.Groups[1].Value);
            }
        }
    }

    private void HandleClient(TcpClient client) {
        using (client) {
            try {
                client.ReceiveTimeout = 20000;
                client.SendTimeout = 20000;
                NetworkStream ns = client.GetStream();
                byte[] leftover;
                byte[] hdrBytes = ReadHeadersBlock(ns, out leftover);
                if (hdrBytes == null) return;

                string hdrText = Encoding.ASCII.GetString(hdrBytes);
                string firstLine = hdrText.Split(new[] { "\r\n" }, StringSplitOptions.None)[0];

                if (firstLine.StartsWith("GET /proxy.pac")) {
                    string resp =
                        "HTTP/1.1 200 OK\r\n" +
                        "Content-Type: application/x-ns-proxy-autoconfig\r\n" +
                        "Content-Length: " + _pacBytes.Length + "\r\n" +
                        "Cache-Control: no-cache\r\n" +
                        "Connection: close\r\n\r\n";
                    byte[] rb = Encoding.ASCII.GetBytes(resp);
                    ns.Write(rb, 0, rb.Length);
                    ns.Write(_pacBytes, 0, _pacBytes.Length);
                    ns.Flush();
                    return;
                }

                if (!firstLine.StartsWith("CONNECT ")) {
                    byte[] nf = Encoding.ASCII.GetBytes("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n");
                    ns.Write(nf, 0, nf.Length);
                    return;
                }

                string[] parts = firstLine.Split(' ');
                if (parts.Length < 2) return;
                string hostPort = parts[1];
                string host = hostPort;
                int port = 443;
                int colon = hostPort.LastIndexOf(':');
                if (colon > 0) {
                    host = hostPort.Substring(0, colon);
                    int.TryParse(hostPort.Substring(colon + 1), out port);
                }

                byte[] ok = Encoding.ASCII.GetBytes("HTTP/1.1 200 Connection Established\r\n\r\n");
                ns.Write(ok, 0, ok.Length);
                ns.Flush();

                // Defense-in-depth: strictly only MITM official gacha hosts
                if (!IsTargetGachaHost(host)) {
                    using (var up = new TcpClient(host, port)) {
                        RelayRaw(ns, up.GetStream());
                    }
                    return;
                }

                HandleGachaMitm(ns, host, port);
            } catch (Exception ex) {
                DebugLogs.Enqueue("CONN ERR: " + ex.Message);
            }
        }
    }

    private void HandleGachaMitm(NetworkStream clientNet, string host, int port) {
        using (var clientSsl = new SslStream(clientNet, false)) {
            SslProtocols serverProtos = SslProtocols.Tls12;
            try {
                serverProtos = SslProtocols.Tls12 | (SslProtocols)12288; // Tls13 when supported
            } catch {}
            try {
                clientSsl.AuthenticateAsServer(_leafCert, false, serverProtos, false);
            } catch {
                clientSsl.AuthenticateAsServer(_leafCert, false, SslProtocols.Tls12, false);
            }

            byte[] reqLeftover;
            byte[] reqHdrBytes = ReadHeadersBlock(clientSsl, out reqLeftover);
            if (reqHdrBytes == null) return;

            string reqHdr = Encoding.ASCII.GetString(reqHdrBytes);
            string[] lines = reqHdr.Split(new[] { "\r\n" }, StringSplitOptions.None);
            if (lines.Length == 0) return;

            string[] rlParts = lines[0].Split(' ');
            if (rlParts.Length < 3) return;
            string reqPath = rlParts[1];
            string origin = "https://" + host;
            DebugLogs.Enqueue("REQ " + rlParts[0] + " " + host + (reqPath.Length > 100 ? reqPath.Substring(0, 100) + "..." : reqPath));

            // 1. Capture pool_id and role_id into per-request locals first (prevents concurrent pool cross-attribution)
            string localPoolId = "";
            string localRoleId = "";
            var mRef = ReReferer.Match(reqHdr);
            if (mRef.Success) ExtractAndUpdateMeta(mRef.Groups[1].Value, ref localPoolId, ref localRoleId);
            ExtractAndUpdateMeta(reqPath, ref localPoolId, ref localRoleId);

            // 2. Capture Authorization: Bearer <token> directly from /gacha/get_list request header
            if (reqPath.IndexOf("/gacha/get_list", StringComparison.OrdinalIgnoreCase) >= 0) {
                var ma = ReAuth.Match(reqHdr);
                if (ma.Success) {
                    string tok = ma.Groups[1].Value.Trim();
                    string pid, rid, lp;
                    lock (_metaLock) {
                        pid = !string.IsNullOrEmpty(localPoolId) ? localPoolId : _lastPoolId;
                        rid = !string.IsNullOrEmpty(localRoleId) ? localRoleId : _lastRoleId;
                        lp = _lastListPath;
                    }
                    int qIdx = reqPath.IndexOf('?');
                    if (qIdx > 0) lp = reqPath.Substring(0, qIdx);
                    if (!string.IsNullOrEmpty(tok)) {
                        Captured.Enqueue(new RelaySilverCaptureItem {
                            PoolId = pid,
                            RoleId = rid,
                            Origin = origin,
                            ListPath = lp,
                            Token = tok
                        });
                    }
                }
            }

            bool inspectHtml =
                reqPath.IndexOf("/gacha/redirect", StringComparison.OrdinalIgnoreCase) >= 0 ||
                reqPath.IndexOf("/gacha", StringComparison.OrdinalIgnoreCase) >= 0;

            int reqContentLen = 0;
            var mCl = ReContentLen.Match(reqHdr);
            if (mCl.Success) int.TryParse(mCl.Groups[1].Value, out reqContentLen);

            var sb = new StringBuilder();
            sb.Append(lines[0]).Append("\r\n");
            for (int i = 1; i < lines.Length; i++) {
                string line = lines[i];
                if (string.IsNullOrEmpty(line)) continue;
                if (line.StartsWith("Connection:", StringComparison.OrdinalIgnoreCase)) continue;
                if (line.StartsWith("Proxy-Connection:", StringComparison.OrdinalIgnoreCase)) continue;
                if (inspectHtml && line.StartsWith("Accept-Encoding:", StringComparison.OrdinalIgnoreCase)) continue;
                sb.Append(line).Append("\r\n");
            }
            if (inspectHtml) sb.Append("Accept-Encoding: identity\r\n");
            sb.Append("Connection: close\r\n\r\n");
            byte[] forwardHdr = Encoding.ASCII.GetBytes(sb.ToString());

            using (var upTcp = new TcpClient(host, port))
            using (var upSsl = new SslStream(upTcp.GetStream(), false)) {
                upTcp.ReceiveTimeout = 20000;
                upTcp.SendTimeout = 20000;
                upSsl.AuthenticateAsClient(host);
                upSsl.Write(forwardHdr, 0, forwardHdr.Length);
                if (reqLeftover.Length > 0) upSsl.Write(reqLeftover, 0, reqLeftover.Length);

                int remainingBody = reqContentLen - reqLeftover.Length;
                if (remainingBody > 0) {
                    byte[] bodyBuf = new byte[Math.Min(remainingBody, 8192)];
                    while (remainingBody > 0) {
                        int got = clientSsl.Read(bodyBuf, 0, Math.Min(bodyBuf.Length, remainingBody));
                        if (got <= 0) break;
                        upSsl.Write(bodyBuf, 0, got);
                        remainingBody -= got;
                    }
                }
                upSsl.Flush();

                using (var respBuf = new MemoryStream()) {
                    byte[] chunk = new byte[8192];
                    int n;
                    while ((n = upSsl.Read(chunk, 0, chunk.Length)) > 0) {
                        clientSsl.Write(chunk, 0, n);
                        clientSsl.Flush();
                        if (inspectHtml && respBuf.Length < 512 * 1024) {
                            respBuf.Write(chunk, 0, n);
                        }
                    }

                    if (inspectHtml && respBuf.Length > 0) {
                        byte[] rawResp = respBuf.ToArray();
                        int hdrEnd = FindHeaderEnd(rawResp, rawResp.Length);
                        if (hdrEnd > 0) {
                            string respHdr = Encoding.ASCII.GetString(rawResp, 0, hdrEnd);
                            byte[] bodyBytes = new byte[rawResp.Length - (hdrEnd + 4)];
                            Buffer.BlockCopy(rawResp, hdrEnd + 4, bodyBytes, 0, bodyBytes.Length);
                            if (respHdr.IndexOf("Transfer-Encoding: chunked", StringComparison.OrdinalIgnoreCase) >= 0) {
                                bodyBytes = Dechunk(bodyBytes);
                            }
                            if (respHdr.IndexOf("Content-Encoding: gzip", StringComparison.OrdinalIgnoreCase) >= 0) {
                                try {
                                    using (var gz = new GZipStream(new MemoryStream(bodyBytes), CompressionMode.Decompress))
                                    using (var outMs = new MemoryStream()) {
                                        gz.CopyTo(outMs);
                                        bodyBytes = outMs.ToArray();
                                    }
                                } catch {}
                            }
                            string html = Encoding.UTF8.GetString(bodyBytes);
                            var mTok = ReTok.Match(html);
                            if (mTok.Success) {
                                string tok = mTok.Groups[1].Value.Trim();
                                var mList = ReList.Match(html);
                                string listPath = mList.Success ? mList.Groups[1].Value.Trim() : "/server/index.php/gacha/get_list";
                                string pid, rid;
                                lock (_metaLock) {
                                    _lastListPath = listPath;
                                    pid = !string.IsNullOrEmpty(localPoolId) ? localPoolId : _lastPoolId;
                                    rid = !string.IsNullOrEmpty(localRoleId) ? localRoleId : _lastRoleId;
                                }
                                if (!string.IsNullOrEmpty(tok)) {
                                    Captured.Enqueue(new RelaySilverCaptureItem {
                                        PoolId = pid,
                                        RoleId = rid,
                                        Origin = origin,
                                        ListPath = listPath,
                                        Token = tok
                                    });
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
"@

Add-Type -TypeDefinition $ProxyCs -Language CSharp

if ($CheckOnly) {
    Write-Host "[OK] RelaySilverGachaProxy C# type compiled cleanly." -ForegroundColor Green
    exit 0
}

$LocalRelayDir = Join-Path $env:USERPROFILE ".relay-local"
$PacBackupPath = Join-Path $LocalRelayDir "silver-pac-backup.json"

function Read-SavedOrigAutoConfig {
    if (Test-Path $PacBackupPath) {
        try {
            $b = Get-Content $PacBackupPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($b -and $null -ne $b.origAutoConfig) {
                return [string]$b.origAutoConfig
            }
        } catch {}
    }
    return $null
}

if ($CleanupOnly) {
    $savedOrig = Read-SavedOrigAutoConfig
    [RelaySilverGachaProxy]::RegisterEmergencyCleanup($savedOrig, @(), $null, $PacBackupPath, $true)
    [void][RelaySilverGachaProxy]::RunCleanupOnce()
    $rem = [RelaySilverGachaProxy]::LastCleanupRemainingCerts
    if ($rem -eq 0) {
        Write-Host "[OK] 已清理所有临时 PAC 配置与 Relay 临时证书（未修改非本工具的原有 PAC）。" -ForegroundColor Green
        exit 0
    } else {
        Write-Host "[警告] 仍有 $rem 个 Relay 临时证书未能自动移除（可能取消了系统根证书删除弹窗），请重试 -CleanupOnly 或在 certmgr.msc 手动删除 'Relay Silver Palace Temp CA'。" -ForegroundColor Red
        exit 1
    }
}

$PoolNames = @{
    2001 = "限时剧目"
    3001 = "限时独白"
    1001 = "固定剧目"
    1002 = "固定独白"
    4001 = "首演剧目"
}

$PoolIdByName = @{
    "限时剧目" = 2001
    "限时独白" = 3001
    "固定剧目" = 1001
    "固定独白" = 1002
    "首演剧目" = 4001
}

# Load optional local defaults from ~/.relay-local/silver-sync.json (keeps personal SSH/URL outside git)
$SyncConfigPath = Join-Path $LocalRelayDir "silver-sync.json"
if (Test-Path $SyncConfigPath) {
    try {
        $cfg = Get-Content $SyncConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $SshHost -and $cfg.sshHost) { $SshHost = [string]$cfg.sshHost }
        if (-not $RelayUrl -and $cfg.relayUrl) { $RelayUrl = [string]$cfg.relayUrl }
        if (-not $RelayToken -and $cfg.relayToken) { $RelayToken = [string]$cfg.relayToken }
        if (-not $PSBoundParameters.ContainsKey("LocalNodeUrl") -and $cfg.localNodeUrl) { $LocalNodeUrl = [string]$cfg.localNodeUrl }
        if (-not $LocalNodeToken -and $cfg.localNodeToken) { $LocalNodeToken = [string]$cfg.localNodeToken }
    } catch {}
}

function Get-PoolName([int]$poolId, [string]$fallback) {
    if ($fallback -and $fallback.Trim()) { return $fallback.Trim() }
    if ($PoolNames.ContainsKey($poolId)) { return $PoolNames[$poolId] }
    return "卡池 $poolId"
}

function Resolve-LocalNodeToken {
    if ($LocalNodeToken) { return $LocalNodeToken }
    $startScript = Join-Path $LocalRelayDir "start-local-relay.ps1"
    if (Test-Path $startScript) {
        $raw = Get-Content $startScript -Raw -ErrorAction SilentlyContinue
        if ($raw -match '\$env:RELAY_TOKEN\s*=\s*"([^"]+)"') {
            return $Matches[1]
        }
    }
    return ""
}

function Resolve-FallbackRoleId {
    $candidates = @()
    if ($LogDir) { $candidates += $LogDir }
    if ($env:SILVER_PALACE_LOG_DIR) { $candidates += $env:SILVER_PALACE_LOG_DIR }
    $candidates += @(
        "D:\Program Files\SilverPalaceGames\Silver Palace\SilverPalace\Saved\Logs",
        "C:\Program Files\SilverPalaceGames\Silver Palace\SilverPalace\Saved\Logs"
    )
    foreach ($dir in $candidates) {
        if (-not $dir -or -not (Test-Path $dir)) { continue }
        $logFile = Join-Path $dir "cef3.log"
        if (Test-Path $logFile) {
            try {
                $tail = Get-Content $logFile -Tail 400 -ErrorAction SilentlyContinue | Out-String
                $m = [regex]::Matches($tail, '(?:[?&])role_id=([^&\s"'']+)')
                if ($m.Count -gt 0) {
                    return [Uri]::UnescapeDataString($m[$m.Count - 1].Groups[1].Value)
                }
            } catch {}
        }
    }
    return "default"
}

function Invoke-SshSilverSync([string]$hostAlias, [byte[]]$payloadBytes) {
    $cleanAlias = if ($hostAlias) { $hostAlias.Trim() } else { "" }
    if ($cleanAlias -notmatch '^[A-Za-z0-9][A-Za-z0-9._@:-]{0,127}$') {
        throw "非法的 SSH 主机别名：$hostAlias"
    }
    $singleCmd = 'set -euo pipefail; set -a; source /etc/relay/env; set +a; curl -fsS --max-time 30 -X POST -H "Authorization: Bearer ${RELAY_TOKEN}" -H "Content-Type: application/json" --data-binary @- "http://127.0.0.1:${PORT:-18660}/api/silver/sync"'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "ssh"
    $psi.Arguments = "-o ConnectTimeout=8 -o BatchMode=yes -- $cleanAlias `"$($singleCmd.Replace('"','\"'))`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $Utf8NoBom
    $psi.StandardErrorEncoding = $Utf8NoBom

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    try {
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $proc.StandardInput.BaseStream.Write($payloadBytes, 0, $payloadBytes.Length)
        $proc.StandardInput.BaseStream.Flush()
        $proc.StandardInput.Close()

        if (-not $proc.WaitForExit(35000)) {
            try { $proc.Kill() } catch {}
            throw "SSH 推送超时（35s）"
        }
        $stdout = $stdoutTask.GetAwaiter().GetResult().Trim()
        $stderr = $stderrTask.GetAwaiter().GetResult().Trim()
        if ($proc.ExitCode -ne 0) {
            throw "SSH 退出码 $($proc.ExitCode)：$stderr $stdout"
        }
        return ($stdout | ConvertFrom-Json)
    } finally {
        $proc.Dispose()
    }
}

function Fetch-PoolRecords([RelaySilverCaptureItem]$item, [string]$fallbackRoleId) {
    $poolId = 0
    if ($item.PoolId) { [void][int]::TryParse($item.PoolId, [ref]$poolId) }
    $roleId = if ($item.RoleId -and $item.RoleId.Trim()) { $item.RoleId.Trim() } else { $fallbackRoleId }
    if (-not $roleId) { $roleId = "default" }
    $baseUri = New-Object System.Uri($item.Origin)
    $listUri = New-Object System.Uri($baseUri, $item.ListPath)
    if ($listUri.Scheme -ne "https" -or -not [RelaySilverGachaProxy]::IsTargetGachaHost($listUri.Host)) {
        throw "破幕记录列表接口不在官方域名白名单内：$($listUri.AbsoluteUri)"
    }
    $listUrl = $listUri.AbsoluteUri
    $querySep = if ($listUrl.Contains("?")) { "&" } else { "?" }
    $allRows = New-Object System.Collections.Generic.List[object]

    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.UseProxy = $false
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(20)
    $client.DefaultRequestHeaders.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", $item.Token)

    try {
        $page = 1
        $totalPages = 1
        $cursor = ""
        $seenCursors = New-Object 'System.Collections.Generic.HashSet[string]'

        while ($page -le $totalPages -and $page -le 500) {
            $tMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            $reqUrl = "${listUrl}${querySep}page=${page}&cursor=$([Uri]::EscapeDataString($cursor))&t=${tMs}"
            $resp = $client.GetAsync($reqUrl).GetAwaiter().GetResult()
            try {
                $bodyText = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                if (-not $resp.IsSuccessStatusCode) {
                    throw "HTTP $([int]$resp.StatusCode)"
                }
            } finally {
                $resp.Dispose()
            }
            $json = $bodyText | ConvertFrom-Json
            if ($json.code -ne 0 -or $null -eq $json.data) {
                throw "API error: $($json.desc) $($json.message)"
            }
            if ($page -eq 1 -and $json.data.total_page) {
                $tp = [int]$json.data.total_page
                if ($tp -gt 0) { $totalPages = $tp }
            }
            $rows = if ($null -ne $json.data.log_data) { @($json.data.log_data) } else { @() }
            foreach ($r in $rows) {
                if ($null -ne $r) { $allRows.Add($r) }
            }
            if ($rows.Count -eq 0 -or $page -ge $totalPages) { break }

            $nextCursor = if ($null -ne $json.data.next_cursor) { [string]$json.data.next_cursor } else { "" }
            if ($nextCursor -and -not $seenCursors.Add($nextCursor)) { break }
            $cursor = $nextCursor
            $page += 1
        }
    } finally {
        $client.Dispose()
        $handler.Dispose()
    }

    # Infer poolId from first row's pool_type_name if redirect wasn't observed before get_list
    if ($poolId -le 0 -and $allRows.Count -gt 0) {
        $inferredName = ([string]$allRows[0].pool_type_name).Trim()
        if ($inferredName -and $PoolIdByName.ContainsKey($inferredName)) {
            $poolId = $PoolIdByName[$inferredName]
        }
    }
    if ($poolId -le 0) {
        throw "未能识别卡池 ID（请在游戏内重新点开该卡池的破幕记录页面）"
    }

    # Normalize newest-first rows into chronological seq & occurrence matching Relay server/iOS schema
    $importedAt = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    $chrono = $allRows.ToArray()
    if ($chrono.Length -gt 1) { [Array]::Reverse($chrono) }

    $seqByDate = @{}
    $occByDateItem = @{}
    $normalized = New-Object System.Collections.Generic.List[object]

    foreach ($row in $chrono) {
        $itemName = ([string]$row.item_name).Trim()
        $pulledAt = ([string]$row.date).Trim()
        if (-not $itemName -or -not $pulledAt) { continue }

        $seq = if ($seqByDate.ContainsKey($pulledAt)) { $seqByDate[$pulledAt] + 1 } else { 1 }
        $seqByDate[$pulledAt] = $seq

        $occKey = "$pulledAt`0$itemName"
        $occ = if ($occByDateItem.ContainsKey($occKey)) { $occByDateItem[$occKey] + 1 } else { 1 }
        $occByDateItem[$occKey] = $occ

        $explicitId = ""
        foreach ($cand in @($row.id, $row.record_id, $row.log_id)) {
            if ($null -ne $cand -and ([string]$cand).Trim()) {
                $explicitId = ([string]$cand).Trim()
                break
            }
        }
        $recId = if ($explicitId) { "${roleId}:${poolId}:${explicitId}" } else { "${roleId}:${poolId}:${pulledAt}:${itemName}:${occ}" }
        $lvl = 0
        try { $lvl = [Math]::Max(0, [Math]::Min(10, [int]$row.level)) } catch {}

        $normalized.Add([PSCustomObject]@{
            id           = $recId
            roleId       = $roleId
            poolId       = $poolId
            poolTypeName = Get-PoolName $poolId ([string]$row.pool_type_name)
            itemTypeName = ([string]$row.item_type_name).Trim()
            itemName     = $itemName
            level        = $lvl
            pulledAt     = $pulledAt
            seq          = $seq
            occurrence   = $occ
            importedAt   = $importedAt
        })
    }

    $resultArr = $normalized.ToArray()
    if ($resultArr.Length -gt 1) { [Array]::Reverse($resultArr) }
    $firstPoolType = if ($resultArr.Length -gt 0) { [string]$resultArr[0].poolTypeName } else { "" }
    return [PSCustomObject]@{
        poolId   = $poolId
        poolName = Get-PoolName $poolId $firstPoolType
        pulls    = $resultArr
    }
}

Write-Host ""
Write-Host "==============================================================" -ForegroundColor Cyan
Write-Host "  Relay 《白银之城》破幕记录一键抓取与云端同步工具" -ForegroundColor White
Write-Host "  单域名 PAC 代理 · 保留现有代理 · 结束自动清理临时证书" -ForegroundColor Gray
Write-Host "==============================================================" -ForegroundColor Cyan
Write-Host ""

$inetRegPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings"
$origInet = Get-ItemProperty -Path $inetRegPath -ErrorAction SilentlyContinue
$rawAutoConfig = if ($origInet.PSObject.Properties["AutoConfigURL"]) { [string]$origInet.AutoConfigURL } else { $null }
# If a previous run crashed leaving a stale loopback proxy.pac, recover original AutoConfigURL from backup file
if ($rawAutoConfig -and $rawAutoConfig -match '^http://127\.0\.0\.1:\d+/proxy\.pac$') {
    $origAutoConfig = Read-SavedOrigAutoConfig
} else {
    $origAutoConfig = $rawAutoConfig
    try {
        New-Item -ItemType Directory -Force -Path $LocalRelayDir | Out-Null
        $pacBackupJson = ([PSCustomObject]@{ origAutoConfig = $origAutoConfig }) | ConvertTo-Json -Compress
        [System.IO.File]::WriteAllText($PacBackupPath, $pacBackupJson, $Utf8NoBom)
    } catch {}
}
$origProxyEnable = if ($origInet.PSObject.Properties["ProxyEnable"]) { [int]$origInet.ProxyEnable } else { 0 }
$origProxyServer = if ($origInet.PSObject.Properties["ProxyServer"]) { [string]$origInet.ProxyServer } else { "" }
$fallbackProxy = if ($origProxyEnable -eq 1 -and $origProxyServer) { $origProxyServer } else { "" }
$fallbackRoleId = Resolve-FallbackRoleId

$tempCa = $null
$leafCert = $null
$caThumbprint = ""
$leafThumbprint = ""
$proxy = $null
$capturedPullsByPool = @{}

# Register native console close / Ctrl+C / ProcessExit emergency cleanup BEFORE modifying anything
[RelaySilverGachaProxy]::RegisterEmergencyCleanup($origAutoConfig, @(), $null, $PacBackupPath, $false)
[void][RelaySilverGachaProxy]::CleanupAllStaleCerts()

try {
    Write-Host "[1/4] 生成一次性临时 CA 与单域名证书（请在弹出的 Windows 安全窗口点「是」）..." -ForegroundColor Yellow
    $notBefore = (Get-Date).AddMinutes(-5)
    $notAfter = (Get-Date).AddHours(2)

    $tempCa = New-SelfSignedCertificate `
        -Type Custom `
        -Subject "CN=Relay Silver Palace Temp CA" `
        -CertStoreLocation "Cert:\CurrentUser\My" `
        -KeyAlgorithm RSA `
        -KeyLength 2048 `
        -KeyExportPolicy NonExportable `
        -HashAlgorithm SHA256 `
        -NotBefore $notBefore `
        -NotAfter $notAfter `
        -KeyUsage CertSign, CRLSign, DigitalSignature `
        -TextExtension @("2.5.29.19={critical}{text}CA=true")

    $caThumbprint = $tempCa.Thumbprint
    [RelaySilverGachaProxy]::SetCleanupThumbprints(@($caThumbprint))

    $leafCert = New-SelfSignedCertificate `
        -Type Custom `
        -Subject "CN=pd-release-cn-gacha.happyelement.com.cn" `
        -DnsName @(
            "pd-release-cn-gacha.happyelement.com.cn",
            "*.happyelement.com.cn",
            "*.happyelement.com",
            "*.silverpalacegame.com",
            "*.elementagames.com",
            "*.leyuansu.com"
        ) `
        -Signer $tempCa `
        -CertStoreLocation "Cert:\CurrentUser\My" `
        -KeyAlgorithm RSA `
        -KeyLength 2048 `
        -KeyExportPolicy NonExportable `
        -HashAlgorithm SHA256 `
        -NotBefore $notBefore `
        -NotAfter $notAfter `
        -KeyUsage DigitalSignature, KeyEncipherment `
        -TextExtension @("2.5.29.37={text}1.3.6.1.5.5.7.3.1", "2.5.29.19={text}CA=false")

    $leafThumbprint = $leafCert.Thumbprint
    [RelaySilverGachaProxy]::SetCleanupThumbprints(@($caThumbprint, $leafThumbprint))

    $caPubBytes = $tempCa.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert)
    # Immediately destroy the CA private key from CurrentUser\My now that the leaf cert is signed
    try {
        Remove-Item -Path "Cert:\CurrentUser\My\$caThumbprint" -DeleteKey -Force -ErrorAction SilentlyContinue
    } catch {}
    try { $tempCa.Dispose() } catch {}
    $tempCa = $null

    $caPubCert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2(,$caPubBytes)
    $rootStore = New-Object System.Security.Cryptography.X509Certificates.X509Store("Root", "CurrentUser")
    $rootStore.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
    try {
        $rootStore.Add($caPubCert)
    } finally {
        $rootStore.Close()
    }

    $proxyLabel = if ($fallbackProxy) { "现有系统代理 '$fallbackProxy' 原样保持开启，绝不影响其他软件" } else { "直连/TUN 回退" }
    Write-Host "[2/4] 启动单域名 PAC 本机代理（$proxyLabel）..." -ForegroundColor Yellow
    $proxy = New-Object RelaySilverGachaProxy($leafCert, $fallbackProxy)
    [RelaySilverGachaProxy]::SetActiveProxy($proxy)
    $proxy.Start()

    # Only set AutoConfigURL; NEVER modify ProxyEnable/ProxyServer so non-PAC apps (Antigravity/Go/Node) keep using Clash untouched!
    # Chromium/CEF3 prioritizes AutoConfigURL over static ProxyServer automatically.
    $pacUrl = "http://127.0.0.1:$($proxy.Port)/proxy.pac"
    Set-ItemProperty -Path $inetRegPath -Name "AutoConfigURL" -Value $pacUrl
    [RelaySilverGachaProxy]::RefreshWinInet()

    Write-Host ""
    Write-Host "[3/4] 代理已就绪！现在请切到《白银之城》游戏内，依次点开各卡池的「破幕记录」：" -ForegroundColor Green
    Write-Host "      限时剧目(2001) / 限时独白(3001) / 固定剧目(1001) / 固定独白(1002) / 首演剧目(4001)" -ForegroundColor Gray
    Write-Host "      （抓满 $TargetPools 个池自动结束，或随时按 [Enter] 提前结束并同步）" -ForegroundColor Gray
    Write-Host ""

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $seenTokens = New-Object 'System.Collections.Generic.HashSet[string]'

    while ((Get-Date) -lt $deadline) {
        if ($VerboseCapture) {
            $dbg = $null
            while ($proxy.DebugLogs.TryDequeue([ref]$dbg)) {
                Write-Host "  [DBG] $dbg" -ForegroundColor DarkGray
            }
        }

        $item = $null
        while ($proxy.Captured.TryDequeue([ref]$item)) {
            $dedupKey = "$($item.PoolId)::$($item.Token)"
            if (-not $seenTokens.Add($dedupKey)) { continue }

            $labelPool = if ($item.PoolId) { "$(Get-PoolName ([int]$item.PoolId) '') (pool_id=$($item.PoolId))" } else { "破幕卡池" }
            Write-Host "  -> 捕获 $labelPool 令牌，正在自动翻页拉取全量记录..." -ForegroundColor Cyan
            try {
                $fetched = Fetch-PoolRecords $item $fallbackRoleId
                $recs = if ($null -ne $fetched.pulls) { [object[]]$fetched.pulls } else { @() }
                $fiveCnt = 0
                foreach ($x in $recs) {
                    if ($x.level -eq 3 -or $x.level -eq 4) { $fiveCnt += 1 }
                }
                $capturedPullsByPool[[int]$fetched.poolId] = $recs
                Write-Host "  ✓ $($fetched.poolName) (pool_id=$($fetched.poolId)) 完成：共 $($recs.Length) 条记录（五星 $fiveCnt 个）" -ForegroundColor Green
            } catch {
                Write-Host "  ✗ $labelPool 拉取失败：$($_.Exception.Message)" -ForegroundColor Red
            }
        }

        if ($capturedPullsByPool.Count -ge $TargetPools) {
            Write-Host "`n已捕获 $($capturedPullsByPool.Count) 个卡池，准备结束抓取并同步..." -ForegroundColor Green
            Start-Sleep -Milliseconds 600
            break
        }

        try {
            if ([Console]::KeyAvailable) {
                $k = [Console]::ReadKey($true)
                if ($k.Key -eq [ConsoleKey]::Enter -or $k.Key -eq [ConsoleKey]::Q) {
                    Write-Host "`n收到结束指令，停止抓取并同步当前已捕获的 $($capturedPullsByPool.Count) 个卡池..." -ForegroundColor Yellow
                    break
                }
            }
        } catch {}

        Start-Sleep -Milliseconds 250
    }
} finally {
    Write-Host ""
    Write-Host "[清理] 正在还原 PAC 配置并删除一次性临时证书..." -ForegroundColor Gray
    [void][RelaySilverGachaProxy]::RunCleanupOnce()
    $remCerts = [RelaySilverGachaProxy]::LastCleanupRemainingCerts
    if ($remCerts -eq 0) {
        Write-Host "[清理] 完成：临时 CA/叶证书已清除，系统代理已还原。" -ForegroundColor Green
    } else {
        Write-Host "[警告] 仍有 $remCerts 个 Relay 临时证书未能自动移除（可能取消了 Windows 根证书删除弹窗），请运行 -CleanupOnly 或在 certmgr.msc -> 受信任的根证书颁发机构 手动删除 'Relay Silver Palace Temp CA'！" -ForegroundColor Red
    }
}

# Flatten all captured pulls
$allPulls = New-Object System.Collections.Generic.List[object]
foreach ($kv in $capturedPullsByPool.GetEnumerator()) {
    foreach ($r in $kv.Value) { $allPulls.Add($r) }
}
$allPullsArr = $allPulls.ToArray()

if ($allPullsArr.Length -eq 0) {
    Write-Host "`n未捕获到任何破幕记录。请确认在「代理已就绪」提示出现后，再切回游戏点开「破幕记录」。" -ForegroundColor Yellow
    exit 1
}

Write-Host "`n[4/4] 共捕获 $($allPullsArr.Length) 条破幕记录（$($capturedPullsByPool.Count) 个卡池），开始归档与同步..." -ForegroundColor Cyan

# 1. Save local Relay JSON backup
New-Item -ItemType Directory -Force -Path $LocalRelayDir | Out-Null
$backupPath = Join-Path $LocalRelayDir "silver-pulls-backup.json"
$bundle = [PSCustomObject]@{
    schemaVersion = 1
    exportedAt    = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    pulls         = $allPullsArr
}
$bundleJson = $bundle | ConvertTo-Json -Depth 6 -Compress
[System.IO.File]::WriteAllText($backupPath, $bundleJson, $Utf8NoBom)
Write-Host "  ✓ 本地备份已保存：$backupPath" -ForegroundColor Green

$syncPayloadJson = ([PSCustomObject]@{ pulls = $allPullsArr }) | ConvertTo-Json -Depth 6 -Compress
$syncBytes = $Utf8NoBom.GetBytes($syncPayloadJson)

# 2. Push to local Windows PC Relay node (127.0.0.1:18661)
if (-not $SkipLocalSync) {
    $resolvedLocalToken = Resolve-LocalNodeToken
    try {
        $localHeaders = @{ "Content-Type" = "application/json; charset=utf-8" }
        if ($resolvedLocalToken) { $localHeaders["Authorization"] = "Bearer $resolvedLocalToken" }
        $localResp = Invoke-RestMethod -Uri "$($LocalNodeUrl.TrimEnd('/'))/api/silver/sync" -Method Post -Headers $localHeaders -Body $syncBytes -TimeoutSec 20
        Write-Host "  ✓ 本机电脑节点同步成功：新增 $($localResp.pullsAdded) 条，共 $($localResp.pullsTotal) 条" -ForegroundColor Green
    } catch {
        Write-Host "  ! 本机电脑节点同步跳过/失败：$($_.Exception.Message)" -ForegroundColor Yellow
    }
}

# 3. Push to primary cloud Relay server (either explicit -RelayUrl/-RelayToken or via SSH host)
if (-not $SkipCloudSync) {
    if ($RelayUrl -and $RelayToken) {
        try {
            $cloudHeaders = @{
                "Content-Type"  = "application/json; charset=utf-8"
                "Authorization" = "Bearer $RelayToken"
            }
            $cloudResp = Invoke-RestMethod -Uri "$($RelayUrl.TrimEnd('/'))/api/silver/sync" -Method Post -Headers $cloudHeaders -Body $syncBytes -TimeoutSec 30
            Write-Host "  ✓ 云端主服同步成功：新增 $($cloudResp.pullsAdded) 条，共 $($cloudResp.pullsTotal) 条" -ForegroundColor Green
        } catch {
            Write-Host "  ! 云端主服同步失败：$($_.Exception.Message)" -ForegroundColor Red
        }
    } elseif ($SshHost) {
        try {
            $cloudJson = Invoke-SshSilverSync -hostAlias $SshHost -payloadBytes $syncBytes
            Write-Host "  ✓ 云端主服 ($SshHost) 同步成功：新增 $($cloudJson.pullsAdded) 条，共 $($cloudJson.pullsTotal) 条" -ForegroundColor Green
        } catch {
            Write-Host "  ! 云端主服 ($SshHost) 同步失败：$($_.Exception.Message)" -ForegroundColor Yellow
        }
    } else {
        Write-Host "  i 未配置云端主服地址或 -SshHost，本次仅保存本地备份并同步至电脑节点。" -ForegroundColor Gray
    }
}

Write-Host "`n全部完成！现在在 iPhone 打开 Relay → 白银之城 → 破幕 → 点击「云同步」即可查看全量记录。" -ForegroundColor Cyan
