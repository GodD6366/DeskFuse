using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace DeskFuse.Windows;

/// <summary>
/// Manages periodic 12-hour update checks (GitHub Releases primary, deskfuse.godd.cc fallback),
/// SHA-256 + build-info.json + release.json verification, and verified NSIS installer download & handoff.
/// </summary>
public sealed class WindowsUpdateService : IDisposable
{
    public static readonly TimeSpan DefaultCheckInterval = TimeSpan.FromHours(12);
    public static readonly TimeSpan DefaultInitialDelay = TimeSpan.FromSeconds(3);
    public static readonly TimeSpan DefaultWakeSettleDelay = TimeSpan.FromSeconds(5);

    private const string ReleaseRepository = "GodD6366/DeskFuse";
    private const string GitHubReleasesApiUrl = "https://api.github.com/repos/" + ReleaseRepository + "/releases?per_page=10";
    private const string FallbackFeedUrl = "https://deskfuse.godd.cc/api/releases.json";
    private const string FallbackReleasesBaseUrl = "https://deskfuse.godd.cc/api/releases";
    private const string WindowsInstallerAssetName = "DeskFuse-windows-x64-setup.exe";
    private const string WindowsTargetName = "win-x64";
    private const long MaxMetadataBytes = 256 * 1024;
    private const long MaxFeedBytes = 2 * 1024 * 1024;
    private const ulong MaxPackageBytes = 512UL * 1024 * 1024;

    private readonly object _gate = new();
    private readonly HttpClient _http;
    private readonly string _updateRoot;
    private readonly string _quarantinePath;
    private readonly string _dismissedPath;
    private readonly ReleaseVersion _currentRelease;
    private readonly TimeSpan _checkInterval;
    private readonly TimeSpan _initialDelay;
    private readonly TimeSpan _wakeSettleDelay;

    private CancellationTokenSource? _lifecycleCts;
    private CancellationTokenSource? _wakeCts;
    private CancellationTokenSource? _installCts;
    private bool _started;
    private bool _disposed;

    private WindowsUpdatePhase _phase = WindowsUpdatePhase.Idle;
    private bool _isBackgroundChecking;
    private bool _lastFailureWasInstall;
    private VerifiedWindowsOffer? _offer;
    private DateTimeOffset? _lastCheckedAt;
    private DateTimeOffset? _lastCheckAttemptUtc;
    private string? _statusNote;
    private string? _errorMessage;
    private ulong _receivedBytes;
    private ulong _totalBytes;
    private string? _dismissedReleaseId;
    private HashSet<string> _quarantinedIds = new(StringComparer.OrdinalIgnoreCase);

    public event Action<WindowsUpdateSnapshot>? StateChanged;

    public WindowsUpdateService(
        TimeSpan? checkInterval = null,
        TimeSpan? initialDelay = null,
        TimeSpan? wakeSettleDelay = null)
    {
        _checkInterval = checkInterval ?? DefaultCheckInterval;
        _initialDelay = initialDelay ?? DefaultInitialDelay;
        _wakeSettleDelay = wakeSettleDelay ?? DefaultWakeSettleDelay;

        _updateRoot = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "DeskFuse",
            "updates");
        _quarantinePath = Path.Combine(_updateRoot, "quarantined.json");
        _dismissedPath = Path.Combine(_updateRoot, "dismissed-release.txt");
        _currentRelease = ReadCurrentRelease();
        _quarantinedIds = LoadQuarantinedIds();
        _dismissedReleaseId = LoadDismissedReleaseId();

        var handler = new HttpClientHandler
        {
            AllowAutoRedirect = true,
            MaxAutomaticRedirections = 5,
        };
        _http = new HttpClient(handler)
        {
            Timeout = TimeSpan.FromMinutes(10),
        };
        _http.DefaultRequestHeaders.UserAgent.ParseAdd("DeskFuse-Windows-Updater/2.0");
        _http.DefaultRequestHeaders.Accept.Add(new MediaTypeWithQualityHeaderValue("application/vnd.github+json"));
    }

    public WindowsUpdateSnapshot GetSnapshot()
    {
        lock (_gate)
        {
            return BuildSnapshotLocked();
        }
    }

    public void Start()
    {
        lock (_gate)
        {
            if (_started || _disposed) return;
            _started = true;
            _lifecycleCts = new CancellationTokenSource();
        }
        CleanupStaleDownloads();
        var ct = _lifecycleCts.Token;
        _ = Task.Run(() => PeriodicLoopAsync(ct), ct);
    }

    public void NotifySystemResume()
    {
        CancellationToken lifecycleToken;
        CancellationTokenSource wakeCts;
        lock (_gate)
        {
            if (!_started || _disposed || _lifecycleCts is null) return;
            _wakeCts?.Cancel();
            _wakeCts?.Dispose();
            lifecycleToken = _lifecycleCts.Token;
            _wakeCts = CancellationTokenSource.CreateLinkedTokenSource(lifecycleToken);
            wakeCts = _wakeCts;
        }

        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(_wakeSettleDelay, wakeCts.Token).ConfigureAwait(false);
                if (IsScheduledCheckDue())
                {
                    await CheckForUpdatesAsync(userInitiated: false, wakeCts.Token).ConfigureAwait(false);
                }
            }
            catch (OperationCanceledException) { }
        }, wakeCts.Token);
    }

    public void DismissSidebarCard()
    {
        WindowsUpdateSnapshot? snapshot = null;
        string? toPersist = null;
        lock (_gate)
        {
            if (IsInstallActiveLocked()) return;
            if (_phase == WindowsUpdatePhase.Failed)
            {
                _phase = WindowsUpdatePhase.Idle;
                _lastFailureWasInstall = false;
                _errorMessage = null;
            }
            if (_offer is not null && HasNewerOfferLocked(_offer))
            {
                _dismissedReleaseId = _offer.Release.NormalizedReleaseId;
                toPersist = _dismissedReleaseId;
            }
            snapshot = BuildSnapshotLocked();
        }
        if (toPersist is not null)
        {
            SaveDismissedReleaseId(toPersist);
        }
        if (snapshot is not null)
        {
            StateChanged?.Invoke(snapshot);
        }
    }

    public async Task CheckForUpdatesAsync(bool userInitiated = true, CancellationToken cancellationToken = default)
    {
        string? previousOfferId;
        lock (_gate)
        {
            if (_disposed || IsBusyLocked() || _isBackgroundChecking) return;
            _lastCheckAttemptUtc = DateTimeOffset.UtcNow;
            previousOfferId = _offer?.Release.NormalizedReleaseId;
            if (userInitiated)
            {
                _dismissedReleaseId = null;
                _lastFailureWasInstall = false;
                _errorMessage = null;
                _statusNote = null;
                _phase = WindowsUpdatePhase.Checking;
            }
            else
            {
                _isBackgroundChecking = true;
            }
        }
        if (userInitiated)
        {
            ClearDismissedReleaseId();
            EmitState();
        }

        try
        {
            using var linked = CreateLinkedLifecycleToken(cancellationToken);
            var latest = await FetchAndVerifyLatestAsync(linked.Token).ConfigureAwait(false);
            lock (_gate)
            {
                _lastCheckedAt = DateTimeOffset.Now;
                _offer = latest;
                if (userInitiated)
                {
                    _phase = WindowsUpdatePhase.Idle;
                    _errorMessage = null;
                }
                else if (_phase == WindowsUpdatePhase.Failed &&
                         (!_lastFailureWasInstall || !string.Equals(latest?.Release.NormalizedReleaseId, previousOfferId, StringComparison.OrdinalIgnoreCase)))
                {
                    _phase = WindowsUpdatePhase.Idle;
                    _lastFailureWasInstall = false;
                    _errorMessage = null;
                }

                if (latest is not null)
                {
                    if (_quarantinedIds.Contains(latest.Release.NormalizedReleaseId))
                    {
                        if (userInitiated)
                        {
                            _statusNote = $"版本 {latest.Release.DisplayLabel} 上次校验失败，已跳过";
                        }
                    }
                    else if (!latest.Release.IsNewerThan(_currentRelease))
                    {
                        if (userInitiated)
                        {
                            _statusNote = "已是最新版本";
                        }
                    }
                    else
                    {
                        _statusNote = $"发现新版本 {latest.VersionText}";
                    }
                }
                else if (userInitiated)
                {
                    _statusNote = "暂未找到适用于 Windows x64 的公开安装包";
                }
            }
        }
        catch (OperationCanceledException)
        {
            lock (_gate)
            {
                if (userInitiated && _phase == WindowsUpdatePhase.Checking)
                {
                    _phase = WindowsUpdatePhase.Idle;
                }
            }
        }
        catch (Exception ex)
        {
            lock (_gate)
            {
                if (userInitiated)
                {
                    _lastFailureWasInstall = false;
                    _phase = WindowsUpdatePhase.Failed;
                    _errorMessage = ex.Message;
                }
            }
        }
        finally
        {
            lock (_gate)
            {
                if (!userInitiated)
                {
                    _isBackgroundChecking = false;
                }
            }
            EmitState();
        }
    }

    public void StartInstall(Action requestAppExit)
    {
        VerifiedWindowsOffer? offer;
        CancellationTokenSource installCts;
        lock (_gate)
        {
            if (_disposed || IsBusyLocked() || _offer is null) return;
            offer = _offer;
            if (_quarantinedIds.Contains(offer.Release.NormalizedReleaseId))
            {
                _lastFailureWasInstall = true;
                _phase = WindowsUpdatePhase.Failed;
                _errorMessage = "该版本上次校验失败，请等待后续版本或手动下载安装。";
                EmitStateLockedAndRelease();
                return;
            }
            if (!offer.Release.IsNewerThan(_currentRelease))
            {
                _lastFailureWasInstall = true;
                _phase = WindowsUpdatePhase.Failed;
                _errorMessage = "当前已安装不低于该版本的 DeskFuse。";
                EmitStateLockedAndRelease();
                return;
            }

            _installCts?.Cancel();
            _installCts?.Dispose();
            _installCts = _lifecycleCts is not null
                ? CancellationTokenSource.CreateLinkedTokenSource(_lifecycleCts.Token)
                : new CancellationTokenSource();
            installCts = _installCts;

            _lastFailureWasInstall = false;
            _errorMessage = null;
            _statusNote = null;
            _receivedBytes = 0;
            _totalBytes = offer.Size;
            _phase = WindowsUpdatePhase.Downloading;
        }
        EmitState();

        _ = Task.Run(() => DownloadVerifyAndLaunchAsync(offer, requestAppExit, installCts.Token), installCts.Token);
    }

    public void CancelActiveUpdate()
    {
        lock (_gate)
        {
            if (_phase == WindowsUpdatePhase.LaunchingInstaller) return;
            _installCts?.Cancel();
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            _wakeCts?.Cancel();
            _wakeCts?.Dispose();
            _wakeCts = null;
            _installCts?.Cancel();
            _installCts?.Dispose();
            _installCts = null;
            _lifecycleCts?.Cancel();
            _lifecycleCts?.Dispose();
            _lifecycleCts = null;
        }
        _http.Dispose();
    }

    // MARK: - Periodic 12-Hour Scheduler

    private async Task PeriodicLoopAsync(CancellationToken ct)
    {
        try
        {
            await Task.Delay(_initialDelay, ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            return;
        }

        while (!ct.IsCancellationRequested)
        {
            if (IsScheduledCheckDue())
            {
                await CheckForUpdatesAsync(userInitiated: false, ct).ConfigureAwait(false);
            }
            var delay = TimeUntilNextScheduledCheck();
            try
            {
                await Task.Delay(delay, ct).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return;
            }
        }
    }

    private bool IsScheduledCheckDue()
    {
        lock (_gate)
        {
            if (_disposed || IsBusyLocked() || _isBackgroundChecking) return false;
            if (_lastCheckAttemptUtc is null) return true;
            return DateTimeOffset.UtcNow - _lastCheckAttemptUtc.Value >= _checkInterval;
        }
    }

    private TimeSpan TimeUntilNextScheduledCheck()
    {
        lock (_gate)
        {
            if (_lastCheckAttemptUtc is null) return _checkInterval;
            var elapsed = DateTimeOffset.UtcNow - _lastCheckAttemptUtc.Value;
            if (elapsed < TimeSpan.Zero) elapsed = TimeSpan.Zero;
            var remaining = _checkInterval - elapsed;
            if (remaining > TimeSpan.FromMilliseconds(50))
            {
                return remaining;
            }
            var retry = TimeSpan.FromSeconds(60);
            return retry < _checkInterval ? retry : _checkInterval;
        }
    }

    // MARK: - GitHub Primary + Fallback Mirror Verification

    private async Task<VerifiedWindowsOffer?> FetchAndVerifyLatestAsync(CancellationToken ct)
    {
        var releases = await FetchReleaseListWithFallbackAsync(ct).ConfigureAwait(false);
        var selected = SelectCandidate(releases);
        if (selected is null) return null;

        var (releaseEntry, asset) = selected.Value;
        var tag = releaseEntry.TagName;
        var sha256Data = await FetchMetadataWithFallbackAsync(tag, "SHA256SUMS", 64 * 1024, ct).ConfigureAwait(false);
        var releaseData = await FetchMetadataWithFallbackAsync(tag, "release.json", 64 * 1024, ct).ConfigureAwait(false);
        var buildInfoData = await FetchMetadataWithFallbackAsync(tag, "build-info.json", MaxMetadataBytes, ct).ConfigureAwait(false);

        var sumsText = Encoding.UTF8.GetString(sha256Data);
        var sums = ParseSha256Sums(sumsText, new[] { asset.Name, "release.json", "build-info.json" });

        if (!string.Equals(Sha256Hex(releaseData), sums["release.json"], StringComparison.Ordinal))
        {
            throw new InvalidOperationException("release.json 哈希校验不匹配");
        }
        if (!string.Equals(Sha256Hex(buildInfoData), sums["build-info.json"], StringComparison.Ordinal))
        {
            throw new InvalidOperationException("build-info.json 哈希校验不匹配");
        }

        var release = JsonSerializer.Deserialize<ReleaseVersion>(releaseData)
            ?? throw new InvalidOperationException("发布清单 release.json 无法解析");
        if (!release.IsValid)
        {
            throw new InvalidOperationException("发布清单 release.json 内容无效");
        }
        var expectedTag = "v" + release.Version;
        if (!string.Equals(tag, expectedTag, StringComparison.Ordinal))
        {
            throw new InvalidOperationException($"发布标签 {tag} 与版本 {expectedTag} 不一致");
        }

        var buildInfo = JsonSerializer.Deserialize<BuildInfoDto>(buildInfoData)
            ?? throw new InvalidOperationException("build-info.json 无法解析");
        if (buildInfo.Release is null || !buildInfo.Release.Equals(release))
        {
            throw new InvalidOperationException("build-info.json 与 release.json 版本不一致");
        }

        var target = buildInfo.Targets?.FirstOrDefault(t =>
            string.Equals(t.Asset, asset.Name, StringComparison.Ordinal) &&
            string.Equals(t.Target, WindowsTargetName, StringComparison.Ordinal));
        if (target is null)
        {
            throw new InvalidOperationException("build-info.json 缺少 win-x64 目标记录");
        }
        var expectedHash = sums[asset.Name];
        if (!string.Equals((target.Sha256 ?? "").Trim().ToLowerInvariant(), expectedHash, StringComparison.Ordinal))
        {
            throw new InvalidOperationException("build-info.json 与 SHA256SUMS 哈希不一致");
        }

        var downloadUrl = !string.IsNullOrWhiteSpace(asset.BrowserDownloadUrl)
            ? asset.BrowserDownloadUrl!
            : $"https://github.com/{ReleaseRepository}/releases/download/{tag}/{asset.Name}";
        if (!downloadUrl.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidOperationException("安装包下载地址不是 HTTPS");
        }

        var pageUrl = !string.IsNullOrWhiteSpace(releaseEntry.HtmlUrl)
            ? releaseEntry.HtmlUrl!
            : $"https://github.com/{ReleaseRepository}/releases/tag/{tag}";
        var signed = string.Equals(target.Authenticode, "Valid", StringComparison.OrdinalIgnoreCase) ||
                     string.Equals(target.Signing, "authenticode", StringComparison.OrdinalIgnoreCase);

        return new VerifiedWindowsOffer(
            TagName: tag,
            Release: release,
            ReleaseTitle: releaseEntry.Name ?? "",
            ReleaseNotes: releaseEntry.Body ?? "",
            PublishedAt: releaseEntry.PublishedAt,
            ReleasePageUrl: pageUrl,
            InstallerUrl: downloadUrl,
            InstallerName: asset.Name,
            Size: asset.Size,
            Sha256: expectedHash,
            AuthenticodeSigned: signed);
    }

    private async Task<List<ReleaseEntryDto>> FetchReleaseListWithFallbackAsync(CancellationToken ct)
    {
        string githubFailure;
        try
        {
            var data = await FetchHttpsBytesAsync(GitHubReleasesApiUrl, MaxFeedBytes, TimeSpan.FromSeconds(20), ct).ConfigureAwait(false);
            var decoded = JsonSerializer.Deserialize<List<ReleaseEntryDto>>(data);
            if (decoded is { Count: > 0 })
            {
                return decoded;
            }
            githubFailure = "GitHub 返回空发布列表";
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex)
        {
            githubFailure = ex.Message;
        }

        try
        {
            var data = await FetchHttpsBytesAsync(FallbackFeedUrl, MaxFeedBytes, TimeSpan.FromSeconds(20), ct).ConfigureAwait(false);
            var decoded = JsonSerializer.Deserialize<List<ReleaseEntryDto>>(data);
            if (decoded is { Count: > 0 })
            {
                return decoded;
            }
            throw new InvalidOperationException("更新检查失败：GitHub 与独立镜像均返回空列表");
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex)
        {
            throw new InvalidOperationException($"更新检查失败：GitHub（{githubFailure}）；独立站点（{ex.Message}）", ex);
        }
    }

    private async Task<byte[]> FetchMetadataWithFallbackAsync(string tag, string assetName, long maxBytes, CancellationToken ct)
    {
        var primary = $"https://github.com/{ReleaseRepository}/releases/download/{tag}/{assetName}";
        try
        {
            return await FetchHttpsBytesAsync(primary, maxBytes, TimeSpan.FromSeconds(20), ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch
        {
            var fallback = $"{FallbackReleasesBaseUrl}/{tag}/{assetName}";
            return await FetchHttpsBytesAsync(fallback, maxBytes, TimeSpan.FromSeconds(20), ct).ConfigureAwait(false);
        }
    }

    private async Task<byte[]> FetchHttpsBytesAsync(string url, long maxBytes, TimeSpan timeout, CancellationToken ct)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) ||
            !string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidOperationException("仅允许 HTTPS 更新请求");
        }

        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeoutCts.CancelAfter(timeout);

        using var response = await _http.GetAsync(uri, HttpCompletionOption.ResponseHeadersRead, timeoutCts.Token).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            throw new InvalidOperationException($"更新服务器响应异常（HTTP {(int)response.StatusCode}）");
        }
        var finalUri = response.RequestMessage?.RequestUri;
        if (finalUri is null || !string.Equals(finalUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidOperationException("更新请求重定向脱离 HTTPS");
        }

        await using var stream = await response.Content.ReadAsStreamAsync(timeoutCts.Token).ConfigureAwait(false);
        using var ms = new MemoryStream();
        var buffer = new byte[16 * 1024];
        long total = 0;
        while (true)
        {
            var read = await stream.ReadAsync(buffer, timeoutCts.Token).ConfigureAwait(false);
            if (read == 0) break;
            total += read;
            if (total > maxBytes)
            {
                throw new InvalidOperationException("更新元数据超过大小限制");
            }
            ms.Write(buffer, 0, read);
        }
        return ms.ToArray();
    }

    private static (ReleaseEntryDto Release, ReleaseAssetDto Asset)? SelectCandidate(List<ReleaseEntryDto> releases)
    {
        (ReleaseEntryDto Release, SemanticVersion SemVer, ReleaseAssetDto Asset)? best = null;
        foreach (var entry in releases)
        {
            if (entry.Draft || string.IsNullOrWhiteSpace(entry.TagName)) continue;
            var versionStr = entry.TagName.StartsWith("v", StringComparison.Ordinal)
                ? entry.TagName[1..]
                : entry.TagName;
            if (!SemanticVersion.TryParse(versionStr, out var semver)) continue;

            var uploaded = (entry.Assets ?? new List<ReleaseAssetDto>())
                .Where(a => string.IsNullOrEmpty(a.State) || string.Equals(a.State, "uploaded", StringComparison.OrdinalIgnoreCase))
                .ToList();
            var names = new HashSet<string>(uploaded.Select(a => a.Name), StringComparer.Ordinal);
            if (!names.Contains("SHA256SUMS") || !names.Contains("release.json") || !names.Contains("build-info.json"))
            {
                continue;
            }
            var installer = uploaded.FirstOrDefault(a =>
                string.Equals(a.Name, WindowsInstallerAssetName, StringComparison.Ordinal) &&
                a.Size > 0 &&
                a.Size <= MaxPackageBytes);
            if (installer is null) continue;

            if (best is null || semver.CompareTo(best.Value.SemVer) > 0)
            {
                best = (entry, semver, installer);
            }
        }
        return best is null ? null : (best.Value.Release, best.Value.Asset);
    }

    private static Dictionary<string, string> ParseSha256Sums(string text, IEnumerable<string> requiredFiles)
    {
        var required = new HashSet<string>(requiredFiles, StringComparer.Ordinal);
        var map = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var rawLine in text.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
        {
            var sepIdx = rawLine.IndexOf("  ", StringComparison.Ordinal);
            if (sepIdx < 0)
            {
                throw new InvalidOperationException("SHA256SUMS 格式无效");
            }
            var hash = rawLine[..sepIdx].Trim();
            var name = rawLine[(sepIdx + 2)..].Trim();
            if (!IsValidSha256Hex(hash))
            {
                throw new InvalidOperationException("SHA256SUMS 哈希无效");
            }
            if (name.Contains('/') || name.Contains('\\') || name.Contains("..", StringComparison.Ordinal))
            {
                throw new InvalidOperationException("SHA256SUMS 包含无效路径");
            }
            if (!required.Contains(name)) continue;
            if (map.ContainsKey(name))
            {
                throw new InvalidOperationException("SHA256SUMS 存在重复条目");
            }
            map[name] = hash;
        }
        foreach (var req in required)
        {
            if (!map.ContainsKey(req))
            {
                throw new InvalidOperationException($"SHA256SUMS 缺少必要文件：{req}");
            }
        }
        return map;
    }

    private static bool IsValidSha256Hex(string hex)
    {
        if (hex.Length != 64) return false;
        foreach (var ch in hex)
        {
            bool ok = (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f');
            if (!ok) return false;
        }
        return true;
    }

    // MARK: - Standard Verified Download & Installer Launch

    private async Task DownloadVerifyAndLaunchAsync(VerifiedWindowsOffer offer, Action requestAppExit, CancellationToken ct)
    {
        var downloadsDir = Path.Combine(_updateRoot, "downloads");
        Directory.CreateDirectory(downloadsDir);
        var finalPath = Path.Combine(downloadsDir, offer.InstallerName);
        var partPath = finalPath + ".part";
        TryDeleteFile(partPath);

        try
        {
            if (!Uri.TryCreate(offer.InstallerUrl, UriKind.Absolute, out var uri) ||
                !string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
            {
                throw new InvalidOperationException("更新下载地址不是有效 HTTPS");
            }
            if (offer.Size == 0 || offer.Size > MaxPackageBytes)
            {
                throw new InvalidOperationException("安装包大小无效");
            }

            using var response = await _http.GetAsync(uri, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
            if (!response.IsSuccessStatusCode)
            {
                throw new InvalidOperationException($"更新安装包下载失败（HTTP {(int)response.StatusCode}）");
            }
            var finalUri = response.RequestMessage?.RequestUri;
            if (finalUri is null || !string.Equals(finalUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
            {
                throw new InvalidOperationException("更新下载重定向脱离 HTTPS");
            }

            ulong received = 0;
            ulong lastReported = 0;
            await using (var remoteStream = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false))
            await using (var fileStream = new FileStream(partPath, FileMode.Create, FileAccess.Write, FileShare.None, 64 * 1024, useAsync: true))
            {
                var buffer = new byte[64 * 1024];
                while (true)
                {
                    var read = await remoteStream.ReadAsync(buffer, ct).ConfigureAwait(false);
                    if (read == 0) break;
                    await fileStream.WriteAsync(buffer.AsMemory(0, read), ct).ConfigureAwait(false);
                    received += (ulong)read;
                    if (received > offer.Size)
                    {
                        throw new InvalidOperationException("下载的安装包超过预期大小");
                    }
                    if (received - lastReported >= 256 * 1024)
                    {
                        lastReported = received;
                        UpdateDownloadProgress(received, offer.Size);
                    }
                }
                await fileStream.FlushAsync(ct).ConfigureAwait(false);
            }
            UpdateDownloadProgress(received, offer.Size);
            ct.ThrowIfCancellationRequested();

            lock (_gate)
            {
                _phase = WindowsUpdatePhase.Verifying;
            }
            EmitState();

            var fileInfo = new FileInfo(partPath);
            if ((ulong)fileInfo.Length != offer.Size)
            {
                QuarantineRelease(offer.Release.NormalizedReleaseId);
                throw new InvalidOperationException("下载的安装包大小与校验清单不一致");
            }

            string actualHash;
            await using (var verifyStream = new FileStream(partPath, FileMode.Open, FileAccess.Read, FileShare.Read, 64 * 1024, useAsync: true))
            {
                var hashBytes = await SHA256.HashDataAsync(verifyStream, ct).ConfigureAwait(false);
                actualHash = Convert.ToHexString(hashBytes).ToLowerInvariant();
            }
            if (!string.Equals(actualHash, offer.Sha256, StringComparison.Ordinal))
            {
                QuarantineRelease(offer.Release.NormalizedReleaseId);
                throw new InvalidOperationException("安装包 SHA-256 校验失败，已中止安装");
            }

            ct.ThrowIfCancellationRequested();
            File.Move(partPath, finalPath, overwrite: true);

            lock (_gate)
            {
                _phase = WindowsUpdatePhase.LaunchingInstaller;
            }
            EmitState();

            Process.Start(new ProcessStartInfo
            {
                FileName = finalPath,
                UseShellExecute = true,
                WorkingDirectory = downloadsDir,
            });

            requestAppExit();
        }
        catch (OperationCanceledException)
        {
            TryDeleteFile(partPath);
            lock (_gate)
            {
                _phase = WindowsUpdatePhase.Idle;
                _lastFailureWasInstall = false;
                _errorMessage = null;
                _statusNote = "已取消更新下载";
            }
            EmitState();
        }
        catch (Exception ex)
        {
            TryDeleteFile(partPath);
            lock (_gate)
            {
                _lastFailureWasInstall = true;
                _phase = WindowsUpdatePhase.Failed;
                _errorMessage = ex.Message;
            }
            EmitState();
        }
    }

    private void UpdateDownloadProgress(ulong received, ulong total)
    {
        lock (_gate)
        {
            if (_phase != WindowsUpdatePhase.Downloading) return;
            _receivedBytes = received;
            _totalBytes = total;
        }
        EmitState();
    }

    // MARK: - Local Version, Quarantine & Persistence Helpers

    private static ReleaseVersion ReadCurrentRelease()
    {
        try
        {
            var releasePath = Path.Combine(AppContext.BaseDirectory, "release.json");
            if (File.Exists(releasePath))
            {
                var json = File.ReadAllText(releasePath, Encoding.UTF8);
                var parsed = JsonSerializer.Deserialize<ReleaseVersion>(json);
                if (parsed is not null && parsed.IsValid)
                {
                    return parsed;
                }
            }
        }
        catch { }

        var info = typeof(App).Assembly
            .GetCustomAttributes(typeof(AssemblyInformationalVersionAttribute), false)
            .OfType<AssemblyInformationalVersionAttribute>()
            .FirstOrDefault()?.InformationalVersion;
        var version = (info ?? "0.0.0").Split('+')[0];
        if (!SemanticVersion.TryParse(version, out _))
        {
            version = "0.0.0";
        }
        return new ReleaseVersion { Version = version, BuildNumber = 0, ReleaseId = "" };
    }

    private void CleanupStaleDownloads()
    {
        try
        {
            var downloadsDir = Path.Combine(_updateRoot, "downloads");
            if (!Directory.Exists(downloadsDir)) return;
            foreach (var file in Directory.GetFiles(downloadsDir))
            {
                if (file.EndsWith(".part", StringComparison.OrdinalIgnoreCase) ||
                    file.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
                {
                    TryDeleteFile(file);
                }
            }
        }
        catch { }
    }

    private HashSet<string> LoadQuarantinedIds()
    {
        try
        {
            if (File.Exists(_quarantinePath))
            {
                var list = JsonSerializer.Deserialize<List<string>>(File.ReadAllText(_quarantinePath, Encoding.UTF8));
                if (list is not null)
                {
                    return new HashSet<string>(list.Where(s => !string.IsNullOrWhiteSpace(s)), StringComparer.OrdinalIgnoreCase);
                }
            }
        }
        catch { }
        return new HashSet<string>(StringComparer.OrdinalIgnoreCase);
    }

    private void QuarantineRelease(string releaseId)
    {
        if (string.IsNullOrWhiteSpace(releaseId)) return;
        List<string> snapshot;
        lock (_gate)
        {
            _quarantinedIds.Add(releaseId.ToLowerInvariant());
            snapshot = _quarantinedIds.OrderBy(s => s, StringComparer.Ordinal).ToList();
        }
        try
        {
            Directory.CreateDirectory(_updateRoot);
            File.WriteAllText(_quarantinePath, JsonSerializer.Serialize(snapshot), Encoding.UTF8);
        }
        catch { }
    }

    private string? LoadDismissedReleaseId()
    {
        try
        {
            if (File.Exists(_dismissedPath))
            {
                var value = File.ReadAllText(_dismissedPath, Encoding.UTF8).Trim();
                return string.IsNullOrWhiteSpace(value) ? null : value.ToLowerInvariant();
            }
        }
        catch { }
        return null;
    }

    private void SaveDismissedReleaseId(string releaseId)
    {
        try
        {
            Directory.CreateDirectory(_updateRoot);
            File.WriteAllText(_dismissedPath, releaseId.Trim().ToLowerInvariant(), Encoding.UTF8);
        }
        catch { }
    }

    private void ClearDismissedReleaseId()
    {
        TryDeleteFile(_dismissedPath);
    }

    private static void TryDeleteFile(string path)
    {
        try
        {
            if (File.Exists(path)) File.Delete(path);
        }
        catch { }
    }

    private static string Sha256Hex(byte[] bytes) =>
        Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();

    private CancellationTokenSource CreateLinkedLifecycleToken(CancellationToken external)
    {
        lock (_gate)
        {
            return _lifecycleCts is not null
                ? CancellationTokenSource.CreateLinkedTokenSource(_lifecycleCts.Token, external)
                : CancellationTokenSource.CreateLinkedTokenSource(external);
        }
    }

    private bool IsBusyLocked() => _phase is WindowsUpdatePhase.Checking
        or WindowsUpdatePhase.Downloading
        or WindowsUpdatePhase.Verifying
        or WindowsUpdatePhase.LaunchingInstaller;

    private bool IsInstallActiveLocked() => _phase is WindowsUpdatePhase.Downloading
        or WindowsUpdatePhase.Verifying
        or WindowsUpdatePhase.LaunchingInstaller;

    private bool HasNewerOfferLocked(VerifiedWindowsOffer? offer) =>
        offer is not null &&
        !_quarantinedIds.Contains(offer.Release.NormalizedReleaseId) &&
        offer.Release.IsNewerThan(_currentRelease);

    private WindowsUpdateSnapshot BuildSnapshotLocked() => new(
        Phase: _phase,
        IsBackgroundChecking: _isBackgroundChecking,
        LastFailureWasInstall: _lastFailureWasInstall,
        CurrentRelease: _currentRelease,
        Offer: _offer,
        HasAvailableUpdate: HasNewerOfferLocked(_offer),
        LastCheckedAt: _lastCheckedAt,
        StatusNote: _statusNote,
        ErrorMessage: _errorMessage,
        ReceivedBytes: _receivedBytes,
        TotalBytes: _totalBytes,
        DismissedReleaseId: _dismissedReleaseId);

    private void EmitState()
    {
        WindowsUpdateSnapshot snapshot;
        lock (_gate)
        {
            snapshot = BuildSnapshotLocked();
        }
        StateChanged?.Invoke(snapshot);
    }

    private void EmitStateLockedAndRelease()
    {
        var snapshot = BuildSnapshotLocked();
        Task.Run(() => StateChanged?.Invoke(snapshot));
    }

    // MARK: - JSON DTOs

    private sealed class ReleaseEntryDto
    {
        [JsonPropertyName("tag_name")] public string TagName { get; set; } = "";
        [JsonPropertyName("name")] public string? Name { get; set; }
        [JsonPropertyName("body")] public string? Body { get; set; }
        [JsonPropertyName("published_at")] public string? PublishedAt { get; set; }
        [JsonPropertyName("draft")] public bool Draft { get; set; }
        [JsonPropertyName("html_url")] public string? HtmlUrl { get; set; }
        [JsonPropertyName("assets")] public List<ReleaseAssetDto>? Assets { get; set; }
    }

    private sealed class ReleaseAssetDto
    {
        [JsonPropertyName("name")] public string Name { get; set; } = "";
        [JsonPropertyName("state")] public string? State { get; set; }
        [JsonPropertyName("size")] public ulong Size { get; set; }
        [JsonPropertyName("browser_download_url")] public string? BrowserDownloadUrl { get; set; }
    }

    private sealed class BuildInfoDto
    {
        [JsonPropertyName("release")] public ReleaseVersion? Release { get; set; }
        [JsonPropertyName("targets")] public List<BuildTargetDto>? Targets { get; set; }
    }

    private sealed class BuildTargetDto
    {
        [JsonPropertyName("asset")] public string Asset { get; set; } = "";
        [JsonPropertyName("target")] public string Target { get; set; } = "";
        [JsonPropertyName("sha256")] public string? Sha256 { get; set; }
        [JsonPropertyName("signing")] public string? Signing { get; set; }
        [JsonPropertyName("authenticode")] public string? Authenticode { get; set; }
    }
}
