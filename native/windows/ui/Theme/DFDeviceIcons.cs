using System;
using System.Collections.Generic;
using System.IO;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;

namespace DeskFuse.Windows;

/// <summary>
/// Resolves studio hardware product icons matching macOS DeviceProductIconView.
/// </summary>
public static class DFDeviceIcons
{
    private static readonly Dictionary<string, BitmapImage> Cache = new(StringComparer.OrdinalIgnoreCase);

    public static string ResolveAssetFileName(string? displayName, bool preferWindows = false)
    {
        if (preferWindows) return "windows-pc.png";

        var raw = (displayName ?? "").Trim();
        var value = raw.ToLowerInvariant().Replace('-', ' ').Replace('_', ' ').Replace('.', ' ');
        var tokens = TokenizeAscii(value);

        if (value.Contains("macbook") || tokens.Contains("mbp") || tokens.Contains("mba"))
            return "macbook-pro.png";
        if (value.Contains("mac mini") || value.Contains("macmini") || tokens.Contains("mini"))
            return "mac-mini.png";
        if (value.Contains("mac studio") || value.Contains("macstudio") || value.Contains("mac pro") || value.Contains("macpro"))
            return "mac-studio.png";
        if (value.Contains("imac"))
            return "imac.png";
        if (value.Contains("windows") || value.Contains("desktop") || value.Contains("台式") ||
            tokens.Contains("pc") || tokens.Contains("win"))
            return "windows-pc.png";
        if (value.Contains("mac"))
            return "macbook-pro.png";

        return "windows-pc.png";
    }

    public static BitmapImage? LoadBitmap(string fileName)
    {
        if (Cache.TryGetValue(fileName, out var existing)) return existing;
        try
        {
            var fullPath = System.IO.Path.Combine(AppContext.BaseDirectory, "Assets", "Devices", fileName);
            if (!File.Exists(fullPath)) return null;
            var bmp = new BitmapImage(new Uri(fullPath));
            Cache[fileName] = bmp;
            return bmp;
        }
        catch
        {
            return null;
        }
    }

    public static FrameworkElement Create(
        string? displayName,
        double size,
        bool preferWindows = false,
        Brush? statusDotBrush = null)
    {
        var fileName = ResolveAssetFileName(displayName, preferWindows);
        var bmp = LoadBitmap(fileName);

        var grid = new Grid
        {
            Width = size,
            Height = size,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };

        if (bmp is not null)
        {
            grid.Children.Add(new Image
            {
                Source = bmp,
                Width = size,
                Height = size,
                Stretch = Stretch.Uniform,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            });
        }
        else
        {
            grid.Children.Add(DFIcons.Make(
                preferWindows ? DFIconKind.Monitor : DFIconKind.Laptop,
                size * 0.56,
                DFTheme.Brush("DFSecondaryTextBrush")));
        }

        if (statusDotBrush is not null)
        {
            var dotSize = Math.Min(12.0, Math.Max(7.0, size * 0.14));
            var ring = size >= 64 ? 2.0 : 1.5;
            var dot = new Border
            {
                Width = dotSize + ring * 2,
                Height = dotSize + ring * 2,
                CornerRadius = new CornerRadius((dotSize + ring * 2) / 2.0),
                Background = DFTheme.Brush("DFCardBackgroundBrush"),
                Padding = new Thickness(ring),
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Bottom,
                Margin = new Thickness(0, 0, -1, -1),
                Child = new Ellipse
                {
                    Width = dotSize,
                    Height = dotSize,
                    Fill = statusDotBrush,
                },
            };
            grid.Children.Add(dot);
        }

        return grid;
    }

    /// <summary>
    /// Renders the macOS RouteLatencyBars meter: four bars, tinted green/yellow/red by
    /// LinkLatency so link quality reads without parsing the number.
    /// </summary>
    public static FrameworkElement CreateLatencyBars(long? rttMs, bool active, double scale = 1.0)
    {
        int level = active ? LinkLatency.Level(rttMs) : 0;
        var tint = DFTheme.Brush(LinkLatency.TintBrushKey(level));
        var muted = DFTheme.Brush("DFTertiaryTextBrush");
        var mutedColor = muted is SolidColorBrush scb ? scb.Color : Colors.Gray;
        var panel = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 2 * scale,
            VerticalAlignment = VerticalAlignment.Bottom,
            Height = 16 * scale,
        };
        for (int bar = 1; bar <= 4; bar++)
        {
            double w = 3 * scale;
            double h = (4 + bar * 3) * scale;
            panel.Children.Add(new Border
            {
                Width = w,
                Height = h,
                CornerRadius = new CornerRadius(w / 2.0),
                Background = bar <= level
                    ? tint
                    : new SolidColorBrush(mutedColor) { Opacity = 0.35 },
                VerticalAlignment = VerticalAlignment.Bottom,
            });
        }
        return panel;
    }

    private static HashSet<string> TokenizeAscii(string value)
    {
        var result = new HashSet<string>(StringComparer.Ordinal);
        int start = -1;
        for (int i = 0; i < value.Length; i++)
        {
            char c = value[i];
            bool isAlphaNum = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9');
            if (isAlphaNum)
            {
                if (start < 0) start = i;
            }
            else if (start >= 0)
            {
                result.Add(value[start..i]);
                start = -1;
            }
        }
        if (start >= 0) result.Add(value[start..]);
        return result;
    }
}
