using System;
using System.Collections.Generic;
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
        var logs = new List<FileStream>();
        try
        {
            // Hold the files across compression: the engine may rename the live
            // log to .1 and shift every older file while we are reading.
            for (int index = 11; index >= 0; --index)
            {
                var input = OpenLog(root, index);
                if (input is not null) logs.Add(input);
            }
            using (var archive = ZipFile.Open(temporary, ZipArchiveMode.Create))
            {
                WriteLogs(archive, logs, since, now, summary);
            }
            File.Move(temporary, destination);
        }
        finally
        {
            foreach (var input in logs) input.Dispose();
            File.Delete(temporary);
        }
    }

    private static FileStream? OpenLog(string root, int index)
    {
        var path = Path.Combine(root, index == 0 ? "deskfuse.log" : $"deskfuse.log.{index}");
        try { return new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete); }
        catch (FileNotFoundException) { return null; }
    }

    private static void WriteLogs(ZipArchive archive, List<FileStream> files, DateTimeOffset? since, DateTimeOffset now, string summary)
    {
        // Always enforce retention at export, even between scheduled cleanup passes.
        var start = since ?? now.AddDays(-7);
        int count = 0;
        var timeline = new StringBuilder();
        if (since.HasValue)
        {
            using var logs = new StreamWriter(archive.CreateEntry("recent-logs.txt").Open());
            logs.WriteLine($"# DeskFuse 诊断日志（{start:O} 至 {now:O}）");
            foreach (var input in files)
                count += CopyEntries(input, logs, timeline, start, now);
            if (count == 0) logs.WriteLine("（该时间段内没有日志）");
        }
        else
        {
            foreach (var input in files)
            {
                using var output = new StreamWriter(archive.CreateEntry(Path.GetFileName(input.Name)).Open());
                count += CopyEntries(input, output, timeline, start, now);
            }
        }
        using (var events = new StreamWriter(archive.CreateEntry("connection-input.txt").Open()))
        {
            if (timeline.Length == 0) events.WriteLine("（该时间段内没有连接或键鼠事件）");
            else events.Write(timeline);
        }
        using var details = new StreamWriter(archive.CreateEntry("summary.txt").Open());
        details.WriteLine(summary);
        details.WriteLine($"generated_at={now:O}\nrecent_from={start:O}\ntime_zone={TimeZoneInfo.Local.Id}\nrecent_entries={count}");
    }

    private static int CopyEntries(FileStream input, StreamWriter output, StringBuilder timeline,
                                   DateTimeOffset start, DateTimeOffset now)
    {
        int count = 0;
        // Continuation lines inherit their UTC entry header's time and category.
        using var reader = new StreamReader(input);
        bool included = false, focused = false;
        while (reader.ReadLine() is string line)
        {
            if (line.Length >= 25 && line[24] == ' ' && DateTimeOffset.TryParseExact(
                line.AsSpan(0, 24), "yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture,
                DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var timestamp))
            {
                included = timestamp >= start && timestamp <= now;
                if (!included) continue;
                ++count;
                var category = line.IndexOf(" app [", 25, StringComparison.Ordinal);
                focused = category >= 0 && (line.AsSpan(category + 5).StartsWith("[network] ") ||
                                            line.AsSpan(category + 5).StartsWith("[input] "));
            }
            if (!included) continue;
            output.WriteLine(line);
            if (focused) timeline.AppendLine(line);
        }
        return count;
    }
}
