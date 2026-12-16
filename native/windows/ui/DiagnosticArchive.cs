using System;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Text;

namespace DeskFuse.Windows;

internal static class DiagnosticArchive
{
    public static void Export(string root, string folder, DateTimeOffset? since, DateTimeOffset now, string summary)
    {
        Directory.CreateDirectory(folder);
        var destination = Path.Combine(folder, $"DeskFuse-{now:yyyyMMdd-HHmmss-fff}.zip");
        var temporary = Path.Combine(folder, Path.GetRandomFileName());
        try
        {
            using (var archive = ZipFile.Open(temporary, ZipArchiveMode.Create))
            {
                if (since.HasValue) WriteInterval(archive, root, since.Value, now, summary);
                else WriteAll(archive, root);
            }
            File.Move(temporary, destination);
        }
        finally { File.Delete(temporary); }
    }

    private static FileStream? OpenLog(string root, int index)
    {
        var path = Path.Combine(root, index == 0 ? "deskfuse.log" : $"deskfuse.log.{index}");
        try { return new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete); }
        catch (FileNotFoundException) { return null; }
    }

    private static void WriteAll(ZipArchive archive, string root)
    {
        var added = false;
        for (int index = 11; index >= 0; --index)
        {
            using var input = OpenLog(root, index);
            if (input is null) continue;
            using var output = archive.CreateEntry(Path.GetFileName(input.Name)).Open();
            input.CopyTo(output);
            added = true;
        }
        if (!added) throw new IOException();
    }

    private static void WriteInterval(ZipArchive archive, string root, DateTimeOffset since, DateTimeOffset now, string summary)
    {
        int count = 0;
        var timeline = new StringBuilder();
        using (var logs = new StreamWriter(archive.CreateEntry("recent-logs.txt").Open()))
        {
            logs.WriteLine($"# DeskFuse 诊断日志（{since:O} 至 {now:O}）");
            // Rotation moves the previous live log to .1, up to .11. Filter by
            // the UTC entry header, not the file date, and retain continuation lines.
            for (int index = 11; index >= 0; --index)
            {
                using var input = OpenLog(root, index);
                if (input is null) continue;
                using var reader = new StreamReader(input);
                bool included = false, focused = false;
                while (reader.ReadLine() is string line)
                {
                    if (line.Length >= 25 && line[24] == ' ' && DateTimeOffset.TryParseExact(
                        line.AsSpan(0, 24), "yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture,
                        DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var timestamp))
                    {
                        included = timestamp >= since && timestamp <= now;
                        if (!included) continue;
                        ++count;
                        var category = line.IndexOf(" app [", 25, StringComparison.Ordinal);
                        focused = category >= 0 && (line.AsSpan(category + 5).StartsWith("[network] ") ||
                                                    line.AsSpan(category + 5).StartsWith("[input] "));
                    }
                    if (!included) continue;
                    logs.WriteLine(line);
                    if (focused) timeline.AppendLine(line);
                }
            }
            if (count == 0) logs.WriteLine("（该时间段内没有日志）");
        }
        using (var events = new StreamWriter(archive.CreateEntry("connection-input.txt").Open()))
        {
            if (timeline.Length == 0) events.WriteLine("（该时间段内没有连接或键鼠事件）");
            else events.Write(timeline);
        }
        using var details = new StreamWriter(archive.CreateEntry("summary.txt").Open());
        details.WriteLine(summary);
        details.WriteLine($"generated_at={now:O}\nrecent_from={since:O}\ntime_zone={TimeZoneInfo.Local.Id}\nrecent_entries={count}");
    }
}
