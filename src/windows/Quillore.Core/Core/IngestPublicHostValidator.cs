using System.Net;
using System.Net.Sockets;

namespace Quillore.Windows.Core;

/// <summary>
/// Validates ingest URLs against non-HTTP schemes and non-public IP ranges (loopback, RFC 1918,
/// CGNAT, link-local, IPv6 ULA, unspecified, multicast/reserved, and IPv4-mapped / NAT64 IPv6),
/// matching macOS <c>IngestPublicHostValidator</c> in <c>IngestHTTP.swift</c>.
/// </summary>
public sealed class IngestPublicHostValidator
{
    public static readonly IngestPublicHostValidator Live = new(Dns.GetHostAddresses);

    private readonly Func<string, IPAddress[]> _resolveHost;

    public IngestPublicHostValidator(Func<string, IPAddress[]> resolveHost)
    {
        _resolveHost = resolveHost ?? throw new ArgumentNullException(nameof(resolveHost));
    }

    public void Validate(Uri uri)
    {
        ArgumentNullException.ThrowIfNull(uri);

        if (!uri.IsAbsoluteUri)
        {
            throw new CliErrorException(5, $"Disallowed ingest URL: {uri}");
        }

        var scheme = uri.Scheme;
        if (!scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
            && !scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            throw new CliErrorException(5, $"Disallowed ingest URL: {uri.AbsoluteUri}");
        }

        var host = NormalizeHost(uri.Host);
        if (host is null)
        {
            throw new CliErrorException(5, $"Disallowed ingest URL: {uri.AbsoluteUri}");
        }

        if (host.Equals("localhost", StringComparison.Ordinal)
            || host.EndsWith(".localhost", StringComparison.Ordinal))
        {
            throw new CliErrorException(5, $"Disallowed ingest URL: {uri.AbsoluteUri}");
        }

        if (TryCheckLiteralIPAddress(host, out var isPublicLiteral))
        {
            if (!isPublicLiteral)
            {
                throw new CliErrorException(5, $"Disallowed ingest URL: {uri.AbsoluteUri}");
            }
            return;
        }

        IPAddress[] resolved;
        try
        {
            resolved = _resolveHost(host);
        }
        catch (CliErrorException)
        {
            throw;
        }
        catch (Exception ex)
        {
            throw new CliErrorException(5, $"Disallowed ingest URL: {uri.AbsoluteUri}", ex);
        }

        if (resolved is null || resolved.Length == 0)
        {
            throw new CliErrorException(5, $"Disallowed ingest URL: {uri.AbsoluteUri}");
        }

        foreach (var address in resolved)
        {
            if (!IsPublicIPAddress(address))
            {
                throw new CliErrorException(5, $"Disallowed ingest URL: {uri.AbsoluteUri}");
            }
        }
    }

    public static bool IsPublicIPAddress(string address)
    {
        var normalized = NormalizeHost(address);
        if (normalized is null) return false;
        return TryCheckLiteralIPAddress(normalized, out var isPublic) && isPublic;
    }

    public static bool IsPublicIPAddress(IPAddress address)
    {
        ArgumentNullException.ThrowIfNull(address);

        if (address.AddressFamily == AddressFamily.InterNetwork)
        {
            var bytes = address.GetAddressBytes();
            return bytes.Length == 4 && IsPublicIPv4(bytes[0], bytes[1], bytes[2], bytes[3]);
        }

        if (address.AddressFamily == AddressFamily.InterNetworkV6)
        {
            if (address.ScopeId != 0)
            {
                return false;
            }
            var bytes = address.GetAddressBytes();
            return bytes.Length == 16 && IsPublicIPv6(bytes);
        }

        return false;
    }

    private static string? NormalizeHost(string? rawHost)
    {
        if (string.IsNullOrWhiteSpace(rawHost)) return null;
        var host = rawHost.Trim();
        if (host.StartsWith('[') && host.EndsWith(']') && host.Length >= 2)
        {
            host = host[1..^1];
        }
        if (host.Contains('%'))
        {
            return null;
        }
        host = host.TrimEnd('.');
        if (host.Length == 0) return null;
        return host.ToLowerInvariant();
    }

    private static bool TryCheckLiteralIPAddress(string host, out bool isPublic)
    {
        if (IPAddress.TryParse(host, out var parsed))
        {
            isPublic = IsPublicIPAddress(parsed);
            return true;
        }
        isPublic = false;
        return false;
    }

    private static bool IsPublicIPv4(byte a, byte b, byte c, byte d)
    {
        _ = (c, d);
        if (a == 0) return false;                              // 0.0.0.0/8 (unspecified / this network)
        if (a == 10) return false;                             // 10.0.0.0/8 (RFC 1918)
        if (a == 100 && (b & 0xC0) == 64) return false;        // 100.64.0.0/10 (RFC 6598 CGNAT)
        if (a == 127) return false;                            // 127.0.0.0/8 (loopback)
        if (a == 169 && b == 254) return false;                // 169.254.0.0/16 (link-local / cloud metadata)
        if (a == 172 && (b & 0xF0) == 16) return false;        // 172.16.0.0/12 (RFC 1918)
        if (a == 192 && b == 168) return false;                // 192.168.0.0/16 (RFC 1918)
        if (a >= 224) return false;                            // 224.0.0.0/4 multicast & 240.0.0.0/4 reserved
        return true;
    }

    private static bool IsPublicIPv6(byte[] bytes)
    {
        if (bytes.Length != 16) return false;

        // Unspecified (::)
        bool allZero = true;
        for (int i = 0; i < 16; i++)
        {
            if (bytes[i] != 0) { allZero = false; break; }
        }
        if (allZero) return false;

        // Loopback (::1)
        bool first15Zero = true;
        for (int i = 0; i < 15; i++)
        {
            if (bytes[i] != 0) { first15Zero = false; break; }
        }
        if (first15Zero && bytes[15] == 1) return false;

        // IPv4-mapped IPv6 (::ffff:0:0/96)
        bool first10Zero = true;
        for (int i = 0; i < 10; i++)
        {
            if (bytes[i] != 0) { first10Zero = false; break; }
        }
        if (first10Zero && bytes[10] == 0xFF && bytes[11] == 0xFF)
        {
            return IsPublicIPv4(bytes[12], bytes[13], bytes[14], bytes[15]);
        }

        // NAT64 well-known prefix (64:ff9b::/96)
        if (bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B)
        {
            bool midZero = true;
            for (int i = 4; i < 12; i++)
            {
                if (bytes[i] != 0) { midZero = false; break; }
            }
            if (midZero)
            {
                return IsPublicIPv4(bytes[12], bytes[13], bytes[14], bytes[15]);
            }
        }

        // Deprecated IPv4-compatible IPv6 (::/96)
        if (first10Zero && bytes[10] == 0 && bytes[11] == 0) return false;

        // IPv6 ULA (fc00::/7)
        if ((bytes[0] & 0xFE) == 0xFC) return false;

        // IPv6 Link-Local (fe80::/10)
        if (bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80) return false;

        // IPv6 Multicast (ff00::/8)
        if (bytes[0] == 0xFF) return false;

        return true;
    }
}
