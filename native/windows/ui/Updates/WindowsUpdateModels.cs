using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text.Json.Serialization;

namespace DeskFuse.Windows;

/// <summary>
/// SemVer 2.0.0 parser and comparator matching DeskFuseCore's SemanticVersion.
/// </summary>
public readonly struct SemanticVersion : IComparable<SemanticVersion>, IEquatable<SemanticVersion>
{
    public ulong Major { get; }
    public ulong Minor { get; }
    public ulong Patch { get; }
    public IReadOnlyList<string> Prerelease { get; }
    public string Raw { get; }

    private SemanticVersion(ulong major, ulong minor, ulong patch, string[] prerelease, string raw)
    {
        Major = major;
        Minor = minor;
        Patch = patch;
        Prerelease = prerelease;
        Raw = raw;
    }

    public static bool TryParse(string? input, out SemanticVersion result)
    {
        result = default;
        if (string.IsNullOrWhiteSpace(input)) return false;
        var trimmed = input.Trim();
        if (trimmed.Length == 0 || trimmed.Length > 64) return false;

        var plusIndex = trimmed.IndexOf('+');
        var mainAndPre = plusIndex >= 0 ? trimmed[..plusIndex] : trimmed;
        var dashIndex = mainAndPre.IndexOf('-');
        var core = dashIndex >= 0 ? mainAndPre[..dashIndex] : mainAndPre;
        var preStr = dashIndex >= 0 ? mainAndPre[(dashIndex + 1)..] : null;

        var coreParts = core.Split('.');
        if (coreParts.Length != 3 ||
            !TryParseNumeric(coreParts[0], out var major) ||
            !TryParseNumeric(coreParts[1], out var minor) ||
            !TryParseNumeric(coreParts[2], out var patch))
        {
            return false;
        }

        string[] pre = Array.Empty<string>();
        if (preStr is not null)
        {
            if (preStr.Length == 0) return false;
            var ids = preStr.Split('.');
            foreach (var id in ids)
            {
                if (id.Length == 0) return false;
                bool allDigits = true;
                foreach (var ch in id)
                {
                    bool valid = (ch >= '0' && ch <= '9') ||
                                 (ch >= 'A' && ch <= 'Z') ||
                                 (ch >= 'a' && ch <= 'z') ||
                                 ch == '-';
                    if (!valid) return false;
                    if (ch < '0' || ch > '9') allDigits = false;
                }
                if (allDigits && id.Length > 1 && id[0] == '0') return false;
            }
            pre = ids;
        }

        result = new SemanticVersion(major, minor, patch, pre, trimmed);
        return true;
    }

    private static bool TryParseNumeric(string part, out ulong value)
    {
        value = 0;
        if (part.Length == 0) return false;
        if (part.Length > 1 && part[0] == '0') return false;
        foreach (var ch in part)
        {
            if (ch < '0' || ch > '9') return false;
        }
        return ulong.TryParse(part, NumberStyles.None, CultureInfo.InvariantCulture, out value);
    }

    public int CompareTo(SemanticVersion other)
    {
        if (Major != other.Major) return Major.CompareTo(other.Major);
        if (Minor != other.Minor) return Minor.CompareTo(other.Minor);
        if (Patch != other.Patch) return Patch.CompareTo(other.Patch);

        var aPre = Prerelease ?? Array.Empty<string>();
        var bPre = other.Prerelease ?? Array.Empty<string>();
        if (aPre.Count == 0 && bPre.Count == 0) return 0;
        if (aPre.Count == 0) return 1;
        if (bPre.Count == 0) return -1;

        var count = Math.Min(aPre.Count, bPre.Count);
        for (int i = 0; i < count; i++)
        {
            if (string.Equals(aPre[i], bPre[i], StringComparison.Ordinal)) continue;
            bool aIsNum = ulong.TryParse(aPre[i], NumberStyles.None, CultureInfo.InvariantCulture, out var aNum);
            bool bIsNum = ulong.TryParse(bPre[i], NumberStyles.None, CultureInfo.InvariantCulture, out var bNum);
            if (aIsNum && bIsNum) return aNum.CompareTo(bNum);
            if (aIsNum) return -1;
            if (bIsNum) return 1;
            return string.CompareOrdinal(aPre[i], bPre[i]);
        }
        return aPre.Count.CompareTo(bPre.Count);
    }

    public bool Equals(SemanticVersion other) => CompareTo(other) == 0;
    public override bool Equals(object? obj) => obj is SemanticVersion other && Equals(other);
    public override int GetHashCode() => HashCode.Combine(Major, Minor, Patch, string.Join('.', Prerelease ?? Array.Empty<string>()));
    public override string ToString() => Raw ?? "0.0.0";
}

/// <summary>
/// Wire-compatible representation of release.json shared by macOS and Windows releases.
/// </summary>
public sealed class ReleaseVersion : IEquatable<ReleaseVersion>
{
    [JsonPropertyName("version")] public string Version { get; set; } = "";
    [JsonPropertyName("build_number")] public ulong BuildNumber { get; set; }
    [JsonPropertyName("release_id")] public string ReleaseId { get; set; } = "";

    [JsonIgnore]
    public bool IsValid =>
        SemanticVersion.TryParse(Version, out _) &&
        BuildNumber > 0 &&
        Guid.TryParse(ReleaseId, out var id) &&
        id != Guid.Empty;

    [JsonIgnore]
    public string NormalizedReleaseId => (ReleaseId ?? "").Trim().ToLowerInvariant();

    [JsonIgnore]
    public string DisplayLabel => BuildNumber > 0 ? $"{Version} ({BuildNumber})" : Version;

    public bool IsNewerThan(ReleaseVersion other)
    {
        if (!SemanticVersion.TryParse(Version, out var lhs) ||
            !SemanticVersion.TryParse(other.Version, out var rhs))
        {
            return false;
        }
        var cmp = lhs.CompareTo(rhs);
        if (cmp != 0) return cmp > 0;
        if (other.BuildNumber == 0) return false;
        return BuildNumber > other.BuildNumber;
    }

    public bool Equals(ReleaseVersion? other)
    {
        if (other is null) return false;
        return string.Equals(Version, other.Version, StringComparison.Ordinal) &&
               BuildNumber == other.BuildNumber &&
               string.Equals(NormalizedReleaseId, other.NormalizedReleaseId, StringComparison.Ordinal);
    }

    public override bool Equals(object? obj) => Equals(obj as ReleaseVersion);
    public override int GetHashCode() => HashCode.Combine(Version, BuildNumber, NormalizedReleaseId);
}

public enum ReleaseNoteBlockKind
{
    Heading,
    Bullet,
    Quote,
    Paragraph,
}

public sealed record ReleaseNoteBlock(ReleaseNoteBlockKind Kind, string Text);

public sealed record ParsedReleaseNotes(
    string? Headline,
    string? PublishedDate,
    IReadOnlyList<ReleaseNoteBlock> Blocks)
{
    public bool IsEmpty => string.IsNullOrWhiteSpace(Headline) && Blocks.Count == 0;
}

public enum ReleaseNotesPlatform
{
    All,
    MacOS,
    Windows,
}

/// <summary>
/// Strips automated release packaging boilerplate emitted by scripts/release.py
/// and parses user-facing changelog content into renderable blocks.
/// </summary>
public static class ReleaseNotesParser
{
    private const string ReleaseScriptPreambleEnd = "The app zip is not a LAN-signed manifest.";
    private const string FallbackPreambleMarker = "Build/package checks do not establish";

    public static ParsedReleaseNotes Parse(
        string? rawBody,
        string? publishedAt = null,
        ReleaseNotesPlatform targetPlatform = ReleaseNotesPlatform.Windows)
    {
        var normalized = (rawBody ?? "")
            .Replace("\r\n", "\n", StringComparison.Ordinal)
            .Replace("\r", "\n", StringComparison.Ordinal)
            .Trim();

        var body = StripAutomatedPreamble(normalized);
        var lines = string.IsNullOrEmpty(body)
            ? new List<string>()
            : body.Split('\n').ToList();

        while (lines.Count > 0 && string.IsNullOrWhiteSpace(lines[0]))
        {
            lines.RemoveAt(0);
        }

        string? headline = null;
        string? parsedDate = null;
        if (lines.Count > 0 && TryParseChangelogMetaLine(lines[0], out var date, out var title))
        {
            parsedDate = date;
            headline = FilterHeadline(title, targetPlatform);
            lines.RemoveAt(0);
        }

        var effectiveDate = parsedDate ?? ExtractIsoDate(publishedAt);
        var blocks = ParseBlocks(lines, targetPlatform);
        return new ParsedReleaseNotes(headline, effectiveDate, blocks);
    }

    private static string StripAutomatedPreamble(string text)
    {
        if (string.IsNullOrEmpty(text)) return "";
        var endIdx = text.IndexOf(ReleaseScriptPreambleEnd, StringComparison.Ordinal);
        if (endIdx >= 0 && endIdx <= 2000)
        {
            return text[(endIdx + ReleaseScriptPreambleEnd.Length)..].Trim();
        }
        if (text.StartsWith("macOS ", StringComparison.Ordinal))
        {
            var markerIdx = text.IndexOf(FallbackPreambleMarker, StringComparison.Ordinal);
            if (markerIdx >= 0 && markerIdx <= 2000)
            {
                var tail = text[(markerIdx + FallbackPreambleMarker.Length)..];
                var breakIdx = tail.IndexOf("\n\n", StringComparison.Ordinal);
                return breakIdx >= 0 ? tail[(breakIdx + 2)..].Trim() : "";
            }
        }
        return text;
    }

    private static bool TryParseChangelogMetaLine(string rawLine, out string date, out string? headline)
    {
        date = "";
        headline = null;
        var trimmed = rawLine.Trim();
        foreach (var prefix in new[] { "—", "–", "-" })
        {
            if (trimmed.StartsWith(prefix, StringComparison.Ordinal))
            {
                trimmed = trimmed[prefix.Length..].TrimStart();
                break;
            }
        }
        if (trimmed.Length < 10) return false;
        var candidateDate = trimmed[..10];
        if (!IsDateString(candidateDate)) return false;

        date = candidateDate;
        var rest = trimmed[10..].Trim();
        if (rest.Length == 0) return true;

        foreach (var sep in new[] { "·", "—", "–", "-", ":" })
        {
            if (rest.StartsWith(sep, StringComparison.Ordinal))
            {
                rest = rest[sep.Length..].TrimStart();
                break;
            }
        }
        headline = rest.Length == 0 ? null : rest;
        return true;
    }

    private static string? ExtractIsoDate(string? iso)
    {
        if (string.IsNullOrWhiteSpace(iso)) return null;
        var trimmed = iso.Trim();
        if (trimmed.Length < 10) return null;
        var prefix = trimmed[..10];
        return IsDateString(prefix) ? prefix : null;
    }

    private static bool IsDateString(string s)
    {
        if (s.Length != 10 || s[4] != '-' || s[7] != '-') return false;
        int[] indices = { 0, 1, 2, 3, 5, 6, 8, 9 };
        foreach (var i in indices)
        {
            if (s[i] < '0' || s[i] > '9') return false;
        }
        return true;
    }

    private static List<ReleaseNoteBlock> ParseBlocks(List<string> lines, ReleaseNotesPlatform targetPlatform)
    {
        var blocks = new List<ReleaseNoteBlock>();
        var paragraph = new List<string>();
        var quote = new List<string>();
        int? skippedHeadingLevel = null;
        int? skippedBulletIndent = null;

        void FlushParagraph()
        {
            if (paragraph.Count == 0) return;
            var joined = string.Join("\n", paragraph);
            paragraph.Clear();
            if (!string.IsNullOrWhiteSpace(joined) && !ShouldExcludeContent(joined, targetPlatform))
            {
                blocks.Add(new ReleaseNoteBlock(ReleaseNoteBlockKind.Paragraph, joined));
            }
        }

        void FlushQuote()
        {
            if (quote.Count == 0) return;
            var joined = string.Join("\n", quote);
            quote.Clear();
            if (!string.IsNullOrWhiteSpace(joined) && !ShouldExcludeContent(joined, targetPlatform))
            {
                blocks.Add(new ReleaseNoteBlock(ReleaseNoteBlockKind.Quote, joined));
            }
        }

        foreach (var raw in lines)
        {
            var indent = LeadingIndentation(raw);
            var trimmed = raw.Trim();
            if (trimmed.Length == 0)
            {
                FlushParagraph();
                FlushQuote();
                continue;
            }
            if (TryParseHeading(trimmed, out var headingLevel, out var heading))
            {
                FlushParagraph();
                FlushQuote();
                skippedBulletIndent = null;
                if (skippedHeadingLevel.HasValue)
                {
                    if (headingLevel > skippedHeadingLevel.Value) continue;
                    skippedHeadingLevel = null;
                }
                if (ShouldExcludeHeading(heading, targetPlatform))
                {
                    skippedHeadingLevel = headingLevel;
                    continue;
                }
                blocks.Add(new ReleaseNoteBlock(ReleaseNoteBlockKind.Heading, heading));
                continue;
            }
            if (skippedHeadingLevel.HasValue)
            {
                continue;
            }
            if (trimmed is "---" or "***" or "___")
            {
                FlushParagraph();
                FlushQuote();
                skippedBulletIndent = null;
                continue;
            }
            if (skippedBulletIndent.HasValue)
            {
                if (indent > skippedBulletIndent.Value) continue;
                skippedBulletIndent = null;
            }
            if (TryParseBullet(trimmed, out var bullet))
            {
                FlushParagraph();
                FlushQuote();
                if (ShouldExcludeContent(bullet, targetPlatform))
                {
                    skippedBulletIndent = indent;
                    continue;
                }
                blocks.Add(new ReleaseNoteBlock(ReleaseNoteBlockKind.Bullet, bullet));
                continue;
            }
            if (trimmed.StartsWith(">", StringComparison.Ordinal))
            {
                FlushParagraph();
                var text = trimmed[1..].Trim();
                if (text.Length > 0) quote.Add(text);
                continue;
            }
            FlushQuote();
            paragraph.Add(trimmed);
        }

        FlushParagraph();
        FlushQuote();
        return PruneEmptyHeadings(blocks);
    }

    private static int LeadingIndentation(string line)
    {
        int count = 0;
        foreach (var ch in line)
        {
            if (ch == ' ') count += 1;
            else if (ch == '\t') count += 4;
            else break;
        }
        return count;
    }

    private static List<ReleaseNoteBlock> PruneEmptyHeadings(List<ReleaseNoteBlock> blocks)
    {
        var result = new List<ReleaseNoteBlock>(blocks.Count);
        for (int i = 0; i < blocks.Count; i++)
        {
            if (blocks[i].Kind == ReleaseNoteBlockKind.Heading)
            {
                if (i + 1 >= blocks.Count || blocks[i + 1].Kind == ReleaseNoteBlockKind.Heading)
                {
                    continue;
                }
            }
            result.Add(blocks[i]);
        }
        return result;
    }

    private static string? FilterHeadline(string? headline, ReleaseNotesPlatform targetPlatform)
    {
        if (string.IsNullOrWhiteSpace(headline)) return null;
        var trimmed = headline.Trim();
        if (targetPlatform == ReleaseNotesPlatform.All) return trimmed;

        char[] seps = { '、', '，', '；', '·' };
        if (trimmed.IndexOfAny(seps) < 0)
        {
            return ShouldExcludeContent(trimmed, targetPlatform) ? null : trimmed;
        }

        var kept = new List<string>();
        bool droppedAny = false;
        foreach (var part in trimmed.Split(seps, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            if (ShouldExcludeContent(part, targetPlatform))
            {
                droppedAny = true;
            }
            else
            {
                kept.Add(part);
            }
        }
        if (!droppedAny) return trimmed;
        var cleaned = kept
            .Select(s => s.TrimStart('与', '和', '及').TrimEnd('与', '和', '及').Trim())
            .Where(s => s.Length > 0)
            .ToList();
        return cleaned.Count == 0 ? null : string.Join("、", cleaned);
    }

    private static bool ShouldExcludeHeading(string heading, ReleaseNotesPlatform targetPlatform)
    {
        if (targetPlatform == ReleaseNotesPlatform.All) return false;
        var lower = StripLeadingMarkdownMarkers(heading).ToLowerInvariant();
        if (targetPlatform == ReleaseNotesPlatform.MacOS)
        {
            if (MentionsMacOS(lower) || MentionsSharedPlatforms(lower)) return false;
            return lower is "windows" || lower.StartsWith("windows ", StringComparison.Ordinal) ||
                   lower.StartsWith("windows版", StringComparison.Ordinal) ||
                   lower.StartsWith("windows端", StringComparison.Ordinal) ||
                   lower.StartsWith("windows客户端", StringComparison.Ordinal) ||
                   lower.StartsWith("windows原生", StringComparison.Ordinal) ||
                   lower.StartsWith("windows更新", StringComparison.Ordinal) ||
                   lower.StartsWith("windows平台", StringComparison.Ordinal) ||
                   lower.StartsWith("winui", StringComparison.Ordinal);
        }
        if (MentionsWindows(lower) || MentionsSharedPlatforms(lower)) return false;
        return lower is "macos" or "mac" ||
               lower.StartsWith("macos ", StringComparison.Ordinal) ||
               lower.StartsWith("macos版", StringComparison.Ordinal) ||
               lower.StartsWith("macos端", StringComparison.Ordinal) ||
               lower.StartsWith("mac ", StringComparison.Ordinal) ||
               lower.StartsWith("mac版", StringComparison.Ordinal) ||
               lower.StartsWith("mac端", StringComparison.Ordinal) ||
               lower.StartsWith("mac客户端", StringComparison.Ordinal);
    }

    private static bool ShouldExcludeContent(string text, ReleaseNotesPlatform targetPlatform)
    {
        if (targetPlatform == ReleaseNotesPlatform.All) return false;
        var lower = StripLeadingMarkdownMarkers(text).ToLowerInvariant();
        var subject = StripLeadingActionVerb(lower);
        if (targetPlatform == ReleaseNotesPlatform.MacOS)
        {
            if (IsMacOSHostedWindowsFeature(lower)) return false;
            if (HasExplicitWindowsSubjectPrefix(subject)) return true;
            if (MentionsMacOS(lower) || MentionsSharedPlatforms(lower)) return false;
            return HasWindowsOnlyKeyword(lower);
        }
        if (HasExplicitMacOSSubjectPrefix(subject)) return true;
        if (MentionsWindows(lower) || MentionsSharedPlatforms(lower)) return false;
        return HasMacOSOnlyKeyword(lower);
    }

    private static string StripLeadingMarkdownMarkers(string text)
    {
        var result = text.Trim();
        while (result.StartsWith("**", StringComparison.Ordinal) ||
               result.StartsWith("__", StringComparison.Ordinal) ||
               result.StartsWith("`", StringComparison.Ordinal))
        {
            result = result.StartsWith("**", StringComparison.Ordinal) || result.StartsWith("__", StringComparison.Ordinal)
                ? result[2..].TrimStart()
                : result[1..].TrimStart();
        }
        return result;
    }

    private static string StripLeadingActionVerb(string lower)
    {
        string[] verbs = { "修复", "修正", "解决", "优化", "改进", "新增", "支持", "完善", "调整", "同步", "重构", "更新", "改用", "补齐", "文档明确未签名的" };
        foreach (var verb in verbs)
        {
            if (lower.StartsWith(verb, StringComparison.Ordinal))
            {
                return lower[verb.Length..].TrimStart();
            }
        }
        return lower;
    }

    private static bool IsMacOSHostedWindowsFeature(string lower)
    {
        bool hasRemote = lower.Contains("windows remoteapp", StringComparison.Ordinal) ||
                         lower.Contains("windows 远程应用", StringComparison.Ordinal) ||
                         lower.Contains("windows 远程桌面", StringComparison.Ordinal);
        return hasRemote && (lower.Contains("mac", StringComparison.Ordinal) || lower.StartsWith("windows 远程应用", StringComparison.Ordinal));
    }

    private static bool HasExplicitWindowsSubjectPrefix(string subject)
    {
        if (subject.StartsWith("winui", StringComparison.Ordinal) ||
            subject.StartsWith("win32", StringComparison.Ordinal) ||
            subject.StartsWith("nsis", StringComparison.Ordinal))
        {
            return true;
        }
        if (!subject.StartsWith("windows", StringComparison.Ordinal)) return false;
        var trimmedAfter = subject["windows".Length..].TrimStart();
        if (trimmedAfter.StartsWith("remoteapp", StringComparison.Ordinal) ||
            trimmedAfter.StartsWith("远程应用", StringComparison.Ordinal) ||
            trimmedAfter.StartsWith("远程桌面", StringComparison.Ordinal))
        {
            return false;
        }
        string[] markers = { "：", ":", "版", "端", "客户端", "原生客户端", "安装包", "安装器", "界面", "窗口", "服务", "托盘", "驱动", "平台", "x64", "arm64", "构建", "发布", "更新", "键鼠", "剪贴板", "应用", "的" };
        return trimmedAfter.Length == 0 || markers.Any(m => trimmedAfter.StartsWith(m, StringComparison.Ordinal));
    }

    private static bool HasExplicitMacOSSubjectPrefix(string subject)
    {
        foreach (var prefix in new[] { "macos", "mac" })
        {
            if (!subject.StartsWith(prefix, StringComparison.Ordinal)) continue;
            var after = subject[prefix.Length..];
            if (prefix == "mac" && after.Length > 0 && char.IsAsciiLetter(after[0])) continue;
            var trimmedAfter = after.TrimStart();
            string[] markers = { "：", ":", "版", "端", "客户端", "原生", "安装包", "界面", "窗口", "应用", "驱动", "平台", "arm64", "x86_64", "的" };
            if (trimmedAfter.Length == 0 || markers.Any(m => trimmedAfter.StartsWith(m, StringComparison.Ordinal)))
            {
                return true;
            }
        }
        return false;
    }

    private static bool MentionsMacOS(string lower)
    {
        if (lower.Contains("macos", StringComparison.Ordinal) ||
            lower.Contains("访达", StringComparison.Ordinal) ||
            lower.Contains("finder", StringComparison.Ordinal) ||
            lower.Contains("dock", StringComparison.Ordinal))
        {
            return true;
        }
        int idx = 0;
        while ((idx = lower.IndexOf("mac", idx, StringComparison.Ordinal)) >= 0)
        {
            bool beforeOk = idx == 0 || !char.IsAsciiLetter(lower[idx - 1]);
            bool afterOk = idx + 3 >= lower.Length || !char.IsAsciiLetter(lower[idx + 3]);
            if (beforeOk && afterOk) return true;
            idx += 3;
        }
        return false;
    }

    private static bool MentionsWindows(string lower) =>
        lower.Contains("windows", StringComparison.Ordinal) ||
        lower.Contains("winui", StringComparison.Ordinal) ||
        lower.Contains("win32", StringComparison.Ordinal);

    private static bool MentionsSharedPlatforms(string lower) =>
        lower.Contains("双端", StringComparison.Ordinal) ||
        lower.Contains("两端", StringComparison.Ordinal) ||
        lower.Contains("跨平台", StringComparison.Ordinal) ||
        lower.Contains("通用", StringComparison.Ordinal);

    private static bool HasWindowsOnlyKeyword(string lower)
    {
        string[] keywords = { "windows", "winui", "win32", "nsis", "msix", "smartscreen", "authenticode", "uiaccess", "%localappdata%", "%appdata%", "setup.exe" };
        return keywords.Any(k => lower.Contains(k, StringComparison.Ordinal));
    }

    private static bool HasMacOSOnlyKeyword(string lower)
    {
        string[] keywords = { "homebrew", "dmg", "gatekeeper", "finder", "访达", "cgvirtualdisplay", "screencapturekit", "appkit", "swiftui", "nsglasseffectview", "corewlan", "hid++" };
        return keywords.Any(k => lower.Contains(k, StringComparison.Ordinal));
    }

    private static bool TryParseHeading(string line, out int level, out string heading)
    {
        level = 0;
        heading = "";
        int hashes = 0;
        while (hashes < line.Length && hashes < 6 && line[hashes] == '#') hashes++;
        if (hashes == 0 || hashes >= line.Length || line[hashes] != ' ') return false;
        heading = line[(hashes + 1)..].Trim();
        level = hashes;
        return heading.Length > 0;
    }

    private static bool TryParseBullet(string line, out string bullet)
    {
        bullet = "";
        foreach (var prefix in new[] { "- ", "* ", "• " })
        {
            if (line.StartsWith(prefix, StringComparison.Ordinal))
            {
                bullet = line[prefix.Length..].Trim();
                return bullet.Length > 0;
            }
        }
        return false;
    }
}

public sealed record VerifiedWindowsOffer(
    string TagName,
    ReleaseVersion Release,
    string ReleaseTitle,
    string ReleaseNotes,
    string? PublishedAt,
    string ReleasePageUrl,
    string InstallerUrl,
    string InstallerName,
    ulong Size,
    string Sha256,
    bool AuthenticodeSigned)
{
    public ParsedReleaseNotes ParsedNotes => ReleaseNotesParser.Parse(ReleaseNotes, PublishedAt, ReleaseNotesPlatform.Windows);
    public string VersionText => $"v{Release.Version}";

    public string CardHeadline
    {
        get
        {
            if (!string.IsNullOrWhiteSpace(ParsedNotes.Headline))
            {
                return ParsedNotes.Headline!;
            }
            var first = ParsedNotes.Blocks.FirstOrDefault(b => b.Kind != ReleaseNoteBlockKind.Heading);
            return first is not null && !string.IsNullOrWhiteSpace(first.Text)
                ? first.Text
                : "点击查看更新内容";
        }
    }
}

public enum WindowsUpdatePhase
{
    Idle,
    Checking,
    Downloading,
    Verifying,
    LaunchingInstaller,
    Failed,
}

public sealed record WindowsUpdateSnapshot(
    WindowsUpdatePhase Phase,
    bool IsBackgroundChecking,
    bool LastFailureWasInstall,
    ReleaseVersion CurrentRelease,
    VerifiedWindowsOffer? Offer,
    bool HasAvailableUpdate,
    DateTimeOffset? LastCheckedAt,
    string? StatusNote,
    string? ErrorMessage,
    ulong ReceivedBytes,
    ulong TotalBytes,
    string? DismissedReleaseId)
{
    public bool IsBusy => Phase is WindowsUpdatePhase.Checking
        or WindowsUpdatePhase.Downloading
        or WindowsUpdatePhase.Verifying
        or WindowsUpdatePhase.LaunchingInstaller;

    public bool IsUpdateInstallActive => Phase is WindowsUpdatePhase.Downloading
        or WindowsUpdatePhase.Verifying
        or WindowsUpdatePhase.LaunchingInstaller;

    public bool ShouldShowSidebarCard
    {
        get
        {
            if (IsUpdateInstallActive) return true;
            if (Phase == WindowsUpdatePhase.Failed && LastFailureWasInstall) return true;
            if (!HasAvailableUpdate || Offer is null) return false;
            return !string.Equals(DismissedReleaseId, Offer.Release.NormalizedReleaseId, StringComparison.OrdinalIgnoreCase);
        }
    }
}
