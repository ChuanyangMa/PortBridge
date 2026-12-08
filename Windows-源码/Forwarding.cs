using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Management;
using System.Net;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Threading;
using System.Threading.Tasks;

namespace PortBridge;

internal sealed class ForwardingSession : IDisposable
{
    private static readonly Dictionary<int, ForwardingSession> ActivePorts = new();
    private readonly TaskCompletionSource<bool> retired = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly string host;
    private readonly int local, remote;
    private readonly CancellationTokenSource stop = new();
    private readonly object gate = new();
    private JobProcess owned;
    private Process external;
    private volatile bool disposed;

    internal ForwardingSession(string host, int localPort, int remotePort)
    {
        if (!Profile.ValidHost(host)) throw new ArgumentException("请填写有效的 SSH 主机名或别名。");
        if (localPort < 1 || localPort > 65535 || remotePort < 1 || remotePort > 65535)
            throw new ArgumentOutOfRangeException("端口应在 1 至 65535 之间。");
        this.host = host;
        local = localPort;
        remote = remotePort;
    }

    internal bool IsExternal => external != null;

    private static readonly string Ssh = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),
        "System32", "OpenSSH", "ssh.exe");
    private static readonly string[] Options =
    {
        "-N", "-T", "-o", "ClearAllForwardings=no", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes",
        "-o", "GatewayPorts=no", "-o", "PermitLocalCommand=no", "-o", "ForwardAgent=no",
        "-o", "ForwardX11=no", "-o", "Tunnel=no",
        "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3", "-o", "ConnectTimeout=15"
    };

    internal async Task RunAsync(Action ready)
    {
        var token = stop.Token;
        token.ThrowIfCancellationRequested();
        await ReserveAsync(token);
        try
        {
            var listener = LocalListener.Find(local);
            if (listener != null)
            {
                var process = await Task.Run(() => listener.OpenMatching(host, local, remote), token);
                lock (gate)
                {
                    if (disposed) { process?.Dispose(); token.ThrowIfCancellationRequested(); }
                    external = process;
                }
                if (external == null || !IsStillListening()) throw new IOException(listener.Conflict(local));
            }
            else
            {
                if (!File.Exists(Ssh)) throw new FileNotFoundException("未找到 Windows OpenSSH 客户端。");
                var clock = Stopwatch.StartNew();
                var effective = await ReadConfiguration(Options, clock, token);
                using (var config = SshForwardConfig.HasMappings(effective) ? await Task.Run(SshForwardConfig.Create, token) : null)
                {
                    var options = config == null ? Options : new[] { "-F", config.FileName }.Concat(Options).ToArray();
                    if (config != null)
                    {
                        var filtered = await ReadConfiguration(options, clock, token);
                        if (!SshForwardConfig.EquivalentWithoutMappings(effective, filtered))
                            throw new IOException("无法保留此 SSH 主机的登录配置并隔离已有端口转发。请使用独立的 SSH 主机别名。");
                    }
                    // Older Windows OpenSSH builds predate ForkAfterAuthentication.
                    if (effective.Split('\n').Any(line => line.TrimEnd().Equals("forkafterauthentication yes", StringComparison.OrdinalIgnoreCase)))
                        options = options.Concat(new[] { "-o", "ForkAfterAuthentication=no" }).ToArray();
                    StartOwned(options.Concat(new[] { "-L", Mapping(local, remote), "--", host }).ToArray());
                    while (!IsStillListening())
                    {
                        token.ThrowIfCancellationRequested();
                        if (owned.HasExited) throw new IOException(await ExitMessage(owned, "SSH 连接已结束。"));
                        if (clock.Elapsed.TotalSeconds > 30) throw new TimeoutException("连接超时。请检查 SSH 主机和登录配置。");
                        await Task.Delay(120, token);
                    }
                }
            }
            token.ThrowIfCancellationRequested();
            ready();
            while (true)
            {
                await Task.Delay(700, token);
                if (IsStillListening()) continue;
                string message = external != null ? "原有 SSH 监听已关闭。" :
                    owned.HasExited ? await ExitMessage(owned, "SSH 连接已结束。") : "SSH 端口监听已关闭。";
                throw new IOException(message);
            }
        }
        finally
        {
            Dispose();
            if (owned != null) await owned.Drained;
            lock (ActivePorts)
                if (ActivePorts.TryGetValue(local, out var current) && ReferenceEquals(current, this)) ActivePorts.Remove(local);
            retired.TrySetResult(true);
        }
    }

    private async Task ReserveAsync(CancellationToken token)
    {
        while (true)
        {
            token.ThrowIfCancellationRequested();
            Task previous;
            lock (ActivePorts)
            {
                if (!ActivePorts.TryGetValue(local, out var existing)) { ActivePorts.Add(local, this); return; }
                if (!existing.disposed) throw new IOException($"本地端口 {local} 已用于另一条转发。");
                previous = existing.retired.Task;
            }
            if (await Task.WhenAny(previous, Task.Delay(5000, token)) == previous) continue;
            token.ThrowIfCancellationRequested();
            throw new IOException("上一次 SSH 转发尚未退出，请稍后重试。");
        }
    }

    internal static string Mapping(int local, int remote) =>
        string.Format(CultureInfo.InvariantCulture, "127.0.0.1:{0}:127.0.0.1:{1}", local, remote);

    private async Task<string> ReadConfiguration(string[] options, Stopwatch clock, CancellationToken token)
    {
        var process = StartOwned(new[] { "-G" }.Concat(options).Concat(new[] { "--", host }).ToArray());
        while (true)
        {
            token.ThrowIfCancellationRequested();
            if (process.HasExited) break;
            if (clock.Elapsed.TotalSeconds > 15) throw new TimeoutException("读取 SSH 配置超时。");
            await Task.Delay(60, token);
        }
        if (process.ExitCode() != 0) throw new IOException(await ExitMessage(process, "无法读取 SSH 配置。"));
        var text = await process.Output;
        token.ThrowIfCancellationRequested();
        lock (gate)
        {
            process.Dispose();
        }
        await process.Drained;
        token.ThrowIfCancellationRequested();
        lock (gate) owned = null;
        return text;
    }

    private JobProcess StartOwned(string[] arguments)
    {
        lock (gate)
        {
            stop.Token.ThrowIfCancellationRequested();
            return owned = JobProcess.Start(Ssh, arguments);
        }
    }

    private static async Task<string> ExitMessage(JobProcess process, string fallback)
    {
        var error = await process.Errors;
        return string.IsNullOrWhiteSpace(error) ? fallback : error;
    }

    internal bool IsStillListening()
    {
        lock (gate)
        {
            if (disposed || (external == null ? owned == null || owned.HasExited : external.HasExited)) return false;
            var listener = LocalListener.Find(local);
            return listener != null && listener.LoopbackOnly && listener.Pid == (external?.Id ?? owned.Id);
        }
    }

    public void Dispose()
    {
        lock (gate)
        {
            if (disposed) return;
            disposed = true;
            stop.Cancel();
            owned?.Dispose();
            external?.Dispose();
        }
    }

    internal sealed class LocalListener
    {
        internal int Pid { get; private set; }
        internal bool LoopbackOnly { get; private set; }

        internal static LocalListener Find(int port)
        {
            int size = 0;
            int result = GetExtendedTcpTable(IntPtr.Zero, ref size, false, 2, 3, 0);
            while (result == 122)
            {
                var table = Marshal.AllocHGlobal(size);
                try
                {
                    result = GetExtendedTcpTable(table, ref size, false, 2, 3, 0);
                    if (result != 0) continue;
                    LocalListener found = null;
                    for (int i = 0; i < Marshal.ReadInt32(table); i++)
                    {
                        int row = 4 + i * 24;
                        int addr = Marshal.ReadInt32(table, row + 4);
                        int boundPort = (ushort)IPAddress.NetworkToHostOrder(Marshal.ReadInt16(table, row + 8));
                        if (boundPort != port || (addr != 0 && addr != 0x0100007f)) continue;
                        int pid = Marshal.ReadInt32(table, row + 20);
                        if (found == null) found = new LocalListener { Pid = pid, LoopbackOnly = addr != 0 };
                        else { if (pid != found.Pid) found.Pid = -1; if (addr == 0) found.LoopbackOnly = false; }
                    }
                    return found;
                }
                finally { Marshal.FreeHGlobal(table); }
            }
            if (result == 0) return null;
            throw new Win32Exception(result);
        }

        internal string Conflict(int port)
        {
            string name = "";
            try { using (var p = Process.GetProcessById(Pid)) name = "（" + p.ProcessName + "）"; }
            catch (Exception e) when (e is ArgumentException || e is InvalidOperationException || e is Win32Exception) { }
            return $"本地端口 {port} 已被占用{name}。请关闭对应的转发，或选择其他本地端口。";
        }

        internal Process OpenMatching(string host, int local, int remote)
        {
            if (!LoopbackOnly || Pid <= 0) return null;
            Process process = null;
            try
            {
                process = Process.GetProcessById(Pid);
                _ = process.Handle; // Retain the process object so its PID cannot stand for a replacement.
                using (var info = new ManagementObject("Win32_Process.Handle='" + Pid.ToString(CultureInfo.InvariantCulture) + "'"))
                using (var user = WindowsIdentity.GetCurrent())
                {
                    info.Get();
                    if (!string.Equals(info["ExecutablePath"] as string, Ssh, StringComparison.OrdinalIgnoreCase)) return null;
                    var output = new object[] { null };
                    if (Convert.ToUInt32(info.InvokeMethod("GetOwnerSid", output)) != 0 || !Equals(output[0], user.User?.Value)) return null;
                    string command = info["CommandLine"] as string;
                    if (string.IsNullOrEmpty(command) || !MatchesArguments(Split(command), host, local, remote) || process.HasExited) return null;
                }
                var matched = process;
                process = null;
                return matched;
            }
            catch (Exception e) when (e is ArgumentException || e is InvalidOperationException || e is ManagementException ||
                e is UnauthorizedAccessException || e is COMException || e is Win32Exception) { return null; }
            finally { process?.Dispose(); }
        }

        internal static bool MatchesArguments(string[] args, string host, int local, int remote)
        {
            if (args.Length < 4 || args[args.Length - 1] != host) return false;
            bool noCommand = false, mapping = false;
            int end = args.Length - 1;
            string canonical = Mapping(local, remote);
            for (int i = 1; i < end; i++)
            {
                string option = args[i];
                if (option == "--") return i + 1 == end && noCommand && mapping;
                if (option.Length < 2 || option[0] != '-') return false;
                for (int j = 1; j < option.Length; j++)
                {
                    char flag = option[j];
                    if (flag == 'N') { noCommand = true; continue; }
                    if (flag == 'T' || flag == 'n' || flag == 'f') continue;
                    if (flag != 'L' && flag != 'S' && flag != 'o') return false;
                    string value = j + 1 < option.Length ? option.Substring(j + 1) : ++i < end ? args[i] : null;
                    if (value == null) return false;
                    if (flag == 'L')
                    {
                        if (mapping || (value != canonical && value != canonical.Substring("127.0.0.1:".Length))) return false;
                        mapping = true;
                    }
                    else if (flag == 'S' ? value != "none" : !KnownOption(value)) return false;
                    break;
                }
            }
            return noCommand && mapping;
        }

        private static bool KnownOption(string value)
        {
            var parts = value.ToLowerInvariant().Split(new[] { '=' }, 2);
            if (parts.Length != 2) return false;
            switch (parts[0])
            {
                case "batchmode": case "exitonforwardfailure": return parts[1] == "yes";
                case "controlmaster": case "controlpersist": case "gatewayports": return parts[1] == "no";
                case "controlpath": return parts[1] == "none";
                case "connecttimeout": case "serveraliveinterval": case "serveralivecountmax":
                    return uint.TryParse(parts[1], NumberStyles.None, CultureInfo.InvariantCulture, out _);
                default: return false;
            }
        }

        private static string[] Split(string command)
        {
            IntPtr argv = CommandLineToArgvW(command, out int count);
            if (argv == IntPtr.Zero) throw new Win32Exception();
            try {
                var result = new string[count];
                for (int i = 0; i < count; i++) result[i] = Marshal.PtrToStringUni(Marshal.ReadIntPtr(argv, i * IntPtr.Size));
                return result;
            }
            finally { LocalFree(argv); }
        }

        [DllImport("iphlpapi.dll")] private static extern int GetExtendedTcpTable(IntPtr table, ref int size, bool sorted, int family, int tableClass, uint reserved);
        [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)] private static extern IntPtr CommandLineToArgvW(string command, out int count);
        [DllImport("kernel32.dll")] private static extern IntPtr LocalFree(IntPtr value);
    }
}
