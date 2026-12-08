using System;
using System.Threading;
using System.Windows;

namespace PortBridge;

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        AppContext.SetSwitch("Switch.System.Windows.DoNotScaleForDpiChanges", false);
        using var instance = new Mutex(true, @"Local\PortBridge.LocalForward.UI", out bool firstInstance);
        if (firstInstance)
            new Application().Run(new MainForm());
        else
            MessageBox.Show("PortBridge 已在运行，可以从任务栏打开。", "PortBridge");
    }
}
