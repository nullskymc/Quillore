using System.Globalization;

namespace Quillore.Windows.Core;

/// <summary>
/// Culture-invariant numeric formatting and parsing helpers for persisted <c>sync_state</c>
/// settings, with tolerant recovery for legacy comma-decimal values (such as <c>"2,5"</c>).
/// </summary>
public static class InvariantNumberFormat
{
    public const string MaxCacheGbSyncStateKey = "max_cache_gb";

    public static string FormatDouble(double value) =>
        value.ToString(CultureInfo.InvariantCulture);

    /// <summary>
    /// Parses a persisted decimal string using <see cref="NumberStyles.Float"/> and
    /// <see cref="CultureInfo.InvariantCulture"/> (rejecting <see cref="NumberStyles.AllowThousands"/>).
    /// When invariant parsing fails and the trimmed input contains no <c>'.'</c> and exactly one
    /// <c>','</c>, falls back to replacing that comma with <c>'.'</c> and re-parsing invariantly.
    /// </summary>
    public static bool TryParseDoubleWithLegacyComma(
        string? raw,
        out double value,
        out bool wasLegacyComma)
    {
        value = 0;
        wasLegacyComma = false;

        if (string.IsNullOrWhiteSpace(raw))
            return false;

        var trimmed = raw.Trim();
        if (double.TryParse(trimmed, NumberStyles.Float, CultureInfo.InvariantCulture, out var parsed)
            && double.IsFinite(parsed))
        {
            value = parsed;
            return true;
        }

        // Legacy comma fallback: only accept single-comma decimal strings without dots or multiple commas.
        if (!trimmed.Contains('.') && CountChar(trimmed, ',') == 1)
        {
            var normalized = trimmed.Replace(',', '.');
            if (double.TryParse(normalized, NumberStyles.Float, CultureInfo.InvariantCulture, out parsed)
                && double.IsFinite(parsed))
            {
                value = parsed;
                wasLegacyComma = true;
                return true;
            }
        }

        return false;
    }

    /// <summary>
    /// Reads <c>max_cache_gb</c> from <paramref name="db"/> using invariant parsing with legacy
    /// single-comma recovery. When <paramref name="normalizeLegacy"/> is <c>true</c> and a legacy
    /// comma value is recovered, rewrites the stored <c>sync_state</c> entry to canonical
    /// invariant dot-decimal format.
    /// </summary>
    public static double? ReadMaxCacheGb(VaultDatabase db, bool normalizeLegacy = true)
    {
        var raw = db.GetSyncState(MaxCacheGbSyncStateKey);
        if (!TryParseDoubleWithLegacyComma(raw, out var parsed, out var wasLegacyComma))
            return null;

        if (wasLegacyComma && normalizeLegacy)
        {
            db.SetSyncState(MaxCacheGbSyncStateKey, FormatDouble(parsed));
        }

        return parsed;
    }

    private static int CountChar(string text, char target)
    {
        var count = 0;
        for (var i = 0; i < text.Length; i++)
        {
            if (text[i] == target) count++;
        }
        return count;
    }
}
