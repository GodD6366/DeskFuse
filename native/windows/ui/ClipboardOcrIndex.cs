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
    private readonly Dictionary<string, List<ClipboardItem>> _images = new();
    private readonly Queue<string> _pending = new();
    private List<ClipboardItem>? _indexedItems;
    private int _generation;
    private bool _busy;
    private bool _failed;

    public void Update(ClipboardHistoryData history, bool enabled, Action refresh, Action<string> notify, Action<string, bool> log)
    {
        if (!enabled)
        {
            if (_indexedItems == null) return;
            foreach (var item in _indexedItems) item.OcrText = "";
            Reset();
            _failed = false;
            return;
        }

        // Favorite-only revisions reuse the same items, including in-flight OCR targets.
        if (ReferenceEquals(_indexedItems, history.Items)) return;
        _indexedItems = history.Items;
        _images.Clear();
        _pending.Clear();
        foreach (var item in history.Items)
        {
            if (item.ImagePath.Length == 0) continue;
            if (!_images.TryGetValue(item.ImagePath, out var items))
            {
                _images[item.ImagePath] = items = new();
                if (!_cache.ContainsKey(item.ImagePath)) _pending.Enqueue(item.ImagePath);
            }
            items.Add(item);
            item.OcrText = _cache.GetValueOrDefault(item.ImagePath, "");
        }
        foreach (var stale in _cache.Keys.Where(key => !_images.ContainsKey(key)).ToArray()) _cache.Remove(stale);
        if (!_busy && !_failed && _pending.Count != 0) _ = IndexAsync(refresh, notify, log);
    }

    private async Task IndexAsync(Action refresh, Action<string> notify, Action<string, bool> log)
    {
        _busy = true;
        var generation = _generation;
        Engine? engine = null;
        var indexed = false;
        var skipped = false;
        try
        {
            while (generation == _generation && _pending.Count != 0)
            {
                var batch = new List<(string, int, int)>(4);
                while (batch.Count < 4 && _pending.TryDequeue(out var pendingPath))
                {
                    // A history update may requeue the batch currently being recognized.
                    if (_cache.ContainsKey(pendingPath)) continue;
                    var item = _images[pendingPath][0];
                    batch.Add((pendingPath, item.ImageWidth, item.ImageHeight));
                }
                if (batch.Count == 0) break;
                Dictionary<string, string> results;
                try
                {
                    results = await Task.Run(() =>
                    {
                        engine ??= new Engine(Path.Combine(AppContext.BaseDirectory, "tessdata"), "chi_sim+eng");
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
                if (generation != _generation) break;
                foreach (var (path, text) in results)
                {
                    if (!_images.TryGetValue(path, out var items)) continue;
                    _cache[path] = text;
                    foreach (var item in items) item.OcrText = text;
                }
                indexed = true;
                refresh();
            }
        }
        finally
        {
            if (engine != null) await Task.Run(engine.Dispose);
            _busy = false;
            if (indexed && !_failed && generation == _generation) log(skipped ? "index-partial" : "index-complete", skipped);
            if (!_failed && _pending.Count != 0) _ = IndexAsync(refresh, notify, log);
        }
    }

    public void Dispose() => Reset();

    private void Reset()
    {
        ++_generation;
        _indexedItems = null;
        _images.Clear();
        _pending.Clear();
        _cache.Clear();
    }
}
