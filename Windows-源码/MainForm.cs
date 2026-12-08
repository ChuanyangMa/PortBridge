using System;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Markup;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using Microsoft.Win32;

namespace PortBridge;

public sealed class MainForm : Window
{
    private readonly ForwardingStore store = new(ForwardingStore.DefaultPath);
    private readonly Profile defaults = Profile.Load();
    private readonly ObservableCollection<ForwardingRow> rows = new();
    private ForwardingRow selected;
    private string storageError;
    private bool loading;
    private bool closed;
    private bool sleeping;
    private bool needsSaveRetry;

    private readonly ListBox sidebar;
    private readonly ComboBox host;
    private readonly TextBox local, remote, page;
    private readonly Button connect, open, remove;
    private readonly TextBlock state, detail, hostSource;
    private readonly Ellipse dot;
    private readonly Brush detailForeground;

    public MainForm()
    {
        Title = "PortBridge";
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        FontFamily = new FontFamily("Segoe UI, Microsoft YaHei UI");
        FontSize = 13;
        UseLayoutRounding = true;
        TextOptions.SetTextFormattingMode(this, TextFormattingMode.Display);
        Rect screen = SystemParameters.WorkArea;
        Width = Math.Min(716, screen.Width);
        Height = Math.Min(438, screen.Height);
        MinWidth = Math.Min(651, Width);
        MinHeight = Math.Min(359, Height);
        using (Stream stream = typeof(MainForm).Assembly.GetManifestResourceStream("PortBridge.Window.xaml"))
            Content = XamlReader.Load(stream);
        using (Stream stream = typeof(MainForm).Assembly.GetManifestResourceStream("PortBridge.ico"))
            Icon = BitmapFrame.Create(stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);

        T Field<T>(string name) where T : FrameworkElement => (T)ControlByName(name);
        sidebar = Field<ListBox>("ForwardingList");
        host = Field<ComboBox>("Host");
        local = Field<TextBox>("LocalPort");
        remote = Field<TextBox>("RemotePort");
        page = Field<TextBox>("PagePath");
        state = Field<TextBlock>("State");
        detail = Field<TextBlock>("Detail");
        detailForeground = detail.Foreground;
        hostSource = Field<TextBlock>("HostSource");
        dot = Field<Ellipse>("Dot");
        connect = Field<Button>("Connect");
        open = Field<Button>("OpenPage");
        remove = Field<Button>("RemoveForward");
        Restore();
        sidebar.ItemsSource = rows;
        sidebar.SelectionChanged += (_, _) =>
        {
            if (!loading && sidebar.SelectedItem is ForwardingRow next && next != selected)
            {
                selected = next;
                ShowSelected();
                Save();
            }
        };
        Field<Button>("AddForward").Click += (_, _) => AddRule();
        remove.Click += (_, _) => _ = RemoveRuleAsync();
        remove.PreviewMouseDoubleClick += (_, e) => e.Handled = true;
        connect.Click += (_, _) => _ = ConnectOrStopAsync();
        open.Click += (_, _) => OpenPage();
        DependencyPropertyDescriptor.FromProperty(ComboBox.TextProperty, typeof(ComboBox))
                                    .AddValueChanged(host, DraftChanged);
        local.TextChanged += DraftChanged;
        remote.TextChanged += DraftChanged;
        page.TextChanged += DraftChanged;
        ShowSelected();
        Loaded += LoadHosts;
        SystemEvents.PowerModeChanged += PowerChanged;
    }

    public FrameworkElement ControlByName(string name) => (FrameworkElement)((Grid)Content).FindName(name);

    private ForwardingRow AddRow(ForwardingRule rule)
    {
        var row = new ForwardingRow(rule);
        row.PropertyChanged += RowChanged;
        rows.Add(row);
        return row;
    }

    private void Restore()
    {
        try
        {
            SavedForwardings saved = store.Load();
            if (saved != null)
            {
                foreach (ForwardingRule rule in saved.Rules) AddRow(rule);
                selected = rows[saved.SelectedIndex];
                return;
            }
        }
        catch (Exception error)
        {
            storageError = "配置读取失败，已保留原文件，本次更改不保存。" + error.Message;
        }
        selected = AddRow(new ForwardingRule(defaults.Host, defaults.PagePath));
    }

    private void Save()
    {
        if (!store.CanSave)
        {
            if (!closed) RefreshControls();
            return;
        }
        try
        {
            store.Save(rows.Select(row => row.Rule).ToList(), rows.IndexOf(selected));
            storageError = null;
            needsSaveRetry = false;
        }
        catch (Exception error)
        {
            storageError = "配置保存失败。" + error.Message;
            needsSaveRetry = store.CanSave;
        }
        if (!closed) RefreshControls();
    }

    private void RowChanged(object sender, PropertyChangedEventArgs e)
    {
        if (!closed && !loading && sender == selected) RefreshControls();
    }

    private void ShowSelected()
    {
        loading = true;
        try
        {
            sidebar.SelectedItem = selected;
            sidebar.ScrollIntoView(selected);
            ShowHost(selected.Rule.Host);
            local.Text = selected.Rule.Local;
            remote.Text = selected.Rule.Remote;
            page.Text = selected.Rule.PagePath;
        }
        finally { loading = false; }
        RefreshControls();
    }

    private void ShowHost(string name)
    {
        host.SelectedItem = host.ItemsSource is string[] aliases && Array.IndexOf(aliases, name) >= 0 ? name : null;
        host.Text = name;
    }

    private void DraftChanged(object sender, EventArgs e)
    {
        if (!closed && !loading && selected.Edit(host.Text, local.Text, remote.Text, page.Text)) Save();
    }

    private void RefreshControls()
    {
        bool active = selected.IsActive;
        bool connected = selected.Phase == ForwardingPhase.Connected;
        state.Text = selected.Status;
        var color = (Brush)new BrushConverter().ConvertFromInvariantString(selected.StatusColor);
        dot.Fill = state.Foreground = color;
        detail.Text = storageError ?? selected.Detail;
        detail.ToolTip = storageError == null ? selected.Detail : storageError + Environment.NewLine + selected.Detail;
        detail.Foreground = storageError != null || selected.Phase == ForwardingPhase.Failed
            ? Brushes.Firebrick : detailForeground;
        host.IsEnabled = local.IsEnabled = remote.IsEnabled = !active && !selected.IsRemoving;
        page.IsEnabled = !selected.IsRemoving;
        remove.IsEnabled = CanRemoveSelected;
        open.IsEnabled = connected;
        open.IsDefault = connected;
        connect.IsDefault = !connected;
        connect.IsEnabled = !sleeping && !selected.IsRemoving && (active || selected.HasValidPorts);
        connect.Content = selected.Phase switch
        {
            ForwardingPhase.Starting => "取消连接",
            ForwardingPhase.Connected when selected.IsExternal => "返回设置",
            ForwardingPhase.Connected => "断开连接",
            ForwardingPhase.Failed => "重新连接",
            ForwardingPhase.Removing => "正在移除",
            _ => "连接转发"
        };
    }

    private void AddRule()
    {
        selected = AddRow(new ForwardingRule(selected.Rule.Host, defaults.PagePath));
        ShowSelected();
        Save();
        if (selected.Rule.Host.Length == 0) host.Focus(); else local.Focus();
    }

    private bool CanRemoveSelected => !closed && !selected.IsRemoving && (rows.Count > 1 || !selected.IsBlankDraft);

    private async Task RemoveRuleAsync()
    {
        if (!CanRemoveSelected) return;
        ForwardingRow row = selected;
        await row.StopForRemoval();
        if (closed) return;
        RemoveRow(row);
        Save();
    }

    private void RemoveRow(ForwardingRow row)
    {
        int index = rows.IndexOf(row);
        bool wasSelected = row == selected;
        loading = true;
        try
        {
            row.PropertyChanged -= RowChanged;
            rows.RemoveAt(index);
            if (wasSelected)
                selected = rows.Count == 0 ? AddRow(new ForwardingRule()) : rows[Math.Min(index, rows.Count - 1)];
        }
        finally { loading = false; }
        if (wasSelected && !closed) ShowSelected();
    }

    private async Task ConnectOrStopAsync()
    {
        if (sleeping || closed || selected.IsRemoving) return;
        ForwardingRow row = selected;
        if (row.IsActive)
        {
            row.Stop();
            return;
        }
        string target = host.Text.Trim();
        if (!Profile.ValidHost(target))
        {
            row.SetState(ForwardingPhase.Failed, "请输入有效的 SSH 主机别名或主机名。");
            host.Focus();
            return;
        }
        host.Text = target;
        if (ForwardingRow.TryPort(row.Rule.Local, out int port))
        {
            ForwardingRow other = rows.FirstOrDefault(item => item != row && item.IsActive &&
                ForwardingRow.TryPort(item.Rule.Local, out int inUse) && inUse == port);
            if (other != null)
            {
                row.SetState(ForwardingPhase.Failed, $"本地端口 {port} 已用于转发到 {other.DisplayHost} 的 {other.Rule.Remote} 端口。");
                return;
            }
        }
        await row.StartAsync();
    }

    private void OpenPage()
    {
        try
        {
            string url = selected.BrowserUrl();
            if (url == null) return;
            Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
            selected.SetState(selected.Phase, "已打开 " + url);
        }
        catch (Exception error)
        {
            selected.SetState(selected.Phase, error.Message);
            page.Focus();
        }
    }

    private async void LoadHosts(object sender, RoutedEventArgs e)
    {
        Loaded -= LoadHosts;
        if (selected.Rule.Host.Length == 0) host.Focus(); else local.Focus();
        try
        {
            string[] aliases = await Task.Run(() => SshHosts.Discover());
            if (closed) return;
            loading = true;
            try
            {
                string draft = host.Text;
                host.ItemsSource = aliases;
                ShowHost(draft);
            }
            finally { loading = false; }
            hostSource.Text = aliases.Length == 0 ? "可手动输入主机" : $"{aliases.Length} 个已配置主机";
        }
        catch (Exception)
        {
            if (!closed) hostSource.Text = "配置读取失败，可手动输入";
        }
    }

    protected override void OnPreviewKeyDown(KeyEventArgs e)
    {
        if (e.Key == Key.N && Keyboard.Modifiers == ModifierKeys.Control)
        {
            AddRule();
            e.Handled = true;
        }
        else if (e.Key == Key.Escape && selected.Phase == ForwardingPhase.Starting)
        {
            selected.Stop();
            e.Handled = true;
        }
        else if (e.Key == Key.Delete && sidebar.IsKeyboardFocusWithin)
        {
            if (!e.IsRepeat) _ = RemoveRuleAsync();
            e.Handled = true;
        }
        base.OnPreviewKeyDown(e);
    }

    private void PowerChanged(object sender, PowerModeChangedEventArgs e)
    {
        if (e.Mode != PowerModes.Suspend && e.Mode != PowerModes.Resume) return;
        if (Dispatcher.HasShutdownStarted) return;
        try
        {
            Dispatcher.Invoke(() =>
            {
                if (closed) return;
                sleeping = e.Mode == PowerModes.Suspend;
                foreach (ForwardingRow row in rows) row.Stop(sleeping: true);
                RefreshControls();
            });
        }
        catch (TaskCanceledException) when (Dispatcher.HasShutdownStarted) {}
    }

    protected override void OnClosed(EventArgs e)
    {
        closed = true;
        var removals = rows.Where(row => row.IsRemoving).ToArray();
        foreach (var row in removals) RemoveRow(row);
        if (removals.Length != 0 || needsSaveRetry) Save();
        SystemEvents.PowerModeChanged -= PowerChanged;
        DependencyPropertyDescriptor.FromProperty(ComboBox.TextProperty, typeof(ComboBox))
                                    .RemoveValueChanged(host, DraftChanged);
        foreach (ForwardingRow row in rows)
        {
            row.PropertyChanged -= RowChanged;
            row.Stop();
        }
        base.OnClosed(e);
    }
}
