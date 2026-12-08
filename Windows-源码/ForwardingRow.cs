using System;
using System.ComponentModel;
using System.Globalization;
using System.Threading.Tasks;

namespace PortBridge;

internal enum ForwardingPhase { Idle, Starting, Connected, Failed, Removing }

internal sealed class ForwardingRow : INotifyPropertyChanged
{
    internal ForwardingRule Rule { get; }
    internal ForwardingPhase Phase { get; private set; }
    internal string Detail { get; private set; }
    private ForwardingSession connection;
    private Task sessionsFinished = Task.CompletedTask;

    public event PropertyChangedEventHandler PropertyChanged;
    public string DisplayHost => string.IsNullOrWhiteSpace(Rule.Host) ? "未填写主机" : Rule.Host;
    public bool HasEmptyMapping => Rule.Local.Length == 0 && Rule.Remote.Length == 0;
    public string LocalLabel => PortLabel(Rule.Local);
    public string RemoteLabel => PortLabel(Rule.Remote);
    public string Status => Phase switch
    {
        ForwardingPhase.Starting => "连接中",
        ForwardingPhase.Connected => "已连接",
        ForwardingPhase.Failed => "连接失败",
        ForwardingPhase.Removing => "正在移除",
        _ => "未连接"
    };
    public string StatusColor => Phase switch
    {
        ForwardingPhase.Starting or ForwardingPhase.Removing => "#805A14",
        ForwardingPhase.Connected => "#286646",
        ForwardingPhase.Failed => "#A13032",
        _ => "#63636B"
    };
    public string AccessibleName => HasEmptyMapping ? $"新转发，{DisplayHost}，{Status}"
        : $"本地端口 {LocalLabel}，远端端口 {RemoteLabel}，{DisplayHost}，{Status}";
    internal bool IsActive => Phase == ForwardingPhase.Starting || Phase == ForwardingPhase.Connected;
    internal bool IsRemoving => Phase == ForwardingPhase.Removing;
    internal bool IsBlankDraft => Phase == ForwardingPhase.Idle && Rule.Host.Length == 0 && HasEmptyMapping && Rule.PagePath == "/";
    internal bool IsExternal => connection?.IsExternal == true;
    internal bool HasValidPorts => TryPort(Rule.Local, out _) && TryPort(Rule.Remote, out _);

    internal ForwardingRow(ForwardingRule rule)
    {
        Rule = rule;
        Detail = IdleHint();
    }

    private static string PortLabel(string port) => port.Length == 0 ? "—" : port;

    internal static bool TryPort(string value, out int port) =>
        int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out port) && port >= 1 && port <= 65535;

    private string IdleHint() => !HasValidPorts ? "填写本地和远端端口即可连接。"
        : Profile.ValidHost(Rule.Host) ? "按回车键连接转发。" : "填写 SSH 主机即可连接。";

    internal bool Edit(string host, string local, string remote, string page)
    {
        if (IsRemoving) return false;
        bool routeChanged = !IsActive && (Rule.Host != host || Rule.Local != local || Rule.Remote != remote);
        if (!routeChanged && Rule.PagePath == page) return false;
        Rule.PagePath = page;
        if (routeChanged)
        {
            Rule.Host = host;
            Rule.Local = local;
            Rule.Remote = remote;
            SetState(ForwardingPhase.Idle, IdleHint());
        }
        return true;
    }

    internal void SetState(ForwardingPhase phase, string detail)
    {
        Phase = phase;
        Detail = detail;
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(string.Empty));
    }

    internal Task StartAsync()
    {
        if (IsActive || IsRemoving) return Task.CompletedTask;
        string host = Rule.Host.Trim();
        if (!Profile.ValidHost(host))
        {
            SetState(ForwardingPhase.Failed, "请输入有效的 SSH 主机别名或主机名。");
            return Task.CompletedTask;
        }
        if (!TryPort(Rule.Local, out int local) || !TryPort(Rule.Remote, out int remote))
        {
            SetState(ForwardingPhase.Failed, "本地端口和远端端口均须为 1 至 65535 之间的整数。");
            return Task.CompletedTask;
        }
        Task running = RunAsync(host, local, remote);
        sessionsFinished = sessionsFinished.IsCompleted ? running : Task.WhenAll(sessionsFinished, running);
        return running;
    }

    private async Task RunAsync(string host, int local, int remote)
    {
        var run = new ForwardingSession(host, local, remote);
        connection = run;
        SetState(ForwardingPhase.Starting, $"正在连接 {host}…");
        try
        {
            await run.RunAsync(() =>
            {
                if (connection != run) return;
                string status = run.IsExternal ? $"已复用已有 SSH 转发（只读），监听 127.0.0.1:{local}"
                                               : $"127.0.0.1:{local} 转发到 {host} 上的 127.0.0.1:{remote}";
                SetState(ForwardingPhase.Connected, status);
            });
            if (connection == run) SetState(ForwardingPhase.Failed, "SSH 连接已结束。");
        }
        catch (Exception error)
        {
            if (connection == run) SetState(ForwardingPhase.Failed, error.Message);
        }
        finally
        {
            if (connection == run)
            {
                connection = null;
                run.Dispose();
            }
        }
    }

    internal Task StopForRemoval()
    {
        var run = connection;
        connection = null;
        SetState(ForwardingPhase.Removing, run?.IsExternal == true ? "正在停止查看外部 SSH 转发…" : "正在移除转发规则…");
        run?.Dispose();
        return sessionsFinished;
    }

    internal void Stop(bool sleeping = false)
    {
        var previous = connection;
        if (previous == null) return;
        bool external = previous.IsExternal;
        bool starting = Phase == ForwardingPhase.Starting;
        connection = null;
        previous.Dispose();
        string detail = sleeping
            ? (external ? "系统休眠，已停止查看外部 SSH 转发。" : "系统休眠，转发已断开。需要时可重新连接。")
            : (external ? "已返回设置，原有 SSH 转发继续运行。" : starting ? "已取消连接。" : "转发已断开。");
        SetState(ForwardingPhase.Idle, detail);
    }

    internal string BrowserUrl()
    {
        if (Phase != ForwardingPhase.Connected || connection == null) return null;
        if (!connection.IsStillListening())
        {
            Stop();
            SetState(ForwardingPhase.Failed, "转发已结束，请重新连接后再打开网页。");
            return null;
        }
        return Profile.BrowserUrl(int.Parse(Rule.Local, CultureInfo.InvariantCulture), Rule.PagePath.Trim());
    }
}
