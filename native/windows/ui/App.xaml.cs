using System;
using System.Diagnostics;
using System.Linq;
using System.Security.Principal;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;

namespace DeskFuse.Windows;

public partial class App : Application
{
    private Mutex? _singleton;
    private EventWaitHandle? _activateEvent;
    private CancellationTokenSource? _activationCts;
    private MainWindow? _window;

    public App()
    {
        InitializeComponent();
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        base.OnLaunched(args);

        var cmdArgs = Environment.GetCommandLineArgs();
        var allowMultiple = cmdArgs.Any(a =>
            a.Equals("--allow-multiple", StringComparison.OrdinalIgnoreCase) ||
            a.StartsWith("--capture-dir=", StringComparison.OrdinalIgnoreCase));

        if (!allowMultiple)
        {
            var user = WindowsIdentity.GetCurrent().User?.Value ?? Environment.UserName;
            var instanceName = $"Local\\DeskFuse.Windows.V2.{user}.{Process.GetCurrentProcess().SessionId}";
            _singleton = new Mutex(true, instanceName, out var first);
            _activateEvent = new EventWaitHandle(false, EventResetMode.AutoReset, instanceName + ".Activate");
            if (!first)
            {
                _activateEvent.Set();
                Exit();
                return;
            }
        }

        var dispatcher = DispatcherQueue.GetForCurrentThread();
        _window = new MainWindow(cmdArgs);
        _window.Closed += (_, _) => Cleanup();

        if (_activateEvent is not null)
        {
            _activationCts = new CancellationTokenSource();
            var token = _activationCts.Token;
            var evt = _activateEvent;
            _ = Task.Run(() =>
            {
                while (WaitHandle.WaitAny(new[] { evt, token.WaitHandle }) == 0)
                {
                    dispatcher.TryEnqueue(() => _window?.BringToFront());
                }
            });
        }

        _window.Activate();
    }

    private bool _cleaned;

    private void Cleanup()
    {
        if (_cleaned) return;
        _cleaned = true;
        _activationCts?.Cancel();
        _activationCts?.Dispose();
        _activateEvent?.Dispose();
        _singleton?.Dispose();
    }
}
