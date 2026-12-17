using System;
using System.Collections.Generic;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.UI;

namespace DeskFuse.Windows;

public enum DFIconKind
{
    Clipboard,
    Keyboard,
    Monitor,
    Microphone,
    ArrowUpDown,
    Laptop,
    Settings,
    PanelLeft,
    ChevronLeft,
    ChevronRight,
    Search,
    List,
    Grid,
    Star,
    StarFilled,
    Eye,
    Copy,
    MoreHorizontal,
    Sun,
    Moon,
    HelpCircle,
    Plus,
    Trash,
    RefreshCw,
    Upload,
    Download,
    Check,
    CheckCircle,
    X,
    Link,
    Image,
    FileText,
    AlignLeft,
    Folder,
    Inbox,
    Shield,
    Terminal,
    Wifi,
    ArrowRight,
    Send,
    Sparkles,
    AlertCircle,
    ExternalLink,
    Unlink,
    LayoutDock,
    LayoutVertical,
    XCircle,
    File,
    Zap,
    Cable,
    ArrowLeftToLine,
    ArrowUpToLine,
}

public static class DFIcons
{
    // Exact 24x24 Lucide vector path data (matching DeskFuseApp/DesignSystem/DFIcons.swift).
    private static readonly Dictionary<DFIconKind, string[]> Paths = new()
    {
        [DFIconKind.Clipboard] = new[]
        {
            "M 9,2 H 15 A 1,1 0 0 1 16,3 V 5 A 1,1 0 0 1 15,6 H 9 A 1,1 0 0 1 8,5 V 3 A 1,1 0 0 1 9,2 Z",
            "M 16,4 H 18 A 2,2 0 0 1 20,6 V 20 A 2,2 0 0 1 18,22 H 6 A 2,2 0 0 1 4,20 V 6 A 2,2 0 0 1 6,4 H 8",
        },
        [DFIconKind.Keyboard] = new[]
        {
            "M 4,4 H 20 A 2,2 0 0 1 22,6 V 18 A 2,2 0 0 1 20,20 H 4 A 2,2 0 0 1 2,18 V 6 A 2,2 0 0 1 4,4 Z",
            "M 6,8 H 6.01 M 10,8 H 10.01 M 14,8 H 14.01 M 18,8 H 18.01 M 6,12 H 6.01 M 10,12 H 10.01 M 14,12 H 14.01 M 18,12 H 18.01 M 7,16 H 17",
        },
        [DFIconKind.Microphone] = new[]
        {
            "M 9,5 A 3,3 0 0 1 15,5 V 12 A 3,3 0 0 1 9,12 Z",
            "M 5,10 V 12 A 7,7 0 0 0 19,12 V 10 M 12,19 V 22",
        },
        [DFIconKind.Monitor] = new[]
        {
            "M 4,3 H 20 A 2,2 0 0 1 22,5 V 15 A 2,2 0 0 1 20,17 H 4 A 2,2 0 0 1 2,15 V 5 A 2,2 0 0 1 4,3 Z",
            "M 8,21 H 16 M 12,17 V 21",
        },
        [DFIconKind.ArrowUpDown] = new[]
        {
            "M 7,4 V 20 M 3,8 L 7,4 L 11,8",
            "M 17,20 V 4 M 13,16 L 17,20 L 21,16",
        },
        [DFIconKind.Laptop] = new[]
        {
            "M 4,5 H 20 A 2,2 0 0 1 22,7 V 16 H 2 V 7 A 2,2 0 0 1 4,5 Z",
            "M 2,16 H 22 L 21,19 A 1,1 0 0 1 20,20 H 4 A 1,1 0 0 1 3,19 Z",
        },
        [DFIconKind.Settings] = new[]
        {
            "M 12,15 A 3,3 0 1 0 12,9 A 3,3 0 1 0 12,15 Z",
            "M 19.4,15 A 1.65,1.65 0 0 0 19.73,16.82 L 19.79,16.88 A 2,2 0 1 1 16.96,19.71 L 16.9,19.65 A 1.65,1.65 0 0 0 15.08,19.32 A 1.65,1.65 0 0 0 14,20.84 V 21 A 2,2 0 1 1 10,21 V 20.91 A 1.65,1.65 0 0 0 8.92,19.4 A 1.65,1.65 0 0 0 7.1,19.73 L 7.04,19.79 A 2,2 0 1 1 4.21,16.96 L 4.27,16.9 A 1.65,1.65 0 0 0 4.6,15.08 A 1.65,1.65 0 0 0 3.09,14 H 3 A 2,2 0 1 1 3,10 H 3.09 A 1.65,1.65 0 0 0 4.6,8.92 A 1.65,1.65 0 0 0 4.27,7.1 L 4.21,7.04 A 2,2 0 1 1 7.04,4.21 L 7.1,4.27 A 1.65,1.65 0 0 0 8.92,4.6 H 9 A 1.65,1.65 0 0 0 10,3.09 V 3 A 2,2 0 1 1 14,3 V 3.09 A 1.65,1.65 0 0 0 15,4.6 A 1.65,1.65 0 0 0 16.82,4.27 L 16.88,4.21 A 2,2 0 1 1 19.71,7.04 L 19.65,7.1 A 1.65,1.65 0 0 0 19.32,8.92 V 9 A 1.65,1.65 0 0 0 20.84,10 H 21 A 2,2 0 1 1 21,14 H 20.91 A 1.65,1.65 0 0 0 19.4,15 Z",
        },
        [DFIconKind.PanelLeft] = new[]
        {
            "M 5,3 H 19 A 2,2 0 0 1 21,5 V 19 A 2,2 0 0 1 19,21 H 5 A 2,2 0 0 1 3,19 V 5 A 2,2 0 0 1 5,3 Z",
            "M 9,3 V 21",
        },
        [DFIconKind.ChevronLeft] = new[] { "M 15,18 L 9,12 L 15,6" },
        [DFIconKind.ChevronRight] = new[] { "M 9,18 L 15,12 L 9,6" },
        [DFIconKind.Search] = new[]
        {
            "M 11,19 A 8,8 0 1 0 11,3 A 8,8 0 1 0 11,19 Z",
            "M 21,21 L 16.65,16.65",
        },
        [DFIconKind.List] = new[] { "M 8,6 H 21 M 8,12 H 21 M 8,18 H 21 M 3,6 H 3.01 M 3,12 H 3.01 M 3,18 H 3.01" },
        [DFIconKind.Grid] = new[]
        {
            "M 4,3 H 9 A 1,1 0 0 1 10,4 V 9 A 1,1 0 0 1 9,10 H 4 A 1,1 0 0 1 3,9 V 4 A 1,1 0 0 1 4,3 Z",
            "M 15,3 H 20 A 1,1 0 0 1 21,4 V 9 A 1,1 0 0 1 20,10 H 15 A 1,1 0 0 1 14,9 V 4 A 1,1 0 0 1 15,3 Z",
            "M 4,14 H 9 A 1,1 0 0 1 10,15 V 20 A 1,1 0 0 1 9,21 H 4 A 1,1 0 0 1 3,20 V 15 A 1,1 0 0 1 4,14 Z",
            "M 15,14 H 20 A 1,1 0 0 1 21,15 V 20 A 1,1 0 0 1 20,21 H 15 A 1,1 0 0 1 14,20 V 15 A 1,1 0 0 1 15,14 Z",
        },
        [DFIconKind.Star] = new[]
        {
            "M 12,2 L 15.09,8.26 L 22,9.27 L 17,14.14 L 18.18,21.02 L 12,17.77 L 5.82,21.02 L 7,14.14 L 2,9.27 L 8.91,8.26 Z",
        },
        [DFIconKind.StarFilled] = new[]
        {
            "M 12,2 L 15.09,8.26 L 22,9.27 L 17,14.14 L 18.18,21.02 L 12,17.77 L 5.82,21.02 L 7,14.14 L 2,9.27 L 8.91,8.26 Z",
        },
        [DFIconKind.Eye] = new[]
        {
            "M 2,12 C 4.5,7 8,5 12,5 C 16,5 19.5,7 22,12 C 19.5,17 16,19 12,19 C 8,19 4.5,17 2,12 Z",
            "M 12,15 A 3,3 0 1 0 12,9 A 3,3 0 1 0 12,15 Z",
        },
        [DFIconKind.Copy] = new[]
        {
            "M 10,8 H 20 A 2,2 0 0 1 22,10 V 20 A 2,2 0 0 1 20,22 H 10 A 2,2 0 0 1 8,20 V 10 A 2,2 0 0 1 10,8 Z",
            "M 4,16 A 2,2 0 0 1 2,14 V 4 A 2,2 0 0 1 4,2 H 14 A 2,2 0 0 1 16,4",
        },
        [DFIconKind.MoreHorizontal] = new[]
        {
            "M 5,12 A 1,1 0 1 0 5,12.01 M 12,12 A 1,1 0 1 0 12,12.01 M 19,12 A 1,1 0 1 0 19,12.01",
        },
        [DFIconKind.Sun] = new[]
        {
            "M 12,16 A 4,4 0 1 0 12,8 A 4,4 0 1 0 12,16 Z",
            "M 12,2 V 4 M 12,20 V 22 M 4.93,4.93 L 6.34,6.34 M 17.66,17.66 L 19.07,19.07 M 2,12 H 4 M 20,12 H 22 M 4.93,19.07 L 6.34,17.66 M 17.66,6.34 L 19.07,4.93",
        },
        [DFIconKind.Moon] = new[]
        {
            "M 21,12.79 A 9,9 0 1 1 11.21,3 A 7,7 0 0 0 21,12.79 Z",
        },
        [DFIconKind.HelpCircle] = new[]
        {
            "M 12,22 A 10,10 0 1 0 12,2 A 10,10 0 1 0 12,22 Z",
            "M 9.09,9 A 3,3 0 0 1 14.92,10 C 14.92,12 12,13 12,13 M 12,17 H 12.01",
        },
        [DFIconKind.Plus] = new[] { "M 12,5 V 19 M 5,12 H 19" },
        [DFIconKind.Trash] = new[]
        {
            "M 3,6 H 21 M 19,6 V 20 A 2,2 0 0 1 17,22 H 7 A 2,2 0 0 1 5,20 V 6 M 8,6 V 4 A 2,2 0 0 1 10,2 H 14 A 2,2 0 0 1 16,4 V 6",
        },
        [DFIconKind.RefreshCw] = new[]
        {
            "M 21,12 A 9,9 0 0 0 6,5.3 L 3,8 M 3,3 V 8 H 8",
            "M 3,12 A 9,9 0 0 0 18,18.7 L 21,16 M 16,16 H 21 V 21",
        },
        [DFIconKind.Upload] = new[]
        {
            "M 21,15 V 19 A 2,2 0 0 1 19,21 H 5 A 2,2 0 0 1 3,19 V 15",
            "M 17,8 L 12,3 L 7,8 M 12,3 V 15",
        },
        [DFIconKind.Download] = new[]
        {
            "M 21,15 V 19 A 2,2 0 0 1 19,21 H 5 A 2,2 0 0 1 3,19 V 15",
            "M 7,10 L 12,15 L 17,10 M 12,15 V 3",
        },
        [DFIconKind.Check] = new[] { "M 20,6 L 9,17 L 4,12" },
        [DFIconKind.CheckCircle] = new[]
        {
            "M 22,11.08 V 12 A 10,10 0 1 1 16.07,2.87",
            "M 22,4 L 12,14.01 L 9,11.01",
        },
        [DFIconKind.X] = new[] { "M 18,6 L 6,18 M 6,6 L 18,18" },
        [DFIconKind.Link] = new[]
        {
            "M 10,13 A 5,5 0 0 0 17.54,13.54 L 20.54,10.54 A 5,5 0 0 0 13.47,3.47 L 11.75,5.18",
            "M 14,11 A 5,5 0 0 0 6.46,10.46 L 3.46,13.46 A 5,5 0 0 0 10.53,20.53 L 12.24,18.82",
        },
        [DFIconKind.Image] = new[]
        {
            "M 5,3 H 19 A 2,2 0 0 1 21,5 V 19 A 2,2 0 0 1 19,21 H 5 A 2,2 0 0 1 3,19 V 5 A 2,2 0 0 1 5,3 Z",
            "M 9,10 A 1.5,1.5 0 1 0 9,7 A 1.5,1.5 0 1 0 9,10 Z",
            "M 21,15 L 16,10 L 5,21",
        },
        [DFIconKind.FileText] = new[]
        {
            "M 14,2 H 6 A 2,2 0 0 0 4,4 V 20 A 2,2 0 0 0 6,22 H 18 A 2,2 0 0 0 20,20 V 8 Z",
            "M 14,2 V 8 H 20 M 16,13 H 8 M 16,17 H 8 M 10,9 H 8",
        },
        [DFIconKind.AlignLeft] = new[] { "M 21,6 H 3 M 15,12 H 3 M 17,18 H 3" },
        [DFIconKind.Folder] = new[]
        {
            "M 4,4 H 9 L 11,7 H 20 A 2,2 0 0 1 22,9 V 18 A 2,2 0 0 1 20,20 H 4 A 2,2 0 0 1 2,18 V 6 A 2,2 0 0 1 4,4 Z",
        },
        [DFIconKind.Inbox] = new[]
        {
            "M 22,12 H 16 L 14,15 H 10 L 8,12 H 2",
            "M 5.45,5.11 L 2,12 V 18 A 2,2 0 0 0 4,20 H 20 A 2,2 0 0 0 22,18 V 12 L 18.55,5.11 A 2,2 0 0 0 16.76,4 H 7.24 A 2,2 0 0 0 5.45,5.11 Z",
        },
        [DFIconKind.Shield] = new[]
        {
            "M 12,22 C 12,22 20,18 20,12 V 5 L 12,2 L 4,5 V 12 C 4,18 12,22 12,22 Z",
        },
        [DFIconKind.Terminal] = new[] { "M 4,17 L 10,11 L 4,5 M 12,19 H 20" },
        [DFIconKind.Wifi] = new[]
        {
            "M 5,12.55 A 11,11 0 0 1 19,12.55",
            "M 8.53,16.11 A 6,6 0 0 1 15.47,16.11",
            "M 12,20 H 12.01",
        },
        [DFIconKind.ArrowLeftToLine] = new[] { "M 3,4 V 20 M 21,12 H 7 M 14,5 L 7,12 L 14,19" },
        [DFIconKind.ArrowUpToLine] = new[] { "M 4,3 H 20 M 12,21 V 7 M 5,14 L 12,7 L 19,14" },
        [DFIconKind.ArrowRight] = new[] { "M 5,12 H 19 M 12,5 L 19,12 L 12,19" },
        [DFIconKind.Send] = new[]
        {
            "M 22,2 L 11,13 M 22,2 L 15,22 L 11,13 L 2,9 Z",
        },
        [DFIconKind.Sparkles] = new[]
        {
            "M 12,3 L 14,9 L 20,11 L 14,13 L 12,19 L 10,13 L 4,11 L 10,9 Z",
        },
        [DFIconKind.AlertCircle] = new[]
        {
            "M 12,22 A 10,10 0 1 0 12,2 A 10,10 0 1 0 12,22 Z",
            "M 12,8 V 12 M 12,16 H 12.01",
        },
        [DFIconKind.ExternalLink] = new[]
        {
            "M 18,13 V 19 A 2,2 0 0 1 16,21 H 5 A 2,2 0 0 1 3,19 V 8 A 2,2 0 0 1 5,6 H 11",
            "M 15,3 H 21 V 9 M 10,14 L 21,3",
        },
        [DFIconKind.Unlink] = new[]
        {
            "M 18.84,12.25 L 20.56,10.53 A 5,5 0 0 0 13.49,3.46 L 11.77,5.18",
            "M 5.17,11.75 L 3.45,13.47 A 5,5 0 0 0 10.52,20.54 L 12.24,18.82",
            "M 8,2 V 5 M 2,8 H 5 M 16,19 V 22 M 19,16 H 22",
        },
        [DFIconKind.LayoutDock] = new[]
        {
            "M 4,4 H 20 A 2,2 0 0 1 22,6 V 18 A 2,2 0 0 1 20,20 H 4 A 2,2 0 0 1 2,18 V 6 A 2,2 0 0 1 4,4 Z",
            "M 9,4 V 20 M 15,4 V 20",
        },
        [DFIconKind.LayoutVertical] = new[]
        {
            "M 4,4 H 20 A 2,2 0 0 1 22,6 V 18 A 2,2 0 0 1 20,20 H 4 A 2,2 0 0 1 2,18 V 6 A 2,2 0 0 1 4,4 Z",
            "M 2,12 H 22",
        },
        [DFIconKind.XCircle] = new[]
        {
            "M 12,22 A 10,10 0 1 0 12,2 A 10,10 0 1 0 12,22 Z",
            "M 15,9 L 9,15 M 9,9 L 15,15",
        },
        [DFIconKind.File] = new[]
        {
            "M 14,2 H 6 A 2,2 0 0 0 4,4 V 20 A 2,2 0 0 0 6,22 H 18 A 2,2 0 0 0 20,20 V 8 Z",
            "M 14,2 V 8 H 20",
        },
        [DFIconKind.Zap] = new[] { "M 13,2 L 3,14 H 12 L 11,22 L 21,10 H 12 Z" },
        [DFIconKind.Cable] = new[]
        {
            "M 17,21 V 19 A 1,1 0 0 1 16,18 V 17 A 2,2 0 0 1 18,15 H 20 A 2,2 0 0 1 22,17 V 18 A 1,1 0 0 1 21,19 H 20",
            "M 19,15 V 6.5 A 1,1 0 0 0 12,6.5 V 17.5 A 1,1 0 0 1 5,17.5 V 9",
            "M 21,21 V 19 H 17",
            "M 3,5 H 7 V 3",
            "M 7,5 A 1,1 0 0 1 8,6 V 7 A 2,2 0 0 1 6,9 H 4 A 2,2 0 0 1 2,7 V 6 A 1,1 0 0 1 3,5 V 3",
        },
    };

    public static FrameworkElement Make(DFIconKind kind, double size = 15, Brush? brush = null, double strokeWidth = 1.85)
    {
        var canvas = new Canvas { Width = 24, Height = 24 };
        var stroke = brush ?? DFTheme.Brush("DFSecondaryTextBrush");
        var fill = kind == DFIconKind.StarFilled ? stroke : null;
        if (Paths.TryGetValue(kind, out var segments))
        {
            foreach (var d in segments)
            {
                var xaml = $"<Path xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Data='{d}' />";
                if (XamlReader.Load(xaml) is Path path)
                {
                    path.Stroke = stroke;
                    path.StrokeThickness = strokeWidth;
                    path.StrokeStartLineCap = PenLineCap.Round;
                    path.StrokeEndLineCap = PenLineCap.Round;
                    path.StrokeLineJoin = PenLineJoin.Round;
                    if (fill is not null) path.Fill = fill;
                    canvas.Children.Add(path);
                }
            }
        }
        return new Viewbox
        {
            Width = size,
            Height = size,
            Stretch = Stretch.Uniform,
            Child = canvas,
            IsHitTestVisible = false,
        };
    }
}

public static class DFTheme
{
    public static bool IsDark { get; set; }

    public static Brush Brush(string key)
    {
        var themeKey = IsDark ? "Dark" : "Light";
        foreach (var dict in Application.Current.Resources.MergedDictionaries)
        {
            if (dict.ThemeDictionaries.TryGetValue(themeKey, out var obj) &&
                obj is ResourceDictionary themeDict &&
                themeDict.TryGetValue(key, out var val) &&
                val is Brush b)
            {
                return b;
            }
        }
        if (Application.Current.Resources.TryGetValue(key, out var fallback) && fallback is Brush fb)
        {
            return fb;
        }
        return new SolidColorBrush(Colors.Gray);
    }

    public static Style? Style(string key)
    {
        foreach (var dict in Application.Current.Resources.MergedDictionaries)
        {
            if (dict.TryGetValue(key, out var val) && val is Style s) return s;
        }
        return Application.Current.Resources.TryGetValue(key, out var rootVal) && rootVal is Style rs ? rs : null;
    }

    public static void PopulateDotLattice(Canvas dotCanvas, double width, double height, double spacing = 18)
    {
        dotCanvas.Children.Clear();
        if (width <= 0 || height <= 0) return;
        var brush = Brush("DFCanvasDotBrush");
        for (double y = 12; y < height - 6; y += spacing)
        {
            for (double x = 12; x < width - 6; x += spacing)
            {
                var dot = new Ellipse
                {
                    Width = 2.2,
                    Height = 2.2,
                    Fill = brush,
                    IsHitTestVisible = false,
                };
                Canvas.SetLeft(dot, x);
                Canvas.SetTop(dot, y);
                dotCanvas.Children.Add(dot);
            }
        }
    }

    public static Border MakeKeycap(string text)
    {
        return new Border
        {
            Background = Brush("DFCardBackgroundBrush"),
            BorderBrush = Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(5),
            Padding = new Thickness(6, 2, 6, 2),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = text,
                FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                FontSize = 11,
                FontWeight = Microsoft.UI.Text.FontWeights.Medium,
                Foreground = Brush("DFSecondaryTextBrush"),
            },
        };
    }

    public static void RethemeKeycap(Border keycap)
    {
        keycap.Background = Brush("DFSubtleSurfaceBrush");
        keycap.BorderBrush = Brush("DFBorderBrush");
        if (keycap.Child is TextBlock tb) tb.Foreground = Brush("DFSecondaryTextBrush");
    }

    public static Border MakeStatusPill(string text, string dotBrushKey, string bgBrushKey, string fgBrushKey)
    {
        var panel = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            VerticalAlignment = VerticalAlignment.Center,
        };
        panel.Children.Add(new Ellipse
        {
            Width = 6.5,
            Height = 6.5,
            Fill = Brush(dotBrushKey),
            VerticalAlignment = VerticalAlignment.Center,
        });
        panel.Children.Add(new TextBlock
        {
            Text = text,
            FontSize = 11.5,
            FontWeight = Microsoft.UI.Text.FontWeights.Medium,
            Foreground = Brush(fgBrushKey),
            VerticalAlignment = VerticalAlignment.Center,
        });
        return new Border
        {
            Background = Brush(bgBrushKey),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(10, 4, 10, 4),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center,
            Child = panel,
        };
    }

    public static Brush ClipTintBrush(string kind) => Brush(kind switch
    {
        "image" => "DFClipTintImageBrush",
        "rich" or "file" => "DFClipTintRichBrush",
        "link" => "DFClipTintLinkBrush",
        _ => "DFClipTintTextBrush",
    });

    public static Brush ClipTintSoftBrush(string kind) => Brush(kind switch
    {
        "image" => "DFClipTintImageSoftBrush",
        "rich" or "file" => "DFClipTintRichSoftBrush",
        "link" => "DFClipTintLinkSoftBrush",
        _ => "DFClipTintTextSoftBrush",
    });
}
