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

/// <summary>
/// Strips automated release packaging boilerplate emitted by scripts/release.py
/// and parses user-facing changelog content into renderable blocks.
/// </summary>
public static class ReleaseNotesParser
{
    private const string ReleaseScriptPreambleEnd = "The app zip is not a LAN-signed manifest.";
    private const string FallbackPreambleMarker = "Build/package checks do not establish";

    public static ParsedReleaseNotes Parse(string? rawBody, string? publishedAt = null)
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
            headline = title;
            lines.RemoveAt(0);
        }

        var effectiveDate = parsedDate ?? ExtractIsoDate(publishedAt);
        var blocks = ParseBlocks(lines);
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

    private static List<ReleaseNoteBlock> ParseBlocks(List<string> lines)
    {
        var blocks = new List<ReleaseNoteBlock>();
        var paragraph = new List<string>();
        var quote = new List<string>();

        void FlushParagraph()
        {
            if (paragraph.Count == 0) return;
            var joined = string.Join("\n", paragraph);
            paragraph.Clear();
            if (!string.IsNullOrWhiteSpace(joined))
            {
                blocks.Add(new ReleaseNoteBlock(ReleaseNoteBlockKind.Paragraph, joined));
            }
        }

        void FlushQuote()
        {
            if (quote.Count == 0) return;
            var joined = string.Join("\n", quote);
            quote.Clear();
            if (!string.IsNullOrWhiteSpace(joined))
            {
                blocks.Add(new ReleaseNoteBlock(ReleaseNoteBlockKind.Quote, joined));
            }
        }

        foreach (var raw in lines)
        {
            var trimmed = raw.Trim();
            if (trimmed.Length == 0 || trimmed is "---" or "***" or "___")
            {
                FlushParagraph();
                FlushQuote();
                continue;
            }
            if (TryParseHeading(trimmed, out var heading))
            {
                FlushParagraph();
                FlushQuote();
                blocks.Add(new ReleaseNoteBlock(ReleaseNoteBlockKind.Heading, heading));
                continue;
            }
            if (TryParseBullet(trimmed, out var bullet))
            {
                FlushParagraph();
                FlushQuote();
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
        return blocks;
    }

    private static bool TryParseHeading(string line, out string heading)
    {
        heading = "";
        int hashes = 0;
        while (hashes < line.Length && hashes < 6 && line[hashes] == '#') hashes++;
        if (hashes == 0 || hashes >= line.Length || line[hashes] != ' ') return false;
        heading = line[(hashes + 1)..].Trim();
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
    public ParsedReleaseNotes ParsedNotes => ReleaseNotesParser.Parse(ReleaseNotes, PublishedAt);
    public string VersionText => $"v{Release.Version}";

    public string CardHeadline =>
        !string.IsNullOrWhiteSpace(ParsedNotes.Headline)
            ? ParsedNotes.Headline!
            : "点击查看更新内容";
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
