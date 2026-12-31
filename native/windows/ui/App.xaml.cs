using System;
using System.Diagnostics;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;

namespace DeskFuse.Windows;

public partial class App : Application
{
    public const string AppUserModelId = "cc.godd.deskfuse";

    private Mutex? _singleton;
    private EventWaitHandle? _activateEvent;
    private EventWaitHandle? _quitEvent;
    private CancellationTokenSource? _activationCts;
    private MainWindow? _window;

    public App()
    {
        try { SetCurrentProcessExplicitAppUserModelID(AppUserModelId); } catch { }
        InitializeComponent();
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        base.OnLaunched(args);

        var cmdArgs = Environment.GetCommandLineArgs();
        // Never activate the main window or interpret selected paths as options.
        if (cmdArgs.Length > 1 && cmdArgs[1] == ExplorerMenu.Argument)
        {
            ExplorerMenu.Invoke(cmdArgs);
            Exit();
            return;
        }
        var allowMultiple = cmdArgs.Any(a =>
            a.Equals("--allow-multiple", StringComparison.OrdinalIgnoreCase) ||
            a.StartsWith("--capture-dir=", StringComparison.OrdinalIgnoreCase) ||
            a.StartsWith("--capture-panel-dir=", StringComparison.OrdinalIgnoreCase));

        if (!allowMultiple)
        {
            var user = WindowsIdentity.GetCurrent().User?.Value ?? Environment.UserName;
            var instanceName = $"Local\\DeskFuse.Windows.V2.{user}.{Process.GetCurrentProcess().SessionId}";
            _singleton = new Mutex(true, instanceName, out var first);
            _activateEvent = new EventWaitHandle(false, EventResetMode.AutoReset, instanceName + ".Activate");
            _quitEvent = new EventWaitHandle(false, EventResetMode.AutoReset, instanceName + ".Quit");
            if (!first)
            {
                _activateEvent.Set();
                Exit();
                return;
            }
        }

        var dispatcher = DispatcherQueue.GetForCurrentThread();
        _window = new MainWindow(cmdArgs, integrateExplorer: !allowMultiple);
        _window.Closed += (_, _) => Cleanup();

        if (_activateEvent is not null && _quitEvent is not null)
        {
            _activationCts = new CancellationTokenSource();
            var token = _activationCts.Token;
            var activateEvt = _activateEvent;
            var quitEvt = _quitEvent;
            _ = Task.Run(() =>
            {
                var handles = new WaitHandle[] { activateEvt, quitEvt, token.WaitHandle };
                while (true)
                {
                    int idx = WaitHandle.WaitAny(handles);
                    if (idx == 0)
                    {
                        dispatcher.TryEnqueue(() => _window?.BringToFront());
                    }
                    else if (idx == 1)
                    {
                        dispatcher.TryEnqueue(() => _window?.RequestExit());
                        break;
                    }
                    else
                    {
                        break;
                    }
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
        _quitEvent?.Dispose();
        _singleton?.Dispose();
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
}
