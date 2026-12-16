using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using TesseractOCR;

namespace DeskFuse.Windows;

// The UI owns the live history and index. Only immutable image descriptors cross
// to the worker. Never add recognized text to the clipboard or sync payload.
internal sealed class ClipboardOcrIndex : IDisposable
{
    private readonly Dictionary<string, string> _cache = new();
    private ClipboardHistoryData? _history;
    private int _generation;
    private bool _busy;
    private bool _failed;

    public void Update(ClipboardHistoryData history, bool enabled, Action refresh, Action<string> notify, Action<string, bool> log)
    {
        _history = enabled ? history : null;
        if (!enabled)
        {
            Reset();
            foreach (var item in history.Items) item.OcrText = "";
            _failed = false;
            return;
        }

        var paths = new HashSet<string>();
        foreach (var item in history.Items)
        {
            if (item.ImagePath.Length == 0) continue;
            paths.Add(item.ImagePath);
            item.OcrText = _cache.GetValueOrDefault(item.ImagePath, "");
        }
        foreach (var stale in _cache.Keys.Where(key => !paths.Contains(key)).ToArray()) _cache.Remove(stale);
        if (!_busy && !_failed && paths.Count > _cache.Count) _ = IndexAsync(refresh, notify, log);
    }

    private async Task IndexAsync(Action refresh, Action<string> notify, Action<string, bool> log)
    {
        _busy = true;
        var indexed = false;
        var skipped = false;
        try
        {
            while (_history is not null)
            {
                var generation = _generation;
                var batch = _history.Items.Where(i => i.ImagePath.Length > 0 && !_cache.ContainsKey(i.ImagePath))
                    .Take(4).Select(i => (i.ImagePath, i.ImageWidth, i.ImageHeight)).ToArray();
                if (batch.Length == 0) return;
                Dictionary<string, string> results;
                try
                {
                    results = await Task.Run(() =>
                    {
                        using var engine = new Engine(Path.Combine(AppContext.BaseDirectory, "tessdata"), "chi_sim+eng");
                        var text = new Dictionary<string, string>();
                        foreach (var (path, width, height) in batch)
                        {
                            text[path] = "";
                            if (width <= 0 || height <= 0 || (long)width * height > 16_000_000) continue;
                            try
                            {
                                using var image = TesseractOCR.Pix.Image.LoadFromFile(path);
                                using var page = engine.Process(image);
                                var recognized = page.Text.Trim();
                                // Tesseract can insert spaces between adjacent Han characters.
                                text[path] = Regex.Replace(recognized[..Math.Min(16384, recognized.Length)],
                                    @"(?<=[\u3400-\u9FFF])\s+(?=[\u3400-\u9FFF])", "");
                            }
                            catch (Exception) { skipped = true; }
                        }
                        return text;
                    });
                }
                catch (Exception)
                {
                    if (_generation != generation) continue;
                    _failed = true;
                    log("engine-failed", true);
                    notify("无法加载图片识别组件，请检查 x64 Visual C++ 运行库和识别模型后重新开启。");
                    return;
                }
                if (generation != _generation || _history is null) continue;
                foreach (var item in _history.Items)
                {
                    if (results.TryGetValue(item.ImagePath, out var text))
                        item.OcrText = _cache[item.ImagePath] = text;
                }
                indexed = true;
                refresh();
            }
        }
        finally
        {
            _busy = false;
            if (indexed && !_failed && _history is not null) log(skipped ? "index-partial" : "index-complete", skipped);
        }
    }

    public void Dispose() => Reset();

    private void Reset()
    {
        ++_generation;
        _history = null;
        _cache.Clear();
    }
}
