using System;
using System.Collections.Generic;
using System.Linq;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;

namespace DeskFuse.Windows;

// Both windows share a local display order. Native history timestamps, retention,
// sync and the separately tracked order of checked items stay untouched.
internal sealed class HistoryCardOrder(Func<ClipboardHistoryData> current, Action changed)
{
    private const string DragFormat = "DeskFuse.HistoryCard";
    private (string Id, string? ListId)? _drag;
    internal Dictionary<string, string[]> Orders { get; set; } = new();

    // Copying an existing item again gives it a new place in chronological history.
    private static string Key(ClipboardItem item, string? listId) =>
        listId == null ? $"{item.Id}:{item.CreatedAtMs}" : item.Id;

    internal IEnumerable<ClipboardItem> Apply(IEnumerable<ClipboardItem> items, string? listId)
    {
        if (!Orders.TryGetValue(listId ?? "", out var order) || order == null) return items;
        var positions = new Dictionary<string, int>(order.Length);
        for (int i = 0; i < order.Length; i++)
            if (!string.IsNullOrEmpty(order[i])) positions[order[i]] = i;
        // OrderBy is stable, so new arrivals remain newest-first above the saved cards.
        return items.OrderBy(item => positions.GetValueOrDefault(Key(item, listId), -1));
    }

    private void Move(List<ClipboardItem> visible, string source, string target, string? listId, bool after)
    {
        int from = visible.FindIndex(item => item.Id == source);
        int to = visible.FindIndex(item => item.Id == target);
        if (from < 0 || to < 0 || from == to) return;
        if (after) to++;
        if (from < to) to--;
        if (to == from) return;
        // Rotate only the crossed visible slots, keeping filtered-out cards in place.
        var crossed = visible.GetRange(Math.Min(from, to), Math.Abs(to - from) + 1);
        var members = crossed.Select(item => item.Id).ToHashSet();
        var history = current();
        var items = history.Items.Where(item => listId == null || item.ListIds.Contains(listId));
        var ordered = Apply(items, listId).ToList();
        if (!ordered.Where(item => members.Contains(item.Id)).Select(item => item.Id)
                .SequenceEqual(crossed.Select(item => item.Id))) return;
        crossed.Remove(visible[from]);
        crossed.Insert(from < to ? crossed.Count : 0, visible[from]);
        foreach (var key in Orders.Keys.Where(key => key != "" && !history.Lists.Any(list => list.Id == key)).ToArray())
            Orders.Remove(key);
        int next = 0;
        Orders[listId ?? ""] = ordered.Select(item =>
            Key(members.Contains(item.Id) ? crossed[next++] : item, listId)).ToArray();
        changed();
    }

    internal void Attach(Border card, string id, List<ClipboardItem> visible, string? listId, bool horizontal = false)
    {
        card.CanDrag = card.AllowDrop = true;
        card.DragStarting += (_, e) =>
        {
            _drag = (id, listId);
            e.Data.SetData(DragFormat, "move");
            e.Data.RequestedOperation = DataPackageOperation.Move;
        };
        card.DropCompleted += (_, _) => _drag = null;

        bool Accept(DragEventArgs e) => _drag is { } source && source.ListId == listId &&
            source.Id != id && e.DataView.Contains(DragFormat);
        bool After(DragEventArgs e) => horizontal
            ? e.GetPosition(card).X >= card.ActualWidth / 2
            : e.GetPosition(card).Y >= card.ActualHeight / 2;

        card.DragOver += (_, e) =>
        {
            if (!Accept(e)) return;
            e.AcceptedOperation = DataPackageOperation.Move;
            e.DragUIOverride.Caption = After(e) ? "移到此项之后" : "移到此项之前";
            e.Handled = true;
        };
        card.Drop += (_, e) =>
        {
            if (!Accept(e) || _drag is not { } source) return;
            _drag = null;
            e.AcceptedOperation = DataPackageOperation.Move;
            e.Handled = true;
            Move(visible, source.Id, id, listId, After(e));
        };
    }
}
