using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.ServiceProcess;
using System.Text;
using System.Threading;

namespace DnsonlienDns
{
    public class Program
    {
        internal static string LogDir = AppDomain.CurrentDomain.BaseDirectory;
        internal static string[] Upstreams = new[] { "8.8.8.8", "1.1.1.1" };

        public static void Main(string[] args)
        {
            bool asService = false;
            for (int i = 0; i < args.Length; i++)
            {
                if (args[i] == "--run" || args[i] == "--service") asService = true;
                else if (args[i] == "--logdir" && i + 1 < args.Length) LogDir = args[++i];
                else if (args[i] == "--upstream" && i + 1 < args.Length)
                {
                    string[] parts = args[++i].Split(new[] { ',', ';' }, StringSplitOptions.RemoveEmptyEntries);
                    var list = new List<string>();
                    foreach (string p in parts)
                    {
                        string s = p.Trim();
                        if (s.Length > 0 && s != "127.0.0.1" && s != "::1" && s != "0.0.0.0")
                            list.Add(s);
                    }
                    if (list.Count > 0) Upstreams = list.ToArray();
                }
            }
            if (LogDir != null && !Directory.Exists(LogDir))
            {
                try { Directory.CreateDirectory(LogDir); } catch { }
            }

            if (asService)
            {
                ServiceBase.Run(new DnsService());
                return;
            }
            Proxy.Start();
            Console.WriteLine("dnsonlien-dns running in foreground on 127.0.0.1:53");
            Thread.Sleep(Timeout.Infinite);
        }

        internal static void Log(string msg)
        {
            try
            {
                lock (LogLock)
                {
                    string dir = LogDir ?? AppDomain.CurrentDomain.BaseDirectory;
                    File.AppendAllText(Path.Combine(dir, "dnsonlien-dns.log"),
                        DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "  " + msg + "\r\n");
                }
            }
            catch { }
        }

        internal static readonly object LogLock = new object();
    }

    class DnsService : ServiceBase
    {
        public DnsService()
        {
            ServiceName = "dnsonlien-dns";
            CanStop = true;
            CanShutdown = true;
            AutoLog = true; // write start/stop failures to Windows Event Log
        }

        protected override void OnStart(string[] args)
        {
            try
            {
                // Network may not be ready right after boot; give SCM more time
                RequestAdditionalTime(30000);
                Program.Log("service OnStart");
                Proxy.Start();
            }
            catch (Exception ex)
            {
                Program.Log("service OnStart FAILED: " + ex.Message);
                throw;
            }
        }

        protected override void OnStop()
        {
            try { Proxy.Stop(); } catch (Exception ex) { Program.Log("OnStop: " + ex.Message); }
        }

        protected override void OnShutdown()
        {
            try { Proxy.Stop(); } catch { }
        }
    }

    static class Proxy
    {
        const int LISTEN_PORT = 53;
        const int CACHE_MAX = 2048;
        const int NEGATIVE_TTL_SEC = 10;

        static readonly string[] DOH_HOSTS = { "cloudflare-dns.com", "dns.google" };
        static readonly string[] BOOTSTRAP_DNS = { "8.8.8.8", "1.1.1.1" };
        static readonly Dictionary<string, string[]> FALLBACK_IPS = new Dictionary<string, string[]>(StringComparer.OrdinalIgnoreCase)
        {
            { "cloudflare-dns.com", new[] { "104.16.248.249", "104.16.249.249", "1.1.1.1" } },
            { "dns.google", new[] { "8.8.8.8", "8.8.4.4" } }
        };

        // Seed CloudFront-ish IPs; refreshed when DoH successfully resolves tr.rbxcdn.com
        static string[] OverridePool = new[]
        {
            "13.249.8.61", "13.249.8.58", "13.249.8.90",
            "23.215.2.9", "23.215.2.27"
        };
        static readonly object OverrideLock = new object();

        static readonly DohClient Doh = new DohClient(DOH_HOSTS, BOOTSTRAP_DNS, FALLBACK_IPS);
        static readonly ConcurrentDictionary<string, CacheEntry> Cache = new ConcurrentDictionary<string, CacheEntry>();
        static readonly object UdpLock = new object();
        static readonly List<object> Listeners = new List<object>();
        static volatile bool StopFlag;
        static int CacheEvictCounter;

        public static void Start()
        {
            StopFlag = false;
            // Bind listeners first so DNS works ASAP; warm DoH in background (boot may have no net yet)
            StartListener(IPAddress.Loopback);
            StartListener(IPAddress.IPv6Loopback);
            Program.Log("listeners up; upstream=" + string.Join(",", Program.Upstreams));
            ThreadPool.QueueUserWorkItem(_ =>
            {
                try { Doh.WarmUp(); Program.Log("DoH warm-up done"); }
                catch (Exception ex) { Program.Log("DoH warm-up: " + ex.Message); }
            });
        }

        public static void Stop()
        {
            StopFlag = true;
            lock (Listeners)
            {
                foreach (object l in Listeners)
                {
                    try { if (l is UdpClient) ((UdpClient)l).Close(); } catch { }
                    try { if (l is TcpListener) ((TcpListener)l).Stop(); } catch { }
                }
                Listeners.Clear();
            }
            Doh.CloseAll();
            Program.Log("stopped");
        }

        static void StartListener(IPAddress addr)
        {
            try
            {
                var udp = new UdpClient(new IPEndPoint(addr, LISTEN_PORT));
                var tcp = new TcpListener(addr, LISTEN_PORT);
                tcp.Start();
                lock (Listeners) { Listeners.Add(udp); Listeners.Add(tcp); }
                var tu = new Thread(() => UdpLoop(udp)) { IsBackground = true };
                var tt = new Thread(() => TcpLoop(tcp)) { IsBackground = true };
                tu.Start();
                tt.Start();
            }
            catch (SocketException) { Program.Log("listener unavailable on " + addr + ", skipped"); }
        }

        static void UdpLoop(UdpClient udp)
        {
            while (!StopFlag)
            {
                try
                {
                    var remote = new IPEndPoint(IPAddress.Any, 0);
                    byte[] data = udp.Receive(ref remote);
                    byte[] query = (byte[])data.Clone();
                    IPEndPoint target = remote;
                    ThreadPool.QueueUserWorkItem(o =>
                    {
                        try
                        {
                            byte[] resp = Resolve(query);
                            if (resp != null)
                            {
                                lock (UdpLock) udp.Send(resp, resp.Length, target);
                            }
                        }
                        catch { }
                    });
                }
                catch (SocketException)
                {
                    if (!StopFlag) Thread.Sleep(50);
                }
            }
        }

        static void TcpLoop(TcpListener tcp)
        {
            while (!StopFlag)
            {
                try
                {
                    var client = tcp.AcceptTcpClient();
                    ThreadPool.QueueUserWorkItem(o =>
                    {
                        try { HandleTcp(client); }
                        catch { }
                        finally { try { client.Close(); } catch { } }
                    });
                }
                catch (SocketException)
                {
                    if (!StopFlag) Thread.Sleep(50);
                }
            }
        }

        static void HandleTcp(TcpClient c)
        {
            try
            {
                c.ReceiveTimeout = 5000;
                var ns = c.GetStream();
                byte[] lenBuf = new byte[2];
                if (!ReadFully(ns, lenBuf, 0, 2)) return;
                int len = (lenBuf[0] << 8) | lenBuf[1];
                if (len <= 0 || len > 4096) return;
                byte[] query = new byte[len];
                if (!ReadFully(ns, query, 0, len)) return;
                byte[] resp = Resolve(query);
                if (resp != null)
                {
                    byte[] outLen = new byte[] { (byte)(resp.Length >> 8), (byte)(resp.Length & 0xFF) };
                    ns.Write(outLen, 0, 2);
                    ns.Write(resp, 0, resp.Length);
                    ns.Flush();
                }
            }
            finally { try { c.Close(); } catch { } }
        }

        static bool IsRobloxCdn(string name)
        {
            if (string.IsNullOrEmpty(name)) return false;
            name = name.ToLowerInvariant();
            return name == "rbxcdn.com" || name.EndsWith(".rbxcdn.com");
        }

        static byte[] Resolve(byte[] query)
        {
            if (query == null || query.Length < 12) return null;

            byte[] key = (byte[])query.Clone();
            key[0] = 0; key[1] = 0;
            string k = Convert.ToBase64String(key);

            CacheEntry ce;
            if (Cache.TryGetValue(k, out ce) && DateTime.UtcNow < ce.Expires)
            {
                if (ce.Response == null) return null; // negative cache
                byte[] hit = (byte[])ce.Response.Clone();
                hit[0] = query[0]; hit[1] = query[1];
                return hit;
            }

            string qn = DnsParse.GetQuestionName(query);
            bool roblox = IsRobloxCdn(qn);
            byte[] resp = null;
            bool usedOverride = false;

            if (roblox)
            {
                // Prefer DoH; on failure use CloudFront override for A queries
                resp = Doh.Query(query);
                if (resp != null && DnsParse.HasARecord(resp))
                {
                    TryRefreshOverridePool(resp, qn);
                }
                else if (DnsParse.IsA(query))
                {
                    string[] pool;
                    lock (OverrideLock) { pool = OverridePool; }
                    if (pool != null && pool.Length > 0)
                    {
                        byte[] synth = DnsParse.BuildAOverride(query, pool);
                        if (synth != null)
                        {
                            resp = synth;
                            usedOverride = true;
                            Program.Log("override A " + qn);
                        }
                    }
                }
            }
            else
            {
                // Fast path: plain UDP to upstream — does not touch DoH
                resp = DnsParse.ForwardUdp(query, Program.Upstreams, 1200);
            }

            if (resp == null || resp.Length < 12)
            {
                // Short negative cache only for roblox A (avoid hammering DoH)
                if (roblox && DnsParse.IsA(query))
                {
                    Cache[k] = new CacheEntry { Response = null, Expires = DateTime.UtcNow.AddSeconds(NEGATIVE_TTL_SEC) };
                    MaybeEvict();
                }
                return null;
            }

            int ttl = DnsParse.GetMinTtl(resp);
            if (ttl < 5) ttl = 5;
            if (ttl > 300) ttl = 300;
            // Override answers: cache longer so Roblox stays smooth when DoH is down
            if (usedOverride && ttl < 120) ttl = 120;

            byte[] cached = (byte[])resp.Clone();
            cached[0] = 0; cached[1] = 0;
            Cache[k] = new CacheEntry { Response = cached, Expires = DateTime.UtcNow.AddSeconds(ttl) };
            MaybeEvict();

            resp[0] = query[0]; resp[1] = query[1];
            return resp;
        }

        static void TryRefreshOverridePool(byte[] resp, string qn)
        {
            try
            {
                if (qn == null) return;
                string low = qn.ToLowerInvariant();
                // Refresh pool from any successful rbxcdn A answer
                if (!low.EndsWith(".rbxcdn.com") && low != "rbxcdn.com") return;
                var ips = DnsParse.ExtractARecords(resp);
                if (ips == null || ips.Count == 0) return;
                lock (OverrideLock)
                {
                    var merged = new List<string>();
                    foreach (string ip in ips)
                        if (!merged.Contains(ip)) merged.Add(ip);
                    foreach (string ip in OverridePool)
                        if (!merged.Contains(ip) && merged.Count < 12) merged.Add(ip);
                    OverridePool = merged.ToArray();
                }
            }
            catch { }
        }

        static void MaybeEvict()
        {
            if (Interlocked.Increment(ref CacheEvictCounter) % 64 != 0) return;
            if (Cache.Count <= CACHE_MAX) return;
            try
            {
                var now = DateTime.UtcNow;
                foreach (var kv in Cache)
                {
                    if (kv.Value.Expires < now)
                    {
                        CacheEntry removed;
                        Cache.TryRemove(kv.Key, out removed);
                    }
                }
                // If still too large, drop arbitrary expired-or-oldest-ish entries
                if (Cache.Count > CACHE_MAX)
                {
                    int drop = Cache.Count - CACHE_MAX / 2;
                    foreach (var kv in Cache)
                    {
                        if (drop-- <= 0) break;
                        CacheEntry removed;
                        Cache.TryRemove(kv.Key, out removed);
                    }
                }
            }
            catch { }
        }

        static bool ReadFully(Stream s, byte[] buf, int off, int count)
        {
            int got = 0;
            while (got < count)
            {
                int r = s.Read(buf, off + got, count - got);
                if (r <= 0) return false;
                got += r;
            }
            return true;
        }

        class CacheEntry
        {
            public byte[] Response;
            public DateTime Expires;
        }
    }

    class DohClient
    {
        const int CONNECT_TIMEOUT_MS = 2000;
        const int IO_TIMEOUT_MS = 2500;

        readonly string[] _hosts;
        readonly string[] _bootstrap;
        readonly Dictionary<string, string[]> _fallback;
        readonly ConcurrentDictionary<string, string> _ipCache = new ConcurrentDictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        // One connection slot per host — queries to different hosts can run in parallel
        readonly Dictionary<string, HostConn> _conns = new Dictionary<string, HostConn>(StringComparer.OrdinalIgnoreCase);
        readonly object _mapLock = new object();

        // Shared last successful body (for diagnostics only)
        public byte[] LastOkBody;

        public DohClient(string[] hosts, string[] bootstrap, Dictionary<string, string[]> fallback)
        {
            _hosts = hosts;
            _bootstrap = bootstrap;
            _fallback = fallback;
            foreach (string h in hosts)
                _conns[h] = new HostConn();
        }

        public void WarmUp()
        {
            foreach (string h in _hosts) GetIp(h);
        }

        public void CloseAll()
        {
            lock (_mapLock)
            {
                foreach (var kv in _conns) kv.Value.Close();
            }
        }

        string GetIp(string host)
        {
            string cached;
            if (_ipCache.TryGetValue(host, out cached)) return cached;
            string ip = DnsParse.ResolveHostUdp(host, _bootstrap, 1200);
            if (ip == null)
            {
                string[] fb;
                if (_fallback.TryGetValue(host, out fb) && fb.Length > 0) ip = fb[0];
            }
            if (ip != null) _ipCache[host] = ip;
            return ip;
        }

        public byte[] Query(byte[] query)
        {
            // Single pass, each host quickly; no multi-round multi-second pile-up
            foreach (string host in _hosts)
            {
                try
                {
                    byte[] r = QueryHost(host, query);
                    if (r != null && r.Length >= 12)
                    {
                        LastOkBody = r;
                        return r;
                    }
                }
                catch (Exception ex)
                {
                    Program.Log("DoH " + host + ": " + ShortEx(ex));
                }
            }
            // One refresh of bootstrap IPs then single retry of first host only
            foreach (string h in _hosts) { string ignored; _ipCache.TryRemove(h, out ignored); }
            WarmUp();
            try
            {
                byte[] r = QueryHost(_hosts[0], query);
                if (r != null && r.Length >= 12)
                {
                    LastOkBody = r;
                    return r;
                }
            }
            catch (Exception ex) { Program.Log("DoH retry " + _hosts[0] + ": " + ShortEx(ex)); }
            return null;
        }

        static string ShortEx(Exception ex)
        {
            string m = ex.Message ?? "";
            if (m.Length > 160) m = m.Substring(0, 160);
            return m.Replace("\r", " ").Replace("\n", " ");
        }

        byte[] QueryHost(string host, byte[] query)
        {
            HostConn hc;
            lock (_mapLock) { hc = _conns[host]; }

            lock (hc.Gate)
            {
                if (hc.Tcp == null || !hc.Tcp.Connected || hc.Host != host)
                {
                    hc.Close();
                    CreateConn(hc, host);
                }
                byte[] request = BuildRequest(host, query);
                try
                {
                    hc.Ssl.Write(request, 0, request.Length);
                    hc.Ssl.Flush();
                    byte[] body = ReadResponse(hc.Ssl);
                    if (body == null)
                    {
                        hc.Close();
                        return null;
                    }
                    return body;
                }
                catch
                {
                    hc.Close();
                    throw;
                }
            }
        }

        void CreateConn(HostConn hc, string host)
        {
            string ip = GetIp(host);
            if (ip == null) throw new IOException("no IP for " + host);

            var tcp = new TcpClient();
            try
            {
                IAsyncResult ar = tcp.BeginConnect(ip, 443, null, null);
                if (!ar.AsyncWaitHandle.WaitOne(CONNECT_TIMEOUT_MS) || !ar.IsCompleted)
                {
                    try { tcp.Close(); } catch { }
                    throw new IOException("connect timeout " + ip + ":443");
                }
                tcp.EndConnect(ar);
            }
            catch
            {
                try { tcp.Close(); } catch { }
                // try next fallback IP once
                string[] fb;
                if (_fallback.TryGetValue(host, out fb) && fb.Length > 1)
                {
                    string alt = fb[1];
                    tcp = new TcpClient();
                    IAsyncResult ar2 = tcp.BeginConnect(alt, 443, null, null);
                    if (!ar2.AsyncWaitHandle.WaitOne(CONNECT_TIMEOUT_MS) || !ar2.IsCompleted)
                    {
                        try { tcp.Close(); } catch { }
                        throw new IOException("connect timeout " + alt + ":443");
                    }
                    tcp.EndConnect(ar2);
                    _ipCache[host] = alt;
                }
                else throw;
            }

            tcp.NoDelay = true;
            tcp.ReceiveTimeout = IO_TIMEOUT_MS;
            tcp.SendTimeout = IO_TIMEOUT_MS;
            var ssl = new SslStream(tcp.GetStream(), false);
            ssl.ReadTimeout = IO_TIMEOUT_MS;
            ssl.WriteTimeout = IO_TIMEOUT_MS;
            ssl.AuthenticateAsClient(host, null, SslProtocols.Tls12, false);
            hc.Tcp = tcp;
            hc.Ssl = ssl;
            hc.Host = host;
        }

        static byte[] BuildRequest(string host, byte[] query)
        {
            var sb = new StringBuilder();
            sb.Append("POST /dns-query HTTP/1.1\r\n");
            sb.Append("Host: ").Append(host).Append("\r\n");
            sb.Append("Content-Type: application/dns-message\r\n");
            sb.Append("Accept: application/dns-message\r\n");
            sb.Append("Accept-Encoding: identity\r\n");
            sb.Append("User-Agent: dnsonlien-dns/1.1\r\n");
            sb.Append("Content-Length: ").Append(query.Length).Append("\r\n");
            sb.Append("Connection: keep-alive\r\n");
            sb.Append("\r\n");
            byte[] head = Encoding.ASCII.GetBytes(sb.ToString());
            var ms = new MemoryStream(head.Length + query.Length);
            ms.Write(head, 0, head.Length);
            ms.Write(query, 0, query.Length);
            return ms.ToArray();
        }

        static byte[] ReadResponse(Stream s)
        {
            var statusLine = ReadLine(s);
            if (statusLine == null) return null;
            string[] parts = statusLine.Split(' ');
            if (parts.Length < 2 || parts[1] != "200") return null;

            long contentLength = -1;
            bool chunked = false;
            string line;
            while ((line = ReadLine(s)) != null && line.Length > 0)
            {
                int idx = line.IndexOf(':');
                if (idx < 0) continue;
                string name = line.Substring(0, idx).Trim().ToLowerInvariant();
                string val = line.Substring(idx + 1).Trim();
                if (name == "content-length") long.TryParse(val, out contentLength);
                else if (name == "transfer-encoding" && val.ToLowerInvariant().Contains("chunked")) chunked = true;
            }

            byte[] body;
            if (chunked)
            {
                body = ReadChunked(s);
            }
            else if (contentLength >= 0)
            {
                if (contentLength > 65535) return null;
                body = new byte[contentLength];
                if (!ReadFully(s, body, 0, body.Length)) return null;
            }
            else
            {
                var ms = new MemoryStream();
                byte[] buf = new byte[4096];
                int n;
                // without content-length, do a single short read window
                s.ReadTimeout = IO_TIMEOUT_MS;
                try
                {
                    while ((n = s.Read(buf, 0, buf.Length)) > 0)
                    {
                        ms.Write(buf, 0, n);
                        if (ms.Length > 65535) break;
                    }
                }
                catch (IOException) { /* timeout after partial is ok if we got something */ }
                body = ms.ToArray();
                if (body.Length == 0) return null;
            }
            return body;
        }

        static string ReadLine(Stream s)
        {
            var sb = new StringBuilder();
            int prev = -1;
            while (true)
            {
                int b = s.ReadByte();
                if (b < 0) return sb.Length == 0 ? null : sb.ToString();
                if (prev == 13 && b == 10)
                {
                    if (sb.Length > 0) sb.Length -= 1;
                    return sb.ToString();
                }
                sb.Append((char)b);
                prev = b;
                if (sb.Length > 8192) return null;
            }
        }

        static byte[] ReadChunked(Stream s)
        {
            var ms = new MemoryStream();
            while (true)
            {
                string sizeLine = ReadLine(s);
                if (sizeLine == null) return null;
                int semi = sizeLine.IndexOf(';');
                if (semi >= 0) sizeLine = sizeLine.Substring(0, semi);
                int size;
                if (!int.TryParse(sizeLine.Trim(), System.Globalization.NumberStyles.HexNumber, null, out size)) return null;
                if (size == 0)
                {
                    while (true) { string t = ReadLine(s); if (t == null || t.Length == 0) break; }
                    break;
                }
                if (size < 0 || size > 65535) return null;
                byte[] chunk = new byte[size];
                if (!ReadFully(s, chunk, 0, size)) return null;
                ms.Write(chunk, 0, chunk.Length);
                s.ReadByte(); s.ReadByte();
            }
            return ms.ToArray();
        }

        static bool ReadFully(Stream s, byte[] buf, int off, int count)
        {
            int got = 0;
            while (got < count)
            {
                int r = s.Read(buf, off + got, count - got);
                if (r <= 0) return false;
                got += r;
            }
            return true;
        }

        class HostConn
        {
            public readonly object Gate = new object();
            public TcpClient Tcp;
            public SslStream Ssl;
            public string Host;

            public void Close()
            {
                try { if (Ssl != null) Ssl.Close(); } catch { }
                try { if (Tcp != null) Tcp.Close(); } catch { }
                Ssl = null; Tcp = null; Host = null;
            }
        }
    }

    static class DnsParse
    {
        public static byte[] ForwardUdp(byte[] query, string[] servers, int timeoutMs)
        {
            if (query == null || servers == null) return null;
            foreach (string server in servers)
            {
                try
                {
                    using (var udp = new UdpClient())
                    {
                        udp.Client.ReceiveTimeout = timeoutMs;
                        udp.Client.SendTimeout = timeoutMs;
                        udp.Connect(IPAddress.Parse(server), 53);
                        udp.Send(query, query.Length);
                        var remote = new IPEndPoint(IPAddress.Any, 0);
                        byte[] resp = udp.Receive(ref remote);
                        if (resp != null && resp.Length >= 12) return resp;
                    }
                }
                catch { }
            }
            return null;
        }

        public static string ResolveHostUdp(string host, string[] servers, int timeoutMs)
        {
            byte[] query = BuildQuery(host);
            byte[] resp = ForwardUdp(query, servers, timeoutMs);
            return FirstARecord(resp);
        }

        // Back-compat helper used by older call sites
        public static string ResolveHostUdp(string host, string[] servers)
        {
            return ResolveHostUdp(host, servers, 1500);
        }

        static byte[] BuildQuery(string host)
        {
            var parts = new List<byte>();
            parts.Add(0xAA); parts.Add(0xBB);
            parts.Add(0x01); parts.Add(0x00);
            parts.Add(0x00); parts.Add(0x01);
            parts.AddRange(new byte[] { 0, 0, 0, 0, 0, 0 });
            foreach (string label in host.Split('.'))
            {
                parts.Add((byte)label.Length);
                parts.AddRange(Encoding.ASCII.GetBytes(label));
            }
            parts.Add(0x00);
            parts.AddRange(new byte[] { 0x00, 0x01 });
            parts.AddRange(new byte[] { 0x00, 0x01 });
            return parts.ToArray();
        }

        static string FirstARecord(byte[] resp)
        {
            var list = ExtractARecords(resp);
            return list != null && list.Count > 0 ? list[0] : null;
        }

        public static List<string> ExtractARecords(byte[] resp)
        {
            var result = new List<string>();
            if (resp == null || resp.Length < 12) return result;
            int qd = (resp[4] << 8) | resp[5];
            int an = (resp[6] << 8) | resp[7];
            if (an == 0) return result;
            int pos = 12;
            for (int i = 0; i < qd; i++)
            {
                pos = SkipName(resp, pos);
                pos += 4;
            }
            for (int i = 0; i < an; i++)
            {
                pos = SkipName(resp, pos);
                if (pos + 10 > resp.Length) break;
                int type = (resp[pos] << 8) | resp[pos + 1];
                int cls = (resp[pos + 2] << 8) | resp[pos + 3];
                int rdlen = (resp[pos + 8] << 8) | resp[pos + 9];
                pos += 10;
                if (type == 1 && cls == 1 && rdlen == 4 && pos + 4 <= resp.Length)
                {
                    result.Add(resp[pos] + "." + resp[pos + 1] + "." + resp[pos + 2] + "." + resp[pos + 3]);
                }
                pos += rdlen;
            }
            return result;
        }

        public static int GetMinTtl(byte[] resp)
        {
            if (resp == null || resp.Length < 12) return 60;
            try
            {
                int qd = (resp[4] << 8) | resp[5];
                int an = (resp[6] << 8) | resp[7];
                int ns = (resp[8] << 8) | resp[9];
                int pos = 12;
                for (int i = 0; i < qd; i++) { pos = SkipName(resp, pos); pos += 4; }
                int min = int.MaxValue;
                for (int i = 0; i < an + ns; i++)
                {
                    pos = SkipName(resp, pos);
                    if (pos + 10 > resp.Length) break;
                    int ttl = (resp[pos + 4] << 24) | (resp[pos + 5] << 16) | (resp[pos + 6] << 8) | resp[pos + 7];
                    int rdlen = (resp[pos + 8] << 8) | resp[pos + 9];
                    pos += 10;
                    if (ttl > 0 && ttl < min) min = ttl;
                    pos += rdlen;
                }
                return min == int.MaxValue ? 60 : min;
            }
            catch { return 60; }
        }

        static int SkipName(byte[] resp, int pos)
        {
            int p = pos;
            int jumps = 0;
            while (p < resp.Length)
            {
                byte len = resp[p];
                if ((len & 0xC0) == 0xC0) { p += 2; if (++jumps > 10) return resp.Length; break; }
                if (len == 0) { p++; break; }
                p += 1 + len;
            }
            return p;
        }

        public static bool IsA(byte[] q)
        {
            if (q == null || q.Length < 12) return false;
            int p = 12;
            while (p < q.Length)
            {
                byte b = q[p];
                if (b == 0) { p++; break; }
                if ((b & 0xC0) != 0) return false;
                if (p + 1 + b >= q.Length) return false;
                p += 1 + b;
            }
            if (p + 4 > q.Length) return false;
            int type = (q[p] << 8) | q[p + 1];
            return type == 1;
        }

        public static string GetQuestionName(byte[] q)
        {
            if (q == null || q.Length < 12) return null;
            int p = 12;
            var sb = new StringBuilder();
            bool first = true;
            while (p < q.Length)
            {
                byte len = q[p];
                if (len == 0) { p++; break; }
                if ((len & 0xC0) != 0) break;
                if (p + 1 + len > q.Length) return null;
                if (!first) sb.Append('.');
                first = false;
                sb.Append(Encoding.ASCII.GetString(q, p + 1, len));
                p += 1 + len;
            }
            return first ? null : sb.ToString();
        }

        public static bool HasARecord(byte[] resp)
        {
            if (resp == null || resp.Length < 12) return false;
            var list = ExtractARecords(resp);
            return list != null && list.Count > 0;
        }

        public static byte[] BuildAOverride(byte[] q, string[] ips)
        {
            try
            {
                string qn = GetQuestionName(q);
                if (qn == null) return null;
                int p = 12;
                while (p < q.Length) { byte len = q[p]; if (len == 0) break; p += 1 + len; }
                if (p + 1 + 4 > q.Length) return null;
                int qtypePos = p + 1;

                var valid = new List<byte[]>();
                foreach (string ip in ips)
                {
                    string[] parts = ip.Split('.');
                    if (parts.Length != 4) continue;
                    byte[] bin = new byte[4];
                    bool ok = true;
                    for (int i = 0; i < 4; i++)
                    {
                        byte x;
                        if (!byte.TryParse(parts[i], out x)) { ok = false; break; }
                        bin[i] = x;
                    }
                    if (ok) valid.Add(bin);
                }
                if (valid.Count == 0) return null;
                // Cap answers to keep UDP small
                if (valid.Count > 8) valid = valid.GetRange(0, 8);

                int arcCount = (q[10] << 8) | q[11];
                int addStart = qtypePos + 4;

                var ms = new MemoryStream();
                ms.WriteByte(q[0]); ms.WriteByte(q[1]);
                ms.WriteByte(0x81); ms.WriteByte(0x80);
                ms.WriteByte(0); ms.WriteByte(1);
                ms.WriteByte(0); ms.WriteByte((byte)valid.Count);
                ms.WriteByte(0); ms.WriteByte(0);
                ms.WriteByte((byte)((arcCount >> 8) & 0xFF)); ms.WriteByte((byte)(arcCount & 0xFF));
                ms.Write(q, 12, qtypePos - 12);
                ms.WriteByte(q[qtypePos]); ms.WriteByte(q[qtypePos + 1]);
                ms.WriteByte(q[qtypePos + 2]); ms.WriteByte(q[qtypePos + 3]);
                byte[] owner = { 0xC0, 0x0C };
                byte[] ttl = { 0, 0, 0, 120 };
                foreach (byte[] bin in valid)
                {
                    ms.Write(owner, 0, 2);
                    ms.WriteByte(0); ms.WriteByte(1);
                    ms.WriteByte(0); ms.WriteByte(1);
                    ms.Write(ttl, 0, 4);
                    ms.WriteByte(0); ms.WriteByte(4);
                    ms.Write(bin, 0, 4);
                }
                if (arcCount > 0 && addStart + 11 <= q.Length) ms.Write(q, addStart, q.Length - addStart);
                return ms.ToArray();
            }
            catch { return null; }
        }
    }
}
