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
    internal bool IsDragging => _drag.HasValue;
    internal Dictionary<string, string[]> Orders { get; set; } = new();

    // Copying an existing item again gives it a new place in chronological history.
    private static string Key(ClipboardItem item, string? listId) =>
        listId == null ? $"{item.Id}:{item.CreatedAtMs}" : item.Id;

    internal IEnumerable<ClipboardItem> Apply(IEnumerable<ClipboardItem> items, string? listId)
    {
        IOrderedEnumerable<ClipboardItem>? ranked = null;
        if (Orders.TryGetValue(listId ?? "", out var order) && order != null)
        {
            var positions = new Dictionary<string, int>(order.Length);
            for (int i = 0; i < order.Length; i++)
                if (!string.IsNullOrEmpty(order[i])) positions[order[i]] = i;
            // New arrivals stay above the manually ordered cards.
            ranked = items.OrderBy(item => positions.GetValueOrDefault(Key(item, listId), -1));
        }
        if (listId == null) return ranked ?? items;
        // Recopying a card moves it in history, without changing its list position.
        long Position(ClipboardItem item) => item.ListPositions?.GetValueOrDefault(listId, long.MaxValue) ?? long.MaxValue;
        return (ranked == null ? items.OrderBy(Position) : ranked.ThenBy(Position))
            .ThenBy(item => item.Id, StringComparer.Ordinal);
    }

    private string? DragSource(DragEventArgs e, string? listId) =>
        _drag is { } source && source.ListId == listId && e.DataView.Contains(DragFormat) ? source.Id : null;

    internal void Move(List<ClipboardItem> visible, int from, int to, string? listId)
    {
        _drag = null;
        if (from < 0 || to < 0 || from == to) return;
        // Rotate only the crossed visible slots, keeping filtered-out cards in place.
        var visibleIds = visible.GetRange(Math.Min(from, to), Math.Abs(to - from) + 1).Select(item => item.Id);
        var members = visibleIds.ToHashSet();
        var history = current();
        var items = history.Items.Where(item => listId == null || item.ListIds.Contains(listId));
        var ordered = Apply(items, listId).ToList();
        // A capture during the drag can refresh a card's timestamp without changing its ID.
        var crossed = ordered.Where(item => members.Contains(item.Id)).ToList();
        if (!crossed.Select(item => item.Id).SequenceEqual(visibleIds)) return;
        int source = from < to ? 0 : crossed.Count - 1;
        var moved = crossed[source];
        crossed.RemoveAt(source);
        crossed.Insert(from < to ? crossed.Count : 0, moved);
        foreach (var key in Orders.Keys.Where(key => key != "" && !history.Lists.Any(list => list.Id == key)).ToArray())
            Orders.Remove(key);
        int next = 0;
        Orders[listId ?? ""] = ordered.Select(item =>
            Key(members.Contains(item.Id) ? crossed[next++] : item, listId)).ToArray();
        changed();
    }

    internal void Attach(Border card, string id, List<ClipboardItem> visible, string? listId)
    {
        card.CanDrag = true;
        card.DragStarting += (_, e) =>
        {
            _drag = (id, listId);
            e.Data.SetData(DragFormat, "move");
            e.Data.RequestedOperation = DataPackageOperation.Move;
        };
        card.DropCompleted += (_, _) => _drag = null;

        card.AllowDrop = true;
        bool After(DragEventArgs e) => e.GetPosition(card).Y >= card.ActualHeight / 2;

        card.DragOver += (_, e) =>
        {
            if (DragSource(e, listId) is not { } source || source == id) return;
            e.AcceptedOperation = DataPackageOperation.Move;
            e.DragUIOverride.Caption = After(e) ? "移到此项之后" : "移到此项之前";
            e.Handled = true;
        };
        card.Drop += (_, e) =>
        {
            if (DragSource(e, listId) is not { } source || source == id) return;
            e.AcceptedOperation = DataPackageOperation.Move;
            e.Handled = true;
            int from = visible.FindIndex(item => item.Id == source);
            int to = visible.FindIndex(item => item.Id == id);
            if (After(e)) to++;
            if (from < to) to--;
            Move(visible, from, to, listId);
        };
    }
}
