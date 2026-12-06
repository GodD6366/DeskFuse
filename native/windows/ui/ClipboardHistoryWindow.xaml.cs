using System;
using System.Collections.Generic;
using System.Linq;
using System.Runtime.InteropServices;
using Microsoft.UI.Input;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Graphics;
using Windows.System;
using WinRT.Interop;

namespace DeskFuse.Windows;

internal sealed partial class ClipboardHistoryWindow : Window
{
    private static readonly Filter All = new("全部");
    private static readonly Filter Images = new("图片", Kind: "image");
    private static readonly Filter Favorites = new("收藏", FavoritesOnly: true);
    private const double WindowWidth = 440;
    private const double WindowHeight = 650;

    private readonly NativeBridge _engine;
    private readonly Action<ClipboardItem, bool, IntPtr> _onCommit;
    private readonly IntPtr _hwnd;
    private ClipboardHistoryData _history = new();
    private IntPtr _pasteTarget;
    private ClipboardItem? _previewedItem;
    private bool _visible;
    private bool _closing;
    private bool _refreshing;

    public ClipboardHistoryWindow(NativeBridge engine, Action<ClipboardItem, bool, IntPtr> onCommit)
    {
        _engine = engine;
        _onCommit = onCommit;
        InitializeComponent();
        Title = "剪贴板历史";
        _hwnd = WindowNative.GetWindowHandle(this);
        var presenter = OverlappedPresenter.Create();
        presenter.IsResizable = false;
        presenter.IsMaximizable = false;
        presenter.IsMinimizable = false;
        presenter.IsAlwaysOnTop = true;
        AppWindow.SetPresenter(presenter);
        AppWindow.IsShownInSwitchers = false;
        AppWindow.Closing += (_, args) =>
        {
            if (_closing) return;
            args.Cancel = true;
            Dismiss();
        };
        Activated += (_, args) =>
        {
            if (args.WindowActivationState == WindowActivationState.Deactivated) Dismiss();
        };
        HistoryList.Loaded += (_, _) => FocusHistory();
        Root.PreviewKeyDown += OnPreviewKeyDown;
        Root.CharacterReceived += OnCharacterReceived;
        Search.TextChanged += (_, _) => RebuildRows();
        Filters.SelectionChanged += (_, _) => RebuildRows();
        HistoryList.ItemClick += (_, args) => HistoryList.SelectedItem = args.ClickedItem;
        HistoryList.DoubleTapped += (_, _) => Commit(paste: true);
        HistoryList.SelectionChanged += (_, _) =>
        {
            if (!_refreshing) UpdateSelection();
        };
        PreviewButton.Click += (_, _) => TogglePreview();
        ClosePreviewButton.Click += (_, _) => ClosePreview();
        CopyButton.Click += (_, _) => Commit(paste: false);
        PasteButton.Click += (_, _) => Commit(paste: true);
    }

    public void Toggle(ClipboardHistoryData history, string theme, IntPtr target = default)
    {
        if (_visible)
        {
            Dismiss();
            return;
        }
        _pasteTarget = target != IntPtr.Zero ? target : GetForegroundWindow();
        _history = history;
        _refreshing = true;
        Search.Text = "";
        RebuildFilters(All);
        _refreshing = false;
        RebuildRows(preserveSelection: false);
        ApplyTheme(theme);
        MoveToPointer();
        _visible = true;
        AppWindow.Show();
        Activate();
        FocusHistory();
    }

    public void UpdateHistory(ClipboardHistoryData history)
    {
        if (_history.Revision == history.Revision) return;
        _history = history;
        if (!_visible) return;
        _refreshing = true;
        RebuildFilters(Filters.SelectedItem as Filter ?? All);
        _refreshing = false;
        RebuildRows();
    }

    public void ApplyTheme(string theme)
    {
        var dark = theme switch
        {
            "dark" => true,
            "light" => false,
            _ => Application.Current.RequestedTheme == ApplicationTheme.Dark,
        };
        Root.RequestedTheme = dark ? ElementTheme.Dark : ElementTheme.Light;
        if (AppWindowTitleBar.IsCustomizationSupported())
            AppWindow.TitleBar.PreferredTheme = dark ? TitleBarTheme.Dark : TitleBarTheme.Light;
    }

    public void Dismiss()
    {
        if (!_visible) return;
        _visible = false;
        ClosePreview(focusHistory: false);
        AppWindow.Hide();
    }

    public new void Close()
    {
        _closing = true;
        _visible = false;
        base.Close();
    }

    private void RebuildFilters(Filter selected)
    {
        var filters = new List<Filter> { All, Images, Favorites };
        filters.AddRange(_history.Lists.Select(list => new Filter(list.Name, ListId: list.Id)));
        Filters.ItemsSource = filters;
        Filters.SelectedItem = filters.FirstOrDefault(filter => filter == selected) ?? All;
    }

    private void RebuildRows(bool preserveSelection = true)
    {
        if (_refreshing) return;
        var currentId = preserveSelection ? (HistoryList.SelectedItem as ClipboardItem)?.Id : null;
        var query = Search.Text.Trim();
        var filter = Filters.SelectedItem as Filter ?? All;
        var rows = _history.Items.Where(item => filter.Matches(item) &&
            (query.Length == 0 || item.Title.Contains(query, StringComparison.OrdinalIgnoreCase) ||
                item.Preview.Contains(query, StringComparison.OrdinalIgnoreCase) ||
                item.FormatLabel.Contains(query, StringComparison.OrdinalIgnoreCase) ||
                item.Source.Contains(query, StringComparison.OrdinalIgnoreCase))).ToList();
        _refreshing = true;
        HistoryList.ItemsSource = rows;
        HistoryList.SelectedItem = rows.FirstOrDefault(item => item.Id == currentId) ?? rows.FirstOrDefault();
        _refreshing = false;
        EmptyText.Visibility = rows.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        EmptyText.Text = query.Length == 0 && filter == All ? "还没有剪贴板记录" : "没有匹配的历史";
        UpdateSelection();
    }

    private void UpdateSelection()
    {
        var selected = HistoryList.SelectedItem as ClipboardItem;
        PreviewButton.IsEnabled = CopyButton.IsEnabled = PasteButton.IsEnabled = selected is not null;
        if (Preview.Visibility != Visibility.Visible) return;
        if (selected is null) ClosePreview(focusHistory: false);
        else ShowPreview(selected);
    }

    private void TogglePreview()
    {
        if (Preview.Visibility == Visibility.Visible) ClosePreview();
        else if (HistoryList.SelectedItem is ClipboardItem item) ShowPreview(item);
    }

    private void ShowPreview(ClipboardItem item)
    {
        if (_previewedItem is { } shown && shown.Id == item.Id &&
            shown.ImagePath == item.ImagePath && shown.Preview == item.Preview && shown.ByteCount == item.ByteCount) return;
        _previewedItem = item;
        PreviewMetadata.Text = $"{item.FormatLabel} · {DFFormat.Bytes(item.ByteCount)}";
        var isImage = Uri.TryCreate(item.ImagePath, UriKind.Absolute, out var image) && image.IsFile;
        PreviewImage.Visibility = isImage ? Visibility.Visible : Visibility.Collapsed;
        PreviewScroll.Visibility = isImage ? Visibility.Collapsed : Visibility.Visible;
        PreviewImage.Source = isImage ? new BitmapImage(image) : null;
        if (!isImage)
        {
            var value = _engine.GetHistoryText(item.Id);
            PreviewText.Text = string.IsNullOrEmpty(value) ? item.Preview : value;
        }
        Preview.Visibility = Visibility.Visible;
    }

    private void ClosePreview(bool focusHistory = true)
    {
        _previewedItem = null;
        Preview.Visibility = Visibility.Collapsed;
        PreviewImage.Source = null;
        PreviewText.Text = "";
        if (focusHistory) FocusHistory();
    }

    private void Commit(bool paste)
    {
        if (HistoryList.SelectedItem is not ClipboardItem item) return;
        var target = _pasteTarget;
        Dismiss();
        _onCommit(item, paste, target);
    }

    private void FocusHistory()
    {
        if (!_visible) return;
        if (HistoryList.SelectedItem is { } selected)
        {
            HistoryList.ScrollIntoView(selected);
            if (HistoryList.ContainerFromItem(selected) is ListViewItem row && row.Focus(FocusState.Programmatic)) return;
        }
        HistoryList.Focus(FocusState.Programmatic);
    }

    private void OnPreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        var focused = FocusManager.GetFocusedElement(Root.XamlRoot);
        var inSearch = ReferenceEquals(focused, Search);
        var control = IsDown(VirtualKey.Control);
        var alt = IsDown(VirtualKey.Menu);
        var shift = IsDown(VirtualKey.Shift);
        if (e.Key == VirtualKey.F && control && !alt)
        {
            ClosePreview(focusHistory: false);
            Search.Focus(FocusState.Keyboard);
        }
        else if (e.Key == VirtualKey.Escape)
        {
            if (Filters.IsDropDownOpen) return;
            if (Preview.Visibility == Visibility.Visible) ClosePreview();
            else if (Search.Text.Length > 0) { Search.Text = ""; FocusHistory(); }
            else if (Filters.SelectedItem as Filter != All) { Filters.SelectedItem = All; FocusHistory(); }
            else Dismiss();
        }
        else if (e.Key == VirtualKey.Enter && !control && !shift && !ReferenceEquals(focused, Filters))
        {
            Commit(paste: !alt);
        }
        else if (e.Key == VirtualKey.C && control && !alt && !inSearch && string.IsNullOrEmpty(PreviewText.SelectedText))
        {
            Commit(paste: false);
        }
        else if (e.Key == VirtualKey.Space && !control && !alt && !shift && !inSearch && focused is not Button && !ReferenceEquals(focused, Filters))
        {
            TogglePreview();
        }
        else if (e.Key is VirtualKey.Up or VirtualKey.Down && !control && !alt && !shift && !ReferenceEquals(focused, Filters) && HistoryList.Items.Count > 0)
        {
            var offset = e.Key == VirtualKey.Up ? -1 : 1;
            HistoryList.SelectedIndex = Math.Clamp(HistoryList.SelectedIndex + offset, 0, HistoryList.Items.Count - 1);
            FocusHistory();
        }
        else return;
        e.Handled = true;
    }

    private void OnCharacterReceived(UIElement sender, CharacterReceivedRoutedEventArgs e)
    {
        var focused = FocusManager.GetFocusedElement(Root.XamlRoot);
        if (ReferenceEquals(focused, Search) || ReferenceEquals(focused, Filters) || IsDown(VirtualKey.Control) || IsDown(VirtualKey.Menu)) return;
        var character = (int)e.Character;
        if (character < 0x21 || character > 0x10ffff || character is >= 0x7f and <= 0x9f or >= 0xd800 and <= 0xdfff) return;
        ClosePreview(focusHistory: false);
        Search.Focus(FocusState.Keyboard);
        Search.Text += char.ConvertFromUtf32(character);
        Search.Select(Search.Text.Length, 0);
        e.Handled = true;
    }

    private void MoveToPointer()
    {
        if (!GetCursorPos(out var pointer)) return;
        var area = DisplayArea.GetFromPoint(pointer, DisplayAreaFallback.Nearest).WorkArea;
        AppWindow.Move(new PointInt32(pointer.X, pointer.Y));
        var dpiScale = Math.Max(1, GetDpiForWindow(_hwnd) / 96.0);
        var margin = (int)(8 * dpiScale);
        var width = Math.Max(1, Math.Min((int)(WindowWidth * dpiScale), area.Width - margin * 2));
        var height = Math.Max(1, Math.Min((int)(WindowHeight * dpiScale), area.Height - margin * 2));
        var x = pointer.X + margin + width <= area.X + area.Width
            ? pointer.X + margin : pointer.X - width - margin;
        AppWindow.MoveAndResize(new RectInt32(
            Math.Clamp(x, area.X, area.X + area.Width - width),
            Math.Clamp(pointer.Y, area.Y, area.Y + area.Height - height), width, height));
    }

    private static bool IsDown(VirtualKey key) =>
        (InputKeyboardSource.GetKeyStateForCurrentThread(key) & global::Windows.UI.Core.CoreVirtualKeyStates.Down) != 0;

    private sealed record Filter(string Label, string? Kind = null, bool FavoritesOnly = false, string? ListId = null)
    {
        public bool Matches(ClipboardItem item) => (Kind is null || item.Kind == Kind) &&
            (!FavoritesOnly || item.Favorite) && (ListId is null || item.ListIds.Contains(ListId));
        public override string ToString() => Label;
    }

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    private static extern bool GetCursorPos(out PointInt32 point);

    [DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr hwnd);
}
